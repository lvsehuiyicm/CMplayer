package com.dsplayer.ds_player

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.DeadObjectException
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.provider.Settings
import android.util.Log
import androidx.core.content.ContextCompat
import com.zhulong.plugin.python.IPySpiderService
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/**
 * Python 爬虫插件桥（docs/plugin/PY-PLUGIN-DESIGN.md §6.1）：MethodChannel
 * 'com.dsplayer/py_plugin' → bindService(隐式 action+setPackage) → AIDL。
 *
 * 本体 build 零 Python 依赖，Chaquopy 只存在于插件工程；AIDL 同步调用是同步
 * Binder 事务（源 init 可达 30s），一律切后台线程执行、结果回主线程。
 */
object PyPluginBridge {
    private const val TAG = "PyPluginBridge"
    private const val CHANNEL = "com.dsplayer/py_plugin"
    private const val PLUGIN_PKG = "com.zhulong.plugin.python"
    private const val ACTION = "com.zhulong.plugin.python.BIND_PY_SPIDER"
    const val REQ_STORAGE = 0x7001
    // 通用文件/目录选择（openTreePicker/openDocumentPicker 及其整套厂商兼容
    // 逻辑）已于 2026-10-03 归位到 PathPickerBridge（独立通道
    // 'com.dsplayer/path_picker'，与 py 插件无关）。

    // AIDL 后台执行池（docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T9）：替代每 call 裸
    // Thread，快速连续 call 不再堆积线程；incoming py 文件读取同池复用。
    // 固定 8 线程（2026-09-29）：一个源的失控调用（30s 超时窗口内各占一线程）
    // 不得挤占其他源的并发分发——2-4 线程曾被单源连环超时占满，跨源排队
    // 放大成全局卡顿
    private val bridgePool = Executors.newFixedThreadPool(8)

    private val main = Handler(Looper.getMainLooper())
    private var activity: Activity? = null

    // 无 Activity 生命周期的应用上下文（临时文件等 app 级资源用；activity 字段
    // 随 register 传入的 MainActivity 常驻，但语义上文件系统操作不该挂 Activity）
    private var appContext: Context? = null
    private var messengerRef: io.flutter.plugin.common.BinaryMessenger? = null
    private var service: IPySpiderService? = null
    private var bound = false

    // 抗杀保活开关（Pref.pyKeepAlive，Dart 侧 bind 时随参传入）：开启=去掉
    // BIND_NOT_FOREGROUND 换 BIND_IMPORTANT，插件进程重要性≥宿主前台，激进
    // ROM（荣耀/华为冻结、MIUI 清理）不再中途冻杀；关闭=维持 2026-09-10 压权
    // 语义。py 重活让路 UI 靠 Binder 线程 THREAD_PRIORITY_BACKGROUND（插件
    // call 入口），两档下都生效——本开关只抬进程身份，不抬执行线程。
    @Volatile
    private var bindKeepAlive = false

    // 绑定期间的 pending 回调：onServiceConnected 后统一回包
    private var bindReply: MethodChannel.Result? = null

    // 外部打开 py 文件（VIEW/SEND）时 Flutter 尚未注册 handler 的暂存
    private var pendingIncoming: Map<String, Any>? = null

    // 读流失败的转发同样受 dartReady 门控（冷启动时 Dart handler 未注册，
    // 直接 invokeMethod 会静默丢失——K60U/荣耀真机实锤）
    private var pendingFailed: Map<String, Any>? = null

    // Dart 侧 handler 是否已注册（PyIncomingService markReady 置位）——
    // 未就绪时 incoming 一律暂存（messengerRef 在 register 后恒非空，
    // 不能作为「Dart 可收」的判据，实锤：冷启动消息直接丢失）
    @Volatile
    private var dartReady = false

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            service = IPySpiderService.Stub.asInterface(binder)
            val reply = bindReply
            bindReply = null
            main.post { reply?.success(true) }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            // 插件进程被杀：清引用，下次调用报 NOT_BOUND 由 Dart 侧重绑
            service = null
        }
    }

    fun register(act: Activity, messenger: io.flutter.plugin.common.BinaryMessenger) {
        activity = act
        appContext = act.applicationContext
        messengerRef = messenger
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "queryPyPlugin" -> result.success(queryPlugin())
                "checkStoragePermission" -> result.success(hasStoragePermission(act))
                "requestStoragePermission" -> requestStoragePermission(act, result)
                "needsFolderAccess" -> result.success(needsFolderAccess(act))
                "bind" -> {
                    bindKeepAlive = call.argument<Boolean>("keepAlive") ?: false
                    bind(act, result)
                }
                "openAppDetailsSettings" -> {
                    // 跳插件应用详情页（含 MIUI/HyperOS 的「自启动」开关）：
                    // 厂商私有自启动页组件随版本漂移，应用详情页是全机型稳定入口
                    try {
                        act.startActivity(
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                                .setData(Uri.parse("package:$PLUGIN_PKG"))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("OPEN_FAILED", e.message, null)
                    }
                }
                "wake" -> {
                    // MIUI 自启动拦截绕行：前台拉起插件无界面 WakeActivity，
                    // 其同进程 startService 让服务就位（§6.10；无 FGS 后
                    // 不能用 startForegroundService——5s startForeground 契约会崩）
                    // 签名校验（2026-10-22 外部报告 §1）：wake 会启动对方
                    // Activity（可在其进程里跑任意代码），同样必须先验签。
                    if (!PluginTrust.isTrusted(act, PLUGIN_PKG)) {
                        result.error("UNTRUSTED_PLUGIN", "插件签名不可信", null)
                    } else try {
                        act.startActivity(
                            Intent(Intent.ACTION_MAIN)
                                .setClassName(PLUGIN_PKG, "$PLUGIN_PKG.WakeActivity")
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("WAKE_FAILED", e.message, null)
                    }
                }
                "unbind" -> {
                    unbind(act)
                    result.success(true)
                }
                "openPluginAllFilesAccess" -> {
                    // 文件浏览器式本地源需要插件进程持读权限（py 1.1.3+ 声明
                    // MANAGE_EXTERNAL_STORAGE；旧版插件未声明时系统页开关呈
                    // 灰色不可点，由 Dart 侧版本门控拦截）
                    val i = Intent(
                        android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION
                    )
                    i.data = android.net.Uri.parse("package:$PLUGIN_PKG")
                    i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    runCatching { act.startActivity(i) }
                        .onFailure { result.error("LAUNCH_FAILED", it.message, null) }
                        .onSuccess { result.success(true) }
                }
                "loadSource" -> {
                    val path = call.argument<String>("path") ?: ""
                    asyncCall(result) { loadSource(path) }
                }
                "call" -> {
                    val key = call.argument<String>("key") ?: ""
                    val method = call.argument<String>("method") ?: ""
                    val env = call.argument<String>("env") ?: ""
                    val args = call.argument<String>("args") ?: "[]"
                    asyncCall(result) { callSmart(key, method, env, args) }
                }
                "unloadSource" -> {
                    val key = call.argument<String>("key") ?: ""
                    asyncCall(result) { requireService().unloadSource(key) }
                }
                "setFsGuardMode" -> {
                    // 写入开关（插件中心 py 卡片，批次 #4）：off=全放行（开关开）/
                    // audit=写删只记日志（默认）/ hard=拦截（严格诊断）
                    val mode = call.argument<String>("mode") ?: "audit"
                    asyncCall(result) { requireService().setFsGuardMode(mode) }
                }
                "execCode" -> {
                    // 编程调试通道（docs/plugin/PLAYGROUND-DESIGN.md §十二.6）
                    val fileName = call.argument<String>("fileName") ?: "<playground>"
                    val code = call.argument<String>("code") ?: ""
                    val workDir = call.argument<String>("workDir") ?: ""
                    asyncCall(result) { execCodeViaFile(fileName, code, workDir) }
                }
                "ping" -> {
                    // 引擎健康检查（pystate/诊断用；2026-09-28 真机验证补——
                    // 此分支从未注册，ping() 恒 notImplemented，业务 call 不受影响）
                    asyncCall(result) { requireService().ping() }
                }
                "hostImportance" -> {
                    // 宿主进程重要性（pystate 诊断，2026-09-28）：BIND_IMPORTANT 下
                    // 插件重要性跟随宿主，宿主值即插件档位；getRunningAppProcesses
                    // 自 API 21 起只返回本应用进程，无需任何权限
                    try {
                        val am = act.getSystemService(Context.ACTIVITY_SERVICE)
                            as android.app.ActivityManager
                        val imp = am.runningAppProcesses
                            ?.firstOrNull { it.pid == android.os.Process.myPid() }?.importance
                        result.success(imp ?: -1)
                    } catch (_: Exception) {
                        result.success(-1)
                    }
                }
                "markReady" -> {
                    // Dart 侧就绪：置位并补发外部打开的 py 文件（冷启动时先于 Flutter 到达）
                    dartReady = true
                    pendingIncoming?.let {
                        MethodChannel(messengerRef!!, CHANNEL).invokeMethod("incoming", it)
                        pendingIncoming = null
                    }
                    pendingFailed?.let {
                        MethodChannel(messengerRef!!, CHANNEL).invokeMethod("incomingFailed", it)
                        pendingFailed = null
                    }
                    result.success(true)
                }
                // 智能安装（2026-10-14）：Agent 配置标记写原生 SP（ImportGate
                // 无引擎读不了 Hive，据此控制智能安装按钮显隐）
                "setAiConfigured" -> {
                    val on = call.argument<Boolean>("configured") == true
                    act.getSharedPreferences("import_gate", Context.MODE_PRIVATE)
                        .edit().putBoolean("ai_configured", on).apply()
                    result.success(true)
                }
                // 智能安装确认后的安装执行：复用 ImportGate 的安装核心
                //（落盘/同名覆盖/变体清理单点），成功同步通知源列表刷新
                "installScannedSource" -> {
                    val path = call.argument<String>("path") ?: ""
                    val name = call.argument<String>("name") ?: ""
                    val lang = call.argument<String>("lang") ?: ""
                    val dir = call.argument<String>("dir") ?: ""
                    val finalName = call.argument<String>("finalName") ?: ""
                    bridgePool.execute {
                        val r = try {
                            val bytes = java.io.File(path).readBytes()
                            ImportGateActivity.installSourceBytes(
                                bytes, name, lang, dir,
                                finalName.ifEmpty { null })
                        } catch (e: Exception) {
                            Result.failure<String>(e)
                        }
                        r.fold(
                            onSuccess = { installed ->
                                notifySourceInstalled(installed, lang)
                                main.post {
                                    result.success(mapOf(
                                        "success" to true,
                                        "target" to "$dir/$installed"))
                                }
                            },
                            onFailure = { e ->
                                val msg = e.message ?: e.toString()
                                main.post {
                                    result.success(mapOf(
                                        "success" to false,
                                        "error" to msg))
                                }
                            })
                    }
                    // 异步回包占位（真正的 result 在 bridgePool 线程回）
                    null
                }
                "uninstallPluginApk" -> {
                    // 跳系统卸载确认页（同 MPV 插件范式，包名参数化）
                    try {
                        val i = Intent(Intent.ACTION_DELETE)
                        i.data = android.net.Uri.parse("package:$PLUGIN_PKG")
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        act.startActivity(i)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("UNINSTALL_FAILED", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    fun onPermissionResult(granted: Boolean) {
        val reply = pendingPermissionReply
        pendingPermissionReply = null
        main.post { reply?.success(granted) }
    }

    /**
     * 外部「用 DsPlayer 打开」py 文件入口（VIEW/SEND，docs/plugin/PY-PLUGIN-DESIGN.md
     * §6.4 扩展）：读 content/file 流为字节 + 文件名，转发 Dart 弹安装确认。
     * 冷启动（Flutter 未就绪）时暂存 pendingIncoming，Dart markReady 后补发。
     */
    // 智能安装转发通道（2026-10-14）：ImportGate 与 MainActivity 同进程，
    // payload 走静态字段而非 intent extra——此前 NEW_TASK 启动 MainActivity
    // 因其空 taskAffinity 匹配不到既有主任务必然新建栈（最近任务出现两个
    // DsPlayer，其一全黑，用户实锤）。主任务存活时 moveTaskToFront 拉回
    // （onResume 触发 dispatchPendingAiScan），不存在时才 startActivity
    @Volatile
    var pendingAiScan: Map<String, Any>? = null

    /** ImportGate 调用：塞 payload 并按主任务存活态选择拉起方式 */
    fun launchAiScan(act: Activity, payload: Map<String, Any?>) {
        pendingAiScan = payload.filterValues { it != null } as Map<String, Any>
        val main = activity
        if (main != null && !main.isFinishing && !main.isDestroyed) {
            // 主任务活着：拉回前台（REORDER_TASKS），onResume 分发 payload
            val am = act.getSystemService(Context.ACTIVITY_SERVICE)
                as android.app.ActivityManager
            am.moveTaskToFront(main.taskId, android.app.ActivityManager.MOVE_TASK_WITH_HOME)
        } else {
            // 主任务不存在（冷启动先开文件）：唯一 DsPlayer 任务，新建无双任务问题
            val i = Intent(act, MainActivity::class.java)
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            act.startActivity(i)
        }
    }

    /** MainActivity onResume 触发：payload 就绪即走 incoming 分发（Dart
     *  未就绪自动暂存 pendingIncoming，markReady 补发闭环） */
    fun dispatchPendingAiScan() {
        val payload = pendingAiScan ?: return
        pendingAiScan = null
        main.post {
            if (dartReady) {
                messengerRef?.let {
                    MethodChannel(it, CHANNEL).invokeMethod("incoming", payload)
                }
            } else {
                pendingIncoming = payload
            }
        }
    }

    fun handleIncomingIntent(intent: Intent?) {
        val act = activity ?: return
        if (intent == null) return
        // dsplayer://sub?lang=xx&name=xx&url=xx 订阅深链：参数转发 Dart，
        // 由 Dart 弹窗确认 → 下载 → 落盘 sdcard/dsplayer 对应目录（复用
        // dartReady 暂存补发，冷启动参数不丢）。
        if (intent.scheme == "dsplayer") {
            val d = intent.data ?: return
            if (d.host != "sub") return
            val payload = mapOf(
                "kind" to "sub",
                "lang" to (d.getQueryParameter("lang") ?: ""),
                "name" to (d.getQueryParameter("name") ?: ""),
                "url" to (d.getQueryParameter("url") ?: ""),
            )
            Log.d(TAG, "deep link sub: lang=${payload["lang"]} name=${payload["name"]} dartReady=$dartReady")
            main.post {
                if (dartReady) {
                    messengerRef?.let {
                        MethodChannel(it, CHANNEL).invokeMethod("incoming", payload)
                    }
                } else {
                    pendingIncoming = payload
                }
            }
            return
        }
        val uri = intent.data
            ?: if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, android.net.Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_STREAM)
            }
            ?: run {
                Log.d(TAG, "incoming intent without data/stream, ignored")
                return
            }
        // 备份恢复 zip（BACKUP-RESTORE-DESIGN §5.5）：流拷贝到 cacheDir 后只
        // 发路径（20-60MB 本体包不读全字节进通道，内存一份且即释放）；
        // ImportGateActivity 的 VIEW zip / 主 activity 直收 VIEW 均走此分支
        val displayName = queryDisplayName(act, uri) ?: uri.lastPathSegment ?: "backup.zip"
        if (displayName.lowercase().endsWith(".zip")) {
            bridgePool.execute {
                var path = ""
                var err = ""
                try {
                    // 清上一份恢复缓存：多次「用 DsPlayer 打开」不累积（cacheDir
                    // 系统也会清，但主动清避免 60MB 级 zip 短期堆多份）
                    act.cacheDir.listFiles()
                        ?.filter { it.name.startsWith("restore_") }
                        ?.forEach { runCatching { it.delete() } }
                    val dst = File(act.cacheDir, "restore_${System.currentTimeMillis()}.zip")
                    act.contentResolver.openInputStream(uri)?.use { input ->
                        dst.outputStream().use { input.copyTo(it) }
                    } ?: throw IllegalStateException("openInputStream null")
                    path = dst.absolutePath
                } catch (e: Exception) {
                    Log.w(TAG, "copy backup zip failed: $e")
                    err = "${e.javaClass.simpleName}: ${e.message}"
                }
                val payload = if (path.isNotEmpty())
                    mapOf("kind" to "restore", "name" to displayName, "path" to path)
                else
                    mapOf("kind" to "restore", "name" to displayName, "error" to err.ifEmpty { "无法读取文件" })
                main.post {
                    if (dartReady) {
                        messengerRef?.let {
                            MethodChannel(it, CHANNEL).invokeMethod("incoming", payload)
                        }
                    } else {
                        pendingIncoming = payload
                    }
                }
            }
            return
        }
        Log.d(TAG, "incoming py: $uri dartReady=$dartReady")
        bridgePool.execute {
            var name = ""
            var bytes: ByteArray? = null
            var readError = ""
            try {
                name = queryDisplayName(act, uri) ?: uri.lastPathSegment ?: "source.py"
                bytes = act.contentResolver.openInputStream(uri)?.use { it.readBytes() }
            } catch (e: Exception) {
                // 异常类名+消息透传 Dart（toast/悬浮日志可见）——「无法读取」无诊断价值，
                // 定位 ROM 差异（荣耀 Android 16 读 FileProvider 失败 vs MIUI 正常）必需
                Log.w(TAG, "read incoming py failed: $e")
                readError = "${e.javaClass.simpleName}: ${e.message}"
            }
            if (bytes == null) {
                val payload = mapOf("name" to name, "error" to readError.ifEmpty { "无法读取文件内容" })
                main.post {
                    if (dartReady) {
                        messengerRef?.let {
                            MethodChannel(it, CHANNEL).invokeMethod("incomingFailed", payload)
                        }
                    } else {
                        pendingFailed = payload
                    }
                }
                return@execute
            }
            Log.d(TAG, "incoming py read ok: name=$name size=${bytes.size} -> ${if (dartReady) "forward" else "pending"}")
            val payload = mapOf("name" to name, "bytes" to bytes)
            main.post {
                if (dartReady) {
                    MethodChannel(messengerRef!!, CHANNEL).invokeMethod("incoming", payload)
                } else {
                    pendingIncoming = payload
                }
            }
        }
    }

    /**
     * ImportGateActivity 原生安装成功后通知 Dart 刷新对应源列表
     * （docs/ui/IMPORT-AUTO-ROUTE-DESIGN.md §八）。lang 为路由目录 key
     * （hipy/js/dr3 有本端消费端，Dart 侧按其分发 sync；其余不通知）。
     * engine 未起/dart 未就绪时静默丢弃——启动自扫兜底，无损失。
     */
    fun notifySourceInstalled(name: String, lang: String) {
        val msgr = messengerRef ?: return
        if (!dartReady) return
        main.post {
            runCatching {
                MethodChannel(msgr, CHANNEL).invokeMethod(
                    "externalInstalled", mapOf("name" to name, "lang" to lang))
            }
        }
    }

    internal fun queryDisplayName(act: Activity, uri: android.net.Uri): String? {
        return try {
            act.contentResolver.query(
                uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        } catch (_: Exception) {
            null
        }
    }

    // ============ 内部 ============

    private var pendingPermissionReply: MethodChannel.Result? = null

    private fun queryPlugin(): Map<String, Any?> {
        return try {
            // 签名校验（2026-10-22 外部报告 §1）：py 插件进程负责在设备上
            // 执行源脚本（本地源即任意 Python 代码）。冒充包会被 bindService
            // 拉起、拿到 WRITE/全部文件权限并执行源——等于把代码执行能力交给
            // 攻击者。不可信一律按「未安装」上报（Dart 侧已有回落文案）。
            if (!PluginTrust.isTrusted(activity!!, PLUGIN_PKG)) {
                return mapOf("installed" to false, "versionName" to null)
            }
            @Suppress("DEPRECATION")
            val info = activity!!.packageManager.getPackageInfo(PLUGIN_PKG, 0)
            // 附带跨包元数据：插件版本 / Python 版本（docs/plugin/PY-PLUGIN-DESIGN.md 版本双概念）
            val meta = PluginMetaReader.read(activity!!, PLUGIN_PKG)
            mapOf(
                "installed" to true,
                "versionName" to (info.versionName ?: ""),
                "pluginVersion" to meta["pluginVersion"],
                "component" to meta["component"],
                "componentVersion" to meta["componentVersion"],
            )
        } catch (e: PackageManager.NameNotFoundException) {
            mapOf("installed" to false, "versionName" to null)
        } catch (e: Exception) {
            mapOf("installed" to false, "versionName" to null)
        }
    }

    /** 供 MethodChannel 与 ImportGateActivity（docs/ui/IMPORT-BACK-NAV-DESIGN.md §4.2）共用 */
    internal fun hasStoragePermission(act: Activity): Boolean {
        // 11+（含 MIUI/HyperOS）：以「所有文件访问」为准——传统 WRITE 在高版本
        // 被 FUSE 降级为仅媒体，非媒体目录扫描仍 errno 13（docs/plugin/PY-PLUGIN-DESIGN.md §6.2）
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            if (!android.os.Environment.isExternalStorageManager()) {
                // SAF 目录授权兜底：Android 11+ 上 tree grant 会同步放行 FUSE
                // 直接路径（dart:io File/Directory 无需迁移），覆盖「所有文件
                // 访问」被厂商裁剪/失效的设备
                return hasSafGrant(act)
            }
            // 开关开着也要实写验证：部分 ROM（荣耀 Android 16 实锤）appops
            // 显示 allow 但 FUSE 实际拒绝（幽灵态）——能写才是真有权限
            return canReallyWrite(act)
        }
        return ContextCompat.checkSelfPermission(act, Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
            PackageManager.PERMISSION_GRANTED
    }

    /** 「所有文件访问」开关已开但实际不可写（幽灵态）：跳系统页无意义，应走 SAF */
    private fun needsFolderAccess(act: Activity): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            android.os.Environment.isExternalStorageManager() && !canReallyWrite(act)

    /** 是否存在持久化的 SAF 目录读写授权 */
    private fun hasSafGrant(act: Activity): Boolean =
        act.contentResolver.persistedUriPermissions.any {
            it.isReadPermission && it.isWritePermission
        }

    /** 实写测试：对 sdcard/dsplayer 目录创建+删除探测文件（app 自有数据根） */
    private fun canReallyWrite(act: Activity): Boolean = try {
        val dir = File("/storage/emulated/0/dsplayer")
        if (!dir.exists()) dir.mkdirs()
        val probe = File(dir, ".ds_write_test")
        probe.delete()
        val ok = probe.createNewFile()
        if (ok) probe.delete()
        ok
    } catch (_: Exception) {
        false
    }

    private fun requestStoragePermission(act: Activity, result: MethodChannel.Result) {
        if (hasStoragePermission(act)) {
            result.success(true)
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // 11+ 直接引导「所有文件访问」系统页（传统对话框在高版本 ROM 上
            // 常被降级为仅媒体授权，不足以扫描本地源目录）。三级跳转兜底：
            // 本 app 定向页 → 全局列表页 → 应用详情页（全机型必有，部分
            // ROM 两个 action 均被裁剪，荣耀/华为系定向页偶发不可达）
            val i = Intent(android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION)
            i.data = android.net.Uri.parse("package:${act.packageName}")
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                act.startActivity(i)
                result.success(false) // 用户在系统页开启后返回，UI 重新检查
            } catch (e: Exception) {
                try {
                    act.startActivity(
                        Intent(android.provider.Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    )
                    result.success(false)
                } catch (e2: Exception) {
                    try {
                        act.startActivity(
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                                .setData(android.net.Uri.parse("package:${act.packageName}"))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                        result.success(false)
                    } catch (e3: Exception) {
                        result.error("PERMISSION_FAILED", e3.message, null)
                    }
                }
            }
            return
        }
        pendingPermissionReply = result
        androidx.core.app.ActivityCompat.requestPermissions(
            act, arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), REQ_STORAGE,
        )
    }

    private fun bind(act: Activity, result: MethodChannel.Result) {
        if (service != null) {
            result.success(true)
            return
        }
        // 签名校验（2026-10-22 外部报告 §1）：bindService 会拉起对方进程并把
        // Binder 交到我们手里。冒充包在这里一旦绑上，源脚本执行面就等于
        // 交给了攻击者——必须在 bind 之前截断，不能只在 queryPyPlugin 拦
        // （那条路只是「显示」，Dart 侧也可能直接 bind）。
        if (!PluginTrust.isTrusted(act, PLUGIN_PKG)) {
            Log.w(TAG, "插件签名不可信，拒绝绑定：$PLUGIN_PKG")
            result.error(
                "UNTRUSTED_PLUGIN",
                "Python 插件签名与本项目不一致，已拒绝加载（请安装官方插件包）",
                null,
            )
            return
        }
        if (bindReply != null) {
            // 上一轮绑定的残留（Dart 侧单飞，正常不会并发；走到这里必然是
            // 上次 Dart 超时已放弃、onServiceConnected 因 MIUI 异步拦截等
            // 永不回调的死绑定）。不清掉的话后续所有 bind 都挂在这个已死
            // 的 connection 上永远超时（2026-09-10 实锤：服务进程已被
            // WakeActivity 拉活却仍报绑定超时）。stale reply 不能再回复
            //（Dart 已超时消费，二次回复触发 Reply already submitted 崩溃），
            // 直接丢弃。服务此刻可能已就位，重绑立即成功。
            Log.w(TAG, "stale bind pending, rebinding")
            runCatching { act.unbindService(connection) }
            bound = false
            bindReply = null
        }
        val intent = Intent(ACTION).setPackage(PLUGIN_PKG)
        val ok = try {
            // 绑定身份二选一（bindKeepAlive，Pref.pyKeepAlive）：
            //  默认 BIND_NOT_FOREGROUND——绑定提升不把插件进程抬出后台调度类
            // （py 爬虫 CPU 密集，平权抢核卡本体 UI，2026-09-10 实锤勿回退）；
            //  抗杀保活 BIND_IMPORTANT——进程重要性≥宿主前台，激进 ROM 不冻杀
            //（代价：进程调度类进前台组；执行线程仍被插件侧压 background，
            // 但真机回归 UI 流畅度后方可默认化）
            val flags = Context.BIND_AUTO_CREATE or
                if (bindKeepAlive) Context.BIND_IMPORTANT else Context.BIND_NOT_FOREGROUND
            act.bindService(intent, connection, flags).also { bound = it }
        } catch (e: Exception) {
            Log.w(TAG, "bindService failed: $e")
            false
        }
        if (!ok) {
            result.error("BIND_FAILED", "无法绑定 Python 引擎服务（插件未安装或被禁用）", null)
            return
        }
        bindReply = result
        // onServiceConnected 异步回包；Dart 侧另有 30s Future 超时兜底
    }

    private fun unbind(act: Activity) {
        if (bound) {
            runCatching { act.unbindService(connection) }
            bound = false
        }
        service = null
        val reply = bindReply
        bindReply = null
        reply?.error("BIND_FAILED", "已解绑", null)
    }

    /**
     * 退出清算（主应用 onDestroy isFinishing 时调用）：解绑 + stopService，
     * 确保本体退出后插件进程同步消灭。WakeActivity 绕行用裸 startService
     * 拉起插件服务，started 状态必须显式 stop——只解绑的话插件进程会带着
     * Python 运行时常驻后台（2026-09-12）。
     */
    fun shutdown(act: Activity) {
        unbind(act)
        runCatching { act.stopService(Intent(ACTION).setPackage(PLUGIN_PKG)) }
    }

    private fun requireService(): IPySpiderService =
        service ?: throw IllegalStateException("NOT_BOUND")

    /** AIDL 同步调用切后台线程池；结果/异常回主线程。 */
    private fun asyncCall(result: MethodChannel.Result, block: () -> String) {
        bridgePool.execute {
            val reply: String? = try {
                block()
            } catch (e: Exception) {
                main.post {
                    // DeadObjectException（插件进程被杀瞬间的 binder 残响）与
                    // NOT_BOUND 同映射：Dart 侧统一走重绑退避自愈，不当作调用失败
                    if (e.message == "NOT_BOUND" || e is DeadObjectException) {
                        result.error("NOT_BOUND", "Python 引擎未绑定", null)
                    } else {
                        result.error("AIDL_FAILED", e.message, null)
                    }
                }
                null
            }
            if (reply != null) main.post { result.success(reply) }
        }
    }

    /**
     * call 两阶段（大响应兜底，docs/plugin/PY-PLUGIN-DESIGN.md §五）：
     * 先走普通 call()；回包为 null（回包超 Binder 1MB 事务上限时服务端写
     * 回包失败，客户端拿到空 parcel）或抛异常（TransactionTooLarge 等）时，
     * 换 callBigFile 通道把完整响应经写方向 PFD 落宿主临时文件。旧插件没有
     * callBigFile（AIDL 未知事务码 → null/异常）同样会走到这里，最终以
     * "插件版本过旧" 报错——新通道无需版本门控，自适应降级。
     */
    private fun callSmart(key: String, method: String, env: String, args: String): String {
        val s = requireService()
        val direct = try {
            s.call(key, method, env, args)
        } catch (_: Exception) {
            null
        }
        if (direct != null) return direct
        return callViaFile(s, key, method, env, args)
    }

    private fun callViaFile(
        s: IPySpiderService, key: String, method: String, env: String, args: String,
    ): String {
        val ctx = appContext ?: throw IllegalStateException("NOT_BOUND")
        val dir = File(ctx.cacheDir, "py_big").apply { mkdirs() }
        sweepStaleBigFiles(dir)
        val tmp = File(dir, "py_big_${System.nanoTime()}.json")
        var handed = false // 文件是否已移交 Dart（成功路径）；失败路径即删防残留
        try {
            val pfd = ParcelFileDescriptor.open(
                tmp,
                ParcelFileDescriptor.MODE_CREATE or
                    ParcelFileDescriptor.MODE_TRUNCATE or
                    ParcelFileDescriptor.MODE_WRITE_ONLY,
            )
            val resp = try {
                s.callBigFile(key, method, env, args, pfd)
            } finally {
                runCatching { pfd.close() }
            }
            if (resp.isNullOrEmpty()) {
                throw IllegalStateException("插件版本过旧，不支持大响应（请升级 Python 引擎插件）")
            }
            val json = org.json.JSONObject(resp)
            if (json.optBoolean("file") != true || json.optBoolean("success") != true) {
                // 小响应/错误 envelope 原样透传（success/error 语义由 Dart 解析）
                return resp
            }
            // Dart 读文件后删除；异常残留由 sweepStaleBigFiles 兜底
            handed = true
            return """{"success":true,"bigFile":"${tmp.absolutePath.replace("\\", "\\\\")}",""" +
                """"size":${json.optInt("size")}}"""
        } finally {
            if (!handed) tmp.delete()
        }
    }

    /** 清理超时未消费的大响应临时文件（Dart 崩溃/断电残留），1 小时兜底 */
    private fun sweepStaleBigFiles(dir: File) {
        val cutoff = System.currentTimeMillis() - 3600_000L
        dir.listFiles()?.forEach { if (it.isFile && it.lastModified() < cutoff) it.delete() }
    }

    /**
     * 编程调试通道（docs/plugin/PLAYGROUND-DESIGN.md §十二.6 D）：执行任意
     * Python 代码。调试的 stdout 理论无界——恒走 fd 通道，不经普通 Binder
     * 回包；临时文件生命周期完全复用 [callViaFile] 范式。旧插件没有
     * execCode（AIDL 未知事务码 → null/异常）→ resp 空 → 报「版本过旧」。
     */
    private fun execCodeViaFile(fileName: String, code: String, workDir: String): String {
        val s = requireService()
        val ctx = appContext ?: throw IllegalStateException("NOT_BOUND")
        val dir = File(ctx.cacheDir, "py_big").apply { mkdirs() }
        sweepStaleBigFiles(dir)
        val tmp = File(dir, "py_big_${System.nanoTime()}.json")
        var handed = false
        try {
            val pfd = ParcelFileDescriptor.open(
                tmp,
                ParcelFileDescriptor.MODE_CREATE or
                    ParcelFileDescriptor.MODE_TRUNCATE or
                    ParcelFileDescriptor.MODE_WRITE_ONLY,
            )
            val resp = try {
                s.execCode(fileName, code, workDir, pfd)
            } finally {
                runCatching { pfd.close() }
            }
            if (resp.isNullOrEmpty()) {
                throw IllegalStateException(
                    "插件版本过旧，不支持编程调试（请升级 Python 引擎插件 ≥1.1.4）"
                )
            }
            val json = org.json.JSONObject(resp)
            if (json.optBoolean("file") != true || json.optBoolean("success") != true) {
                // 插件侧错误 envelope 原样透传（success/error 语义由 Dart 解析）
                return resp
            }
            handed = true
            return """{"success":true,"bigFile":"${tmp.absolutePath.replace("\\", "\\\\")}",""" +
                """"size":${json.optInt("size")}}"""
        } finally {
            if (!handed) tmp.delete()
        }
    }

    private fun loadSource(path: String): String {
        val f = File(path)
        if (!f.exists()) throw IllegalArgumentException("源文件不存在: $path")
        val s = requireService()
        // pfd 在 AIDL 调用返回（已跨进程复制）后才关闭
        ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY).use { pfd ->
            return s.loadSource(pfd, f.name)
        }
    }
}
