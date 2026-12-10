package com.dsplayer.plugin.python

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.Process
import android.util.Log
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import com.cmplayer.plugin.python.IPySpiderService
import java.io.File
import java.security.MessageDigest

/**
 * Python 爬虫引擎服务（docs/plugin/PY-PLUGIN-DESIGN.md §3.3/§五）。
 *
 * Stage 5d 起内置进主程序（:py 独立进程，同 app 同签名）：
 * 不再是独立插件 APK，不再有跨应用 IPC 边界——`exported=false`，
 * 旧的 TRUSTED_CERTS / TRUSTED_PACKAGES 双向校验已随内置删除
 * （同进程 bind 时调用方 uid 就是自身，无需校验）。
 *
 * 懒启动：仅本体 bindService 时创建（同进程显式 Intent）。
 * onCreate 同步完成 Python.start + 引擎模块加载（一次性 1~2s，
 * bind 流程内阻塞无 ANR 风险），onServiceConnected 返回后调用方即可用。
 * onDestroy 的 killProcess 只杀 :py 进程，不碰主进程。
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
        // 绑定者全部解除即自停——本体异常死亡时服务端的自兜底
        stopSelf()
        return super.onUnbind(intent)
    }

    override fun onBind(intent: Intent?): IBinder? {
        // 内置后同 app 同进程绑定（exported=false），无跨应用调用方，
        // 不再做信任检查，直接交出 binder。
        return binder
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

        override fun setConfigAuth(host: String?, header: String?): String {
            // 配置认证记账：py 源 requests 请求同 host 干净地址时
            // 自动补 Basic 头（http_pool.set_config_auth）。
            return try {
                val pool = Python.getInstance().getModule("engine.http_pool")
                pool.callAttr("set_config_auth", host ?: "", header ?: "")
                """{"success":true}"""
            } catch (e: Exception) {
                """{"success":false,"error":"${e.message?.replace("\"", "'")}"}"""
            }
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
