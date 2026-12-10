package com.dsplayer.ds_player

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import android.widget.Toast
import androidx.appcompat.widget.SwitchCompat
import com.dsplayer.jar.JarLoader
import com.google.android.material.materialswitch.MaterialSwitch
import com.github.catvod.Proxy
import com.github.catvod.Runtime
import com.github.catvod.crawler.Spider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.InputStream
import java.lang.ref.WeakReference
import java.util.concurrent.Executors

/**
 * Jar 爬虫桥（J1，jar-plan.md）：MethodChannel 'com.dsplayer/jar_spider' →
 * 主进程 DexClassLoader 加载 jar → 反射实例化 csp_ spider → 调六方法。
 *
 * 线程模型（照 PyPluginBridge 的 asyncCall 范式）：spider 方法是同步阻塞
 * 网络调用，一律切后台池（固定 4 线程），结果/异常回主线程。MethodChannel
 * 的 Result 允许后台线程外再 post 回主线程回复，与 py 桥同款。
 *
 * 方法（J2 的 JarSpiderClient 直接用这套签名，J1 只做到能通）：
 * - ping：{ok:true}
 * - loadJar {jar}：下载/拷贝并加载 jar（远程 url;md5;hash / 本地路径 /
 *   file:// / assets），返回 {ok:true}；失败走 result.error JAR_FAILED。
 * - listSpiders {jar}：返回 {spiders:[csp_XXX, ...]}。
 * - call {jar, key, api, ext, method, args}：取缓存 spider 实例（没有则
 *   实例化 + init(ext)），调一个方法，返回 JSON 字符串；method 见
 *   [invokeSpider]（六方法 + liveContent/action/manualVideoCheck/isVideoFormat）。
 * - proxy {jar, params}：调 jar 里 com.github.catvod.spider.Proxy 的
 *   proxy(Map)，返回 {code, contentType, data(base64)}；无匹配返回 404 空体。
 * - jsonExt {jar, key, jxs, url} / jsonExtMix {jar, flag, key, name, jxs, url}：
 *   调 jar 里 Json* / Mix* 解析器（J2 解析池用），返回 JSON 字符串。
 * - clear：清掉全部 spider 实例与 DexClassLoader 缓存。
 *
 * 已知未完成（J2/J3 再做，不在本桥）：
 * - spider.js.eval：vox.jar 里没有任何爬虫引用 catvod Js（dex 字符串表实测
 *   零命中），网盘源用不上；等 J2 接 CMplayer 的 QJS 引擎再补。
 * - 本地 proxy HTTP 服务：catvod Proxy.getUrl 指的 127.0.0.1 代理服务本壳
 *   没有；J2 走 proxy() 直调，不经过 HTTP 服务。
 * - 大响应：proxy 的 data 走 base64 过通道，适合图片/小清单；播直链本身
 *   不走这里（playerContent 只返回 URL 字符串）。
 */
object JarSpiderBridge {
    private const val TAG = "JarSpiderBridge"
    private const val CHANNEL = "com.dsplayer/jar_spider"

    // 后台执行池：spider 调用是同步阻塞网络，固定 4 线程；一个源的失控调用
    // 不得挤占全部槽位（py 桥 8 线程的同款考虑，jar 源并发量小，4 够了）。
    private val bridgePool = Executors.newFixedThreadPool(4)
    private val main = Handler(Looper.getMainLooper())

    private lateinit var loader: JarLoader
    private lateinit var channel: MethodChannel

    // 宿主 Activity（register 时的 FlutterActivity；WeakReference 防
    // 引擎重建后旧 Activity 泄漏；Runtime.activity() 侧再判
    // isFinishing/isDestroyed，见 catvod Runtime）。
    private var activityRef: WeakReference<Activity>? = null

    // 2.2.46 取证：蜘蛛 classloader 链只记一次/类；生命周期回调只注册
    // 一次（2.2.44 证据里重开后 lifecycle 行成双，就是重复注册）。
    private val seenSpiderLoaders = mutableSetOf<String>()
    @Volatile
    private var lifecycleTraceRegistered = false

    fun register(act: Activity, messenger: BinaryMessenger) {
        // catvod 运行时上下文：Path/Local/Prefers 全靠 Runtime.context()，
        // 必须在任何 jar 调用前置位（register 在 configureFlutterEngine 调，
        // 早于任何 Dart 调用）。
        val appContext = act.applicationContext
        Runtime.set(appContext)
        // 2.2.23 宿主能力接线（FongMi App.attachBaseContext 同款）：
        // 没接之前 Spider.getActivity() 恒 null、Runtime.toast() 空指针。
        // 2.2.42 接回 Runtime.setDialog（2.2.38 删过）：2.2.41 追踪证明
        // 蜘蛛 detailContent 返回空、Dart 走完后原生层杀进程——蜘蛛在
        // detailContent 里要弹登录框，通道不在就回空。接回自研原生框
        // SpiderDialog（容错解析 + DialogTrace 全程记录蜘蛛的 dialog
        // 请求与结果），框出来是修复、没出来也有实锤。setActivity 留着：
        // 蜘蛛可能用 Spider.getActivity() 做非弹框的事。
        // Dart 侧蜘蛛弹窗服务（lib/services/jar_plugin/spider_dialog*）自
        // 2.2.26 起休眠，本版不动（另行清理）。
        activityRef = WeakReference(act)
        // 2.2.44 取证一次记全：Runtime 与 JarLoader 的取证钩子接到
        // DialogTrace（同一追踪文件），再记宿主身份快照、Activity
        // 生命周期与未捕获异常。背景：2.2.42 证明蜘蛛 detailContent
        // 返回空、从不调 dialog、约 1 秒后原生层杀进程；这一版把
        // 蜘蛛每次调用、每次碰宿主接口、每次类查找、线程变化、
        // Activity 变化全记下来，一次看清它死之前做了什么。
        Runtime.trace = java.util.function.Consumer { line ->
            DialogTrace.log("runtime", line)
        }
        JarLoader.traceSink = java.util.function.Consumer { line ->
            DialogTrace.log("jar", line)
        }
        logHostIdentity(act)
        probeSwitchWidgets(act, appContext)
        registerLifecycleTrace(act)
        installUncaughtTrace()
        Runtime.setActivity { activityRef?.get() }
        Runtime.setToast { text ->
            DialogTrace.log("toast", text)
            main.post {
                Toast.makeText(appContext, text, Toast.LENGTH_SHORT).show()
            }
        }
        Runtime.setDialog { options, callback ->
            SpiderDialog.show(options, callback)
        }
        loader = JarLoader(appContext)
        channel = MethodChannel(messenger, CHANNEL)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ping" -> result.success(mapOf("ok" to true))
                // 网关实际端口同步给 catvod Proxy（FongMi Server 启动时
                // Proxy.set(port) 同款）：不设时 Proxy.port 恒 -1，蜘蛛
                // proxyUrl() 拼出 http://127.0.0.1:-1/proxy 播放必失败
                // （哔哩 jar 源详情正常、播放失败实锤链，2026-12-10）。
                "setProxyPort" -> {
                    val port = call.argument<Int>("port") ?: -1
                    Proxy.set(port)
                    DialogTrace.log("bridge", "setProxyPort $port")
                    result.success(mapOf("ok" to true))
                }
                "setConfigAuth" -> {
                    // 配置认证记账（2.2.69）：host→Basic 头进 catvod
                    // OkHttp 拦截器，蜘蛛/jar 下载同 host 请求自动补头
                    val host = call.argument<String>("host") ?: ""
                    val header = call.argument<String>("header") ?: ""
                    com.github.catvod.net.interceptor.ConfigAuthInterceptor.set(host, header)
                    result.success(mapOf("ok" to true))
                }
                "loadJar" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    val mainJar = call.argument<String>("mainJar") ?: ""
                    DialogTrace.log("bridge", "loadJar jar=${jar.take(120)}")
                    asyncCall(result) {
                        loader.dex(jar, mainJar)
                        mapOf("ok" to true)
                    }
                }
                "listSpiders" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    DialogTrace.log("bridge", "listSpiders jar=${jar.take(120)}")
                    asyncCall(result) {
                        mapOf("spiders" to loader.listSpiders(jar))
                    }
                }
                "call" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    val mainJar = call.argument<String>("mainJar") ?: ""
                    val key = call.argument<String>("key") ?: ""
                    val api = call.argument<String>("api") ?: ""
                    val ext = call.argument<String>("ext") ?: ""
                    val method = call.argument<String>("method") ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val args = call.argument<Map<String, Any?>>("args") ?: emptyMap()
                    asyncCall(result) {
                        val spider = loader.getSpider(key, api, ext, jar, mainJar)
                        invokeSpider(spider, method, args)
                    }
                }
                "proxy" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    val mainJar = call.argument<String>("mainJar") ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val params = call.argument<Map<String, String>>("params") ?: emptyMap()
                    DialogTrace.log("bridge", "proxy params=${params.keys}")
                    asyncCall(result) {
                        proxyResult(loader.proxyFor(jar, mainJar, params))
                    }
                }
                "jsonExt" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    val key = call.argument<String>("key") ?: ""
                    DialogTrace.log("bridge", "jsonExt key=$key")
                    @Suppress("UNCHECKED_CAST")
                    val jxs = call.argument<Map<String, String>>("jxs") ?: emptyMap()
                    val url = call.argument<String>("url") ?: ""
                    asyncCall(result) {
                        loader.jsonExtFor(jar, key, LinkedHashMap(jxs), url).toString()
                    }
                }
                "jsonExtMix" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    val flag = call.argument<String>("flag") ?: ""
                    val key = call.argument<String>("key") ?: ""
                    val name = call.argument<String>("name") ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val jxs = call.argument<Map<String, Any?>>("jxs") ?: emptyMap()
                    val url = call.argument<String>("url") ?: ""
                    asyncCall(result) {
                        val nested = LinkedHashMap<String, HashMap<String, String>>()
                        for ((k, v) in jxs) {
                            @Suppress("UNCHECKED_CAST")
                            val inner = (v as? Map<String, String>) ?: emptyMap()
                            nested[k] = HashMap(inner)
                        }
                        loader.jsonExtMixFor(jar, flag, key, name, nested, url).toString()
                    }
                }
                "clear" -> {
                    asyncCall(result) {
                        loader.clear()
                        mapOf("ok" to true)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    // spider 六方法 + 常用附加方法。返回一律 JSON 字符串（bool 方法返回
    // "true"/"false"）；J2 的 JarSpiderClient 按方法名传 args。
    // 2.2.44 取证：每次调用的开始/回来/抛错全记（方法、蜘蛛类、线程、
    // 耗时、结果长度）；detailContent/action 回来后再记三轮线程快照
    // （+500ms/+1500ms/+3000ms）——蜘蛛若派了延迟杀进程的线程，
    // 快照里多出的线程名与出现时刻就是证据。
    private fun invokeSpider(spider: Spider, method: String, args: Map<String, Any?>): String {
        val t0 = System.nanoTime()
        logSpiderLoaderChain(spider)
        DialogTrace.log(
            "invoke",
            "start method=$method spider=${spider.javaClass.name} " +
                "thread=${Thread.currentThread().name} args=${argsSummary(method, args)}",
        )
        try {
            val result = invokeSpiderInner(spider, method, args)
            val ms = (System.nanoTime() - t0) / 1_000_000
            DialogTrace.log(
                "invoke",
                "return method=$method ms=$ms len=${result.length} empty=${result.isEmpty()}",
            )
            // 2.2.46 取证：分类/首页原始 JSON 入追踪——看蜘蛛给咱们的
            // 卡片原始形态（vod_tag 等），与它在 OK 里的行为对照。
            if (method == "homeContent" || method == "homeVideoContent" ||
                method == "categoryContent"
            ) {
                logRawResult(method, result)
            }
            if (method == "detailContent" || method == "action") {
                scheduleThreadSnapshots(method)
            }
            return result
        } catch (e: Throwable) {
            val ms = (System.nanoTime() - t0) / 1_000_000
            DialogTrace.log(
                "invoke",
                "throw method=$method ms=$ms ${e.javaClass.name}: ${e.message}",
            )
            // 2.2.50 取证：抛错时把完整调用栈记进追踪（此前只有异常
            // 一行，闪电 4K「切换域名」NPE 定不了是哪一行空指针）。
            logThrowStack(method, e)
            throw e
        }
    }

    /** 2.2.46 取证：蜘蛛实例的 classloader 链（载荷 loader 结构）。 */
    private fun logSpiderLoaderChain(spider: Spider) {
        try {
            val cls = spider.javaClass
            if (!seenSpiderLoaders.add(cls.name)) return
            val chain = StringBuilder()
            var loader: ClassLoader? = cls.classLoader
            var depth = 0
            while (loader != null && depth < 8) {
                if (chain.isNotEmpty()) chain.append(" <- ")
                chain.append(loader.javaClass.name)
                loader = loader.parent
                depth++
            }
            DialogTrace.log("loader", "spider=${cls.name} chain=$chain")
        } catch (_: Throwable) {
        }
    }

    /** 2.2.46 取证：原始结果分片入追踪（DialogTrace 单行截 2000）。 */
    private fun logRawResult(method: String, result: String) {
        try {
            val chunks = result.chunked(1800)
            for ((i, chunk) in chunks.withIndex()) {
                if (i >= 4) {
                    DialogTrace.log("raw", "$method truncated totalLen=${result.length}")
                    break
                }
                DialogTrace.log("raw", "$method[$i] $chunk")
            }
            if (chunks.isEmpty()) {
                DialogTrace.log("raw", "$method empty")
            }
        } catch (_: Throwable) {
        }
    }

    /**
     * 2.2.50 取证：蜘蛛抛错时把调用栈分片记进追踪（DialogTrace 单行
     * 截 2000，按 1800 分片；每层 cause 最多 30 帧、cause 链最多
     * 3 层）。只记类名/方法名/行号，不记参数值。取证失败不挡原抛错。
     */
    private fun logThrowStack(method: String, e: Throwable) {
        try {
            var cur: Throwable? = e
            var depth = 0
            while (cur != null && depth < 3) {
                val sb = StringBuilder()
                sb.append("throw-stack method=$method depth=$depth ")
                sb.append(cur.javaClass.name).append(": ").append(cur.message)
                for (frame in cur.stackTrace.take(30)) {
                    sb.append(" | ").append(frame.className).append('.')
                        .append(frame.methodName).append(':').append(frame.lineNumber)
                }
                val text = sb.toString()
                val chunks = text.chunked(1800)
                for ((i, chunk) in chunks.withIndex()) {
                    if (i >= 6) {
                        DialogTrace.log("invoke", "throw-stack truncated totalLen=${text.length}")
                        break
                    }
                    DialogTrace.log("invoke", chunk)
                }
                cur = cur.cause
                depth++
            }
        } catch (_: Throwable) {
        }
    }

    /**
     * 2.2.50 开关探针：蜘蛛自绘框的开关行在 2.2.49 真机仍只有纯行
     * （录屏实锤），追踪显示蜘蛛经 Runtime.context() 拿到的是
     * Application——MaterialSwitch 用非 Material3 主题的 Context
     * 构造会抛 IllegalArgumentException，蜘蛛兜底成纯行。2.2.49
     * 只换了 Activity 的 NormalTheme，Application 没设主题（平台
     * 默认），本版给 application 补 @style/NormalTheme。探针在
     * register 时分别用 Application 与 Activity 两个 Context 试造
     * MaterialSwitch / SwitchCompat，把成败记进追踪，真机一次
     * 定罪主题链是否已通。只构造不挂载，失败不挡 register。
     */
    private fun probeSwitchWidgets(act: Activity, appContext: android.content.Context) {
        fun probe(name: String, make: () -> Any) {
            try {
                make()
                DialogTrace.log("probe", "$name ok")
            } catch (t: Throwable) {
                DialogTrace.log(
                    "probe",
                    "$name throw ${t.javaClass.name}: ${t.message?.take(160)}",
                )
            }
        }
        probe("materialSwitch-app") { MaterialSwitch(appContext) }
        probe("materialSwitch-act") { MaterialSwitch(act) }
        // 2.2.51：显式套 NormalTheme 再试造，区分「样式链本身坏」
        // 与「Context 主题没应用上」——2.2.50 探针两 Context 都抛
        // AppCompat 检查，真因是 values-v27 等限定目录的 NormalTheme
        // 父主题仍是平台 Theme.Light/Black（API 27+ 设备命中 v27
        // 变体），本版已把三个限定变体的父主题一并换 Material3。
        probe("materialSwitch-wrap") {
            MaterialSwitch(
                android.view.ContextThemeWrapper(appContext, R.style.NormalTheme),
            )
        }
        probe("switchCompat-app") { SwitchCompat(appContext) }
        probe("switchCompat-act") { SwitchCompat(act) }
    }

    /** 取证用参数摘要：只记定位关键字段，不记 ext（可能含 token）。 */
    private fun argsSummary(method: String, args: Map<String, Any?>): String =
        when (method) {
            "detailContent" -> "ids=${(args["ids"] as? List<*>)?.map { it.toString() }}"
            "action" -> "action=${args["action"]}"
            "categoryContent" -> "tid=${args["tid"]} pg=${args["pg"]}"
            "searchContent" -> "key=${args["key"]} pg=${args["pg"]}"
            "playerContent" -> "flag=${args["flag"]} id=${args["id"]}"
            else -> "keys=${args.keys}"
        }

    /** detail/action 回来后的线程快照（延迟杀进程线程的证据）。 */
    private fun scheduleThreadSnapshots(method: String) {
        for (delay in longArrayOf(500, 1500, 3000)) {
            main.postDelayed({
                try {
                    val names = Thread.getAllStackTraces().keys
                        .map { it.name }
                        .sorted()
                    DialogTrace.log(
                        "threads",
                        "after $method +${delay}ms count=${names.size} " +
                            names.joinToString(",").take(1500),
                    )
                } catch (_: Throwable) {
                }
            }, delay)
        }
    }

    /** 宿主身份快照：蜘蛛若查宿主身份，查的就是这些。 */
    private fun logHostIdentity(act: Activity) {
        try {
            val app = act.application
            val pm = act.packageManager
            val pkg = act.packageName
            var cert = "unavailable"
            var version = "?"
            try {
                val info = pm.getPackageInfo(pkg, android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES)
                version = info.versionName ?: "?"
                val signers = info.signingInfo?.apkContentsSigners
                if (!signers.isNullOrEmpty()) {
                    val digest = java.security.MessageDigest.getInstance("SHA-256")
                        .digest(signers[0].toByteArray())
                    cert = digest.joinToString("") { "%02x".format(it) }.take(16)
                }
            } catch (_: Throwable) {
            }
            DialogTrace.log(
                "host",
                "pkg=$pkg app=${app.javaClass.name} activity=${act.javaClass.name} " +
                    "version=$version certSha256=$cert sdk=${android.os.Build.VERSION.SDK_INT} " +
                    "model=${android.os.Build.MODEL}",
            )
        } catch (_: Throwable) {
        }
    }

    /** Activity 生命周期取证：蜘蛛若自己起 Activity 或 finish 宿主，这里留痕。 */
    private fun registerLifecycleTrace(act: Activity) {
        if (lifecycleTraceRegistered) return
        lifecycleTraceRegistered = true
        try {
            act.application.registerActivityLifecycleCallbacks(
                object : android.app.Application.ActivityLifecycleCallbacks {
                    override fun onActivityCreated(a: Activity, b: android.os.Bundle?) =
                        DialogTrace.log("lifecycle", "created ${a.javaClass.name}")
                    override fun onActivityStarted(a: Activity) =
                        DialogTrace.log("lifecycle", "started ${a.javaClass.name}")
                    override fun onActivityResumed(a: Activity) =
                        DialogTrace.log("lifecycle", "resumed ${a.javaClass.name}")
                    override fun onActivityPaused(a: Activity) =
                        DialogTrace.log("lifecycle", "paused ${a.javaClass.name}")
                    override fun onActivityStopped(a: Activity) =
                        DialogTrace.log("lifecycle", "stopped ${a.javaClass.name}")
                    override fun onActivitySaveInstanceState(a: Activity, b: android.os.Bundle) = Unit
                    override fun onActivityDestroyed(a: Activity) =
                        DialogTrace.log("lifecycle", "destroyed ${a.javaClass.name}")
                },
            )
        } catch (_: Throwable) {
        }
    }

    /** 未捕获异常取证：记下后交回原处理器（不改变崩溃语义）。 */
    private fun installUncaughtTrace() {
        try {
            val prev = Thread.getDefaultUncaughtExceptionHandler()
            Thread.setDefaultUncaughtExceptionHandler { t, e ->
                DialogTrace.log(
                    "uncaught",
                    "thread=${t.name} ${e.javaClass.name}: ${e.message}",
                )
                prev?.uncaughtException(t, e)
            }
        } catch (_: Throwable) {
        }
    }

    private fun invokeSpiderInner(spider: Spider, method: String, args: Map<String, Any?>): String {
        return when (method) {
            "homeContent" -> spider.homeContent(args["filter"] as? Boolean ?: true)
            "homeVideoContent" -> spider.homeVideoContent()
            "categoryContent" -> spider.categoryContent(
                args["tid"] as? String ?: "",
                args["pg"] as? String ?: "1",
                args["filter"] as? Boolean ?: true,
                HashMap(
                    (args["extend"] as? Map<*, *>)
                        ?.entries?.associate { it.key.toString() to it.value.toString() }
                        ?: emptyMap(),
                ),
            )
            "detailContent" -> spider.detailContent(
                (args["ids"] as? List<*>)?.map { it.toString() } ?: emptyList(),
            )
            "searchContent" -> spider.searchContent(
                args["key"] as? String ?: "",
                args["quick"] as? Boolean ?: false,
                args["pg"] as? String ?: "1",
            )
            "playerContent" -> spider.playerContent(
                args["flag"] as? String ?: "",
                args["id"] as? String ?: "",
                (args["vipFlags"] as? List<*>)?.map { it.toString() } ?: emptyList(),
            )
            "liveContent" -> spider.liveContent(args["url"] as? String ?: "")
            "action" -> spider.action(args["action"] as? String ?: "")
            "manualVideoCheck" -> spider.manualVideoCheck().toString()
            "isVideoFormat" -> spider.isVideoFormat(args["url"] as? String ?: "").toString()
            else -> throw IllegalArgumentException("Unknown spider method: $method")
        }
    }

    // Proxy.proxy 返回 Object[]{code:Int, contentType:String, body:InputStream}
    //（Spider.proxy 默认实现同款三元组）；无匹配时 JarLoader.proxy 返回 null，
    // 按 FongMi 的 SiteApi 语义当 404 空体。
    private fun proxyResult(res: Array<Any>?): Map<String, Any?> {
        if (res == null || res.size < 3) {
            return mapOf("code" to 404, "contentType" to "text/plain", "data" to "")
        }
        val code = (res[0] as? Number)?.toInt() ?: 0
        val contentType = res[1] as? String ?: "application/octet-stream"
        val data = when (val d = res[2]) {
            is ByteArray -> d
            is InputStream -> d.use { it.readBytes() }
            else -> ByteArray(0)
        }
        // 四元组 headers 透传（2.2.62）：Response 归一化带回的响应头
        // （如解析结果的防盗链头）经 Dart 网关 _writeProxyResult 回写。
        val headers = (res.getOrNull(3) as? Map<*, *>)
            ?.entries?.associate { it.key.toString() to it.value.toString() }
            ?: emptyMap()
        return mapOf(
            "code" to code,
            "contentType" to contentType,
            "data" to Base64.encodeToString(data, Base64.NO_WRAP),
            "headers" to headers,
        )
    }

    /** 后台线程池执行；结果/异常回主线程（照 PyPluginBridge.asyncCall）。 */
    private fun asyncCall(result: MethodChannel.Result, block: () -> Any?) {
        if (!::loader.isInitialized) {
            result.error("JAR_FAILED", "JarLoader not initialized", null)
            return
        }
        bridgePool.execute {
            try {
                val reply = block()
                main.post { result.success(reply) }
            } catch (e: Throwable) {
                // 异常/Error 类名+消息透传 Dart（SpiderLoadException / NoClassDefFoundError /
                // StackOverflowError / 网络异常都在这——爬虫抛 java.lang.Error（类找不到、
                // 栈溢出、静态初始化失败）时 Exception 接不住、桥线程未捕获会直接杀进程，
                // 故这里必须接 Throwable；ext 不记日志，里面可能有 token）。
                val msg = "${e.javaClass.simpleName}: ${e.message}"
                Log.w(TAG, "jar call failed: $msg")
                main.post { result.error("JAR_FAILED", msg, null) }
            }
        }
    }
}
