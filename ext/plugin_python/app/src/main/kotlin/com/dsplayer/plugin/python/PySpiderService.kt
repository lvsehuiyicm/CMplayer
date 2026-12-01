package com.dsplayer.plugin.python

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.Process
import android.util.Log
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import com.zhulong.plugin.python.IPySpiderService
import java.io.File
import java.security.MessageDigest

/**
 * Python 爬虫引擎服务（docs/plugin/PY-PLUGIN-DESIGN.md §3.3/§五）。
 *
 * 懒启动：仅本体 bindService 时创建（WakeActivity 绕行也只 startService 就位，
 * 无前台服务）。onCreate 同步完成 Python.start + 引擎模块加载（一次性 1~2s，
 * bind 流程内阻塞无 ANR 风险），onServiceConnected 返回后调用方即可用。
 *
 * 调度压权（2026-09-10，实锤 FGS 抬权卡 UI）：曾用前台服务保活，副作用是
 * py 爬虫（lxml/pyquery CPU 密集）与本体 UI/Raster 线程平权抢核，滑动列表
 * 掉帧。现三层压权：①无常驻 FGS（保活靠本体绑定 + NOT_BOUND 重绑自愈）；
 * ②本体 bindService 加 BIND_NOT_FOREGROUND（绑定提升不进前台调度类）；
 * ③call 入口把 Binder 线程压 THREAD_PRIORITY_BACKGROUND（移入 background
 * cgroup，py 让路 UI）。
 */
class PySpiderService : Service() {

    companion object {
        const val TAG = "PySpiderService"

        /**
         * 允许 bind 本服务的调用方证书（shaded by 2026-10-22 外部报告 §1.7）。
         *
         * 插件由本机 debug keystore 签名（见 build-conventions 的
         * `signingConfigs.release`），本体 release 用发布 keystore——两个指纹
         * 都要在集内：release 用户靠第一条，debug 开发与插件市场自建包靠第二条。
         *
         * ⚠️ 与本体侧 `PluginTrust.PINNED` 是**同一对值**，任一侧改动都要同步
         * （`DsPlayer/test/plugin_trust_pins_test.dart` 有守卫）。
         */
        private val TRUSTED_CERTS = setOf(
            // 烛龙只用一把 keystore（debug.keystore，CN=烛龙）签全部包，release 与 debug 同指纹
            "b08bbcbf6a694b39bfeca8caf02619bbb0b8b726ebbc42564b74af478975677d",
        )

        /**
         * 允许 bind 本服务的调用方包名（2026-10-22，自编译兼容）。
         *
         * 包名在单台设备上唯一：真本体装着时第三方占不到这些名字，所以按
         * 包名放行等价于「放行真本体」，同时不要求自编译用户改插件。
         *
         * 列表务必**前缀精确**（`com.zhulong.tv` 与其 `.debug` 变体），
         * 不要用 startsWith 判断——否则 `com.zhulong.tv.evil` 之类会被误放行。
         */
        private val TRUSTED_PACKAGES = setOf(
            "com.zhulong.tv",
            "com.zhulong.tv.debug",
        )
    }

    // 运行时缓存目录：filesDir/sources/<sha256>.py（可丢可重建，§二 存储模型③）
    private val sourcesDir: File by lazy { File(filesDir, "sources").apply { mkdirs() } }

    private val engine: com.chaquo.python.PyObject by lazy {
        Python.getInstance().getModule("engine.manager")
    }

    private val fsGuard: com.chaquo.python.PyObject by lazy {
        Python.getInstance().getModule("engine.fs_guard")
    }

    override fun onCreate() {
        super.onCreate()
        val t0 = System.currentTimeMillis()
        Python.start(AndroidPlatform(this))
        // fs_guard 必须先于一切业务模块与源脚本（docs/plugin/PY-FS-GUARD-DESIGN.md §三）：
        // 写/删白名单（cache/codeCache/chaquopy 解包区/sources 脚本目录）。
        // 默认 audit（批次 #4 回归修复定稿：v1.0.6 的 release 恒 hard 曾致大量
        // py 源 PermissionError 全灭，写删只记 logcat 放行；import/进程/ctypes
        // 严格层在 audit 下不装——v1.0.5~1.0.7 恒装曾致 java 桥类源加载即挂）。
        // 宿主经 AIDL setFsGuardMode 运行时切换（写入开关开=off 全放行）。
        // 白名单用 JSON 字符串传参：Chaquopy 的 Java 数组转换器在
        // R8 minify 下失效（release 实锤 'Arrays$ArrayList' not iterable），
        // org.json 是平台 API 不受混淆影响。
        val roots = org.json.JSONArray()
            .put(cacheDir.absolutePath)
            .put(codeCacheDir.absolutePath)
            .put(File(filesDir, "chaquopy").absolutePath)
            .put(sourcesDir.absolutePath)
            .toString()
        fsGuard.callAttr(
            "install",
            roots,
            "audit",
            File(cacheDir, "tmp").absolutePath,
            sourcesDir.absolutePath,  // 保护区：区内 .py 执行副本不可写/删（防源互删），缓存数据放行
        )
        engine  // 触发 engine.manager 模块加载
        // 冒烟：import 链路自检 + fs_guard 防线 probe（结果看 logcat [smoke]/[PY-FS-PROBE]；
        // 失败不阻塞服务——健康态由 ping/call 报告）
        runCatching {
            Python.getInstance().getModule("engine.demo_source")
            val smoke = Python.getInstance().getModule("engine.smoke")
            smoke.callAttr("run", sourcesDir.absolutePath)
        }.onFailure { Log.w(TAG, "smoke failed: $it") }
        Log.i(TAG, "engine ready in ${System.currentTimeMillis() - t0}ms")
    }

    override fun onDestroy() {
        runCatching { engine.callAttr("stop") }
        super.onDestroy()
        // 进程自灭：Chaquopy 空进程内存重，等 LRU 回收不可接受——服务销毁
        // 即消灭。触发链：本体退出 shutdown（unbind+stopService）→ 或绑定者
        // 全部消失（onUnbind 的 stopSelf，覆盖本体被系统杀走不到清算的场景）
        Process.killProcess(Process.myPid())
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // NOT_STICKY：消费者仅 DsPlayer 本体，本体已退出时被杀不复活空服务
        return START_NOT_STICKY
    }

    override fun onUnbind(intent: Intent?): Boolean {
        // 绑定者全部解除即自停（stopSelf 连 WakeActivity startService 拉起的
        // started 状态一起清掉）——本体异常死亡时插件侧的自兜底
        stopSelf()
        return super.onUnbind(intent)
    }

    /**
     * 绑定方准入（2026-10-22 外部 2.1.9 报告 §1.7「双向校验」）。
     *
     * service 是 `exported="true"` + 隐式 action（本体 bindService 需要），
     * 这意味着**设备上任何应用**都能 bind 它，然后调 `execCode` / `loadSource`
     * 在本插件进程里跑任意 Python——而本进程持有 READ_EXTERNAL_STORAGE /
     * MANAGE_EXTERNAL_STORAGE / INTERNET。等于把「任意代码执行 + 全盘读」
     * 免费送给任何已安装应用。
     *
     * 不能靠 `android:permission` + signature 级自定义权限：插件与本体
     * 虽同用一把 keystore，但仍保留白名单 + 证书双判定（与本体侧一致）。
     *
     * 判定两条，命中任一即放行：
     * 1. **包名在白名单**（`com.zhulong.tv.*`）。包名在单台设备上唯一，
     *    真本体装着的时候第三方**占不到**这个名字——这条同时覆盖了
     *    「用户自己用别的 keystore 编译本体」的场景（自编译版本无需改插件）。
     * 2. **证书命中 [TRUSTED_CERTS]**：兜住包名白名单之外的官方构建（例如
     *    未来换 appId、企业定制包）。
     *
     * `Binder.getCallingUid()` 在 onBind 期间有效（onBind 由客户端的 bind
     * 事务触发），正好可以在交出 binder 之前完成判定。
     */
    private fun callerTrusted(): Boolean {
        val uid = try {
            android.os.Binder.getCallingUid()
        } catch (_: Throwable) {
            return false
        }
        // 自身进程（WakeActivity startService 后本体 bind 到同一 uid 的情况）
        if (uid == Process.myUid()) return true
        val pkgs = try {
            packageManager.getPackagesForUid(uid)
        } catch (_: Throwable) {
            null
        } ?: return false
        // ① 包名白名单（真本体独占该包名，冒充者必须先让用户卸掉真本体）
        if (pkgs.any { it in TRUSTED_PACKAGES }) {
            Log.i(TAG, "允许可信包名调用方：${pkgs.joinToString()}")
            return true
        }
        // ② 证书白名单（官方 release / 本机 debug 构建）
        for (pkg in pkgs) {
            val certs = try {
                certsOf(pkg)
            } catch (_: Throwable) {
                null
            } ?: continue
            if (certs.any { it in TRUSTED_CERTS }) return true
        }
        Log.w(TAG, "拒绝不可信调用方 uid=$uid pkgs=${pkgs.joinToString()}")
        return false
    }

    private fun certsOf(pkg: String): Set<String>? {
        val info = if (android.os.Build.VERSION.SDK_INT >= 28) {
            packageManager.getPackageInfo(
                pkg, android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES,
            )
        } else {
            @Suppress("DEPRECATION")
            packageManager.getPackageInfo(
                pkg, android.content.pm.PackageManager.GET_SIGNATURES,
            )
        }
        val signers = if (android.os.Build.VERSION.SDK_INT >= 28) {
            info.signingInfo?.apkContentsSigners
        } else {
            @Suppress("DEPRECATION")
            info.signatures
        } ?: return null
        if (signers.isEmpty()) return null
        return signers.mapTo(mutableSetOf()) {
            MessageDigest.getInstance("SHA-256").digest(it.toByteArray())
                .joinToString("") { b -> "%02x".format(b) }
        }
    }

    override fun onBind(intent: Intent?): IBinder? {
        // 准入失败返回 null = 绑定失败（调用方拿到 null binder 后自行超时/报错）。
        // 不抛异常：抛异常在部分 ROM 上会被系统转成 ANR 级日志噪音。
        return if (callerTrusted()) binder else null
    }

    private val binder = object : IPySpiderService.Stub() {

        override fun ping(): String = engine.callAttr("ping").toString()

        override fun loadSource(pfd: ParcelFileDescriptor?, fileName: String?): String {
            if (pfd == null) return """{"success":false,"error":"pfd is null"}"""
            return try {
                val bytes = ParcelFileDescriptor.AutoCloseInputStream(pfd).use { it.readBytes() }
                if (bytes.isEmpty()) return """{"success":false,"error":"empty source file"}"""
                val sha = MessageDigest.getInstance("SHA-256").digest(bytes)
                    .joinToString("") { "%02x".format(it) }
                // 形态按 magic 嗅探（docs/plugin/PY-SOURCE-PROTECT-RESEARCH.md
                // §四.3）：ELF → .so，CPython 3.12 pyc（cb 0d 0d 0a）→ .pyc，
                // 其余按明文 .py。落盘名带正确后缀，manager 才能选对 loader
                val ext = when {
                    bytes.size >= 4 && bytes[0] == 0x7F.toByte() &&
                        bytes[1] == 'E'.code.toByte() &&
                        bytes[2] == 'L'.code.toByte() &&
                        bytes[3] == 'F'.code.toByte() -> ".so"
                    bytes.size >= 4 && bytes[0] == 0xCB.toByte() &&
                        bytes[1] == 0x0D.toByte() &&
                        bytes[2] == 0x0D.toByte() &&
                        bytes[3] == 0x0A.toByte() -> ".pyc"
                    else -> ".py"
                }
                val dst = File(sourcesDir, "$sha$ext")
                if (!dst.exists()) {
                    // 临时文件 + rename 原子落盘，进程被杀不残留半截文件
                    val tmp = File(sourcesDir, "$sha$ext.tmp")
                    tmp.writeBytes(bytes)
                    if (!tmp.renameTo(dst)) {
                        tmp.delete()
                        // 同内容并发/残留场景：rename 失败但目标已存在则视为成功
                        if (!dst.exists()) return """{"success":false,"error":"rename failed"}"""
                    }
                }
                """{"success":true,"key":"$sha"}"""
            } catch (e: Exception) {
                Log.w(TAG, "loadSource failed: $e")
                """{"success":false,"error":"${e.message?.replace("\"", "'")}"}"""
            }
        }

        override fun call(key: String?, methodName: String?, env: String?, argsJson: String?): String {
            if (key.isNullOrBlank() || methodName.isNullOrBlank()) {
                return """{"success":false,"error":"key/method required"}"""
            }
            // 压权兜底：执行 py 的 Binder 线程移入 background 调度组（幂等，
            // Binder 线程池复用后持续生效）——lxml/pyquery 抢核时永远让路本体 UI
            Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
            val path = sourceFileOf(key)
            if (path == null) {
                return """{"success":false,"error":"unknown key (source not loaded)"}"""
            }
            return engine.callAttr(
                "call", path.absolutePath, methodName,
                env ?: "", argsJson ?: "[]",
            ).toString()
        }

        override fun callBigFile(
            key: String?, methodName: String?, env: String?, argsJson: String?,
            output: ParcelFileDescriptor?,
        ): String {
            if (output == null) return """{"success":false,"error":"output pfd required"}"""
            // 大响应二通道（engine>=1.1.0）：复用 call 的校验/压权/引擎调用，
            // 完整 envelope（含 success/error 语义）写宿主传来的 fd，不经
            // Binder 回包——响应大小上限=进程内存，与 T3 壳子同语义。
            // 上限不再设 10MB 一类人工闸：宿主只在 call() 回包失败后才走此路。
            val resp = call(key, methodName, env, argsJson)
            val bytes = resp.toByteArray(Charsets.UTF_8)
            try {
                ParcelFileDescriptor.AutoCloseOutputStream(output).use { it.write(bytes) }
            } catch (e: Exception) {
                Log.w(TAG, "callBigFile write failed: $e")
                return """{"success":false,"error":"${e.message?.replace("\"", "'")}"}"""
            }
            return """{"success":true,"file":true,"size":${bytes.size}}"""
        }

        override fun execCode(
            fileName: String?, code: String?, workDir: String?,
            output: ParcelFileDescriptor?,
        ): String {
            if (code.isNullOrEmpty()) return """{"success":false,"error":"code required"}"""
            if (output == null) return """{"success":false,"error":"output pfd required"}"""
            // 压权兜底同 call（幂等，Binder 线程复用后持续生效）
            Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
            // envelope 由 Python 层全 catch 构造（成功/异常均含 stdout/stderr），
            // Kotlin 只透传写 fd——不经 Binder 回包，无 1MB 上限
            val resp = try {
                engine.callAttr(
                    "exec_code", fileName ?: "<playground>", code, workDir ?: "",
                ).toString()
            } catch (e: Exception) {
                Log.w(TAG, "execCode failed: $e")
                """{"success":false,"error":"${e.message?.replace("\"", "'")}"}"""
            }
            val bytes = resp.toByteArray(Charsets.UTF_8)
            return try {
                ParcelFileDescriptor.AutoCloseOutputStream(output).use { it.write(bytes) }
                """{"success":true,"file":true,"size":${bytes.size}}"""
            } catch (e: Exception) {
                Log.w(TAG, "execCode write failed: $e")
                """{"success":false,"error":"${e.message?.replace("\"", "'")}"}"""
            }
        }

        override fun unloadSource(key: String?): String {
            if (key.isNullOrBlank()) return """{"success":false,"error":"key required"}"""
            val path = sourceFileOf(key)
            Log.i(TAG, "unloadSource key=$key file=${path?.absolutePath}")
            var evicted = 0
            if (path != null) {
                runCatching { evicted = engine.callAttr("evict_script", path.absolutePath).toInt() }
                    .onFailure { Log.w(TAG, "evict_script failed: $it") }
                path.delete()
            }
            return """{"success":true,"evicted":$evicted}"""
        }

        /// 按 sha key 找落盘源文件（三形态：.so > .pyc > .py，取最强保护，
        /// docs/plugin/PY-SOURCE-PROTECT-RESEARCH.md §四.3）；未落盘返回 null
        private fun sourceFileOf(key: String): File? {
            for (ext in listOf(".so", ".pyc", ".py")) {
                val f = File(sourcesDir, "$key$ext")
                if (f.exists()) return f
            }
            return null
        }

        override fun setFsGuardMode(mode: String?): String {
            // 写入开关（宿主插件中心 py 卡片）：off=全放行（开关开）/
            // audit=写删只记日志（默认）/ hard=拦截越界写删（严格诊断，
            // 严格层随 install 固化见 fs_guard.py docstring）
            val m = mode ?: "audit"
            return try {
                val applied = fsGuard.callAttr("set_mode", m).toString()
                """{"success":true,"mode":"$applied"}"""
            } catch (e: Exception) {
                """{"success":false,"error":"${e.message?.replace("\"", "'")}"}"""
            }
        }
    }
}
