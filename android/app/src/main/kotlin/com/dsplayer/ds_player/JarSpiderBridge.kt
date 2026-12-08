package com.dsplayer.ds_player

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import android.widget.Toast
import com.dsplayer.jar.JarLoader
import com.github.catvod.Runtime
import com.github.catvod.crawler.Spider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.InputStream
import java.lang.ref.WeakReference
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.function.Function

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

    // 在途蜘蛛弹窗（requestId → 待回填 future + 蜘蛛实时更新回调）：
    // showSpiderDialog 建 future 立刻返回给蜘蛛，Dart 弹框回结果后
    // spiderDialogResult 回填；非关闭按钮走 spiderDialogEvent 往返。
    // 两端都可能先到——Dart 回结果/事件时查不到即报 SPIDER_DIALOG_GONE。
    private val pendingDialogs = ConcurrentHashMap<String, SpiderDialogRequest>()

    private class SpiderDialogRequest(
        val future: CompletableFuture<String>,
        val callback: Function<String, CompletableFuture<String>>?,
    )

    fun register(act: Activity, messenger: BinaryMessenger) {
        // catvod 运行时上下文：Path/Local/Prefers 全靠 Runtime.context()，
        // 必须在任何 jar 调用前置位（register 在 configureFlutterEngine 调，
        // 早于任何 Dart 调用）。
        val appContext = act.applicationContext
        Runtime.set(appContext)
        // 2.2.23 宿主能力接线（FongMi App.attachBaseContext 同款）：
        // 没接之前 Spider.getActivity() 恒 null、Runtime.toast() 空指针、
        // Runtime.dialog() 报「Dialog requires a compatible App」——
        // 配置中心点卡闪退与网盘登录弹不出框的根子都在这。
        activityRef = WeakReference(act)
        Runtime.setActivity { activityRef?.get() }
        Runtime.setToast { text ->
            main.post {
                Toast.makeText(appContext, text, Toast.LENGTH_SHORT).show()
            }
        }
        Runtime.setDialog { options, callback ->
            showSpiderDialog(options, callback)
        }
        loader = JarLoader(appContext)
        channel = MethodChannel(messenger, CHANNEL)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ping" -> result.success(mapOf("ok" to true))
                "loadJar" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    asyncCall(result) {
                        loader.dex(jar)
                        mapOf("ok" to true)
                    }
                }
                "listSpiders" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    asyncCall(result) {
                        mapOf("spiders" to loader.listSpiders(jar))
                    }
                }
                "call" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    val key = call.argument<String>("key") ?: ""
                    val api = call.argument<String>("api") ?: ""
                    val ext = call.argument<String>("ext") ?: ""
                    val method = call.argument<String>("method") ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val args = call.argument<Map<String, Any?>>("args") ?: emptyMap()
                    asyncCall(result) {
                        val spider = loader.getSpider(key, api, ext, jar)
                        invokeSpider(spider, method, args)
                    }
                }
                "proxy" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val params = call.argument<Map<String, String>>("params") ?: emptyMap()
                    asyncCall(result) {
                        proxyResult(loader.proxyFor(jar, params))
                    }
                }
                "jsonExt" -> {
                    val jar = call.argument<String>("jar") ?: ""
                    val key = call.argument<String>("key") ?: ""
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
                // 蜘蛛弹窗回填（Dart SpiderDialogService 调）：
                // spiderDialogResult：用户点了按钮/关了框，future 回填
                // （result=null=关框/取消；error= Dart 侧解析失败，
                // future 异常完成，蜘蛛 dialog() 侧抛错，与 FongMi
                // SpiderDialog.completeExceptionally 同语义）。
                // spiderDialogEvent：非关闭按钮的实时更新往返——调蜘蛛
                // 的 callback（catvod Dialog.enqueue，只是入队不阻塞），
                // 等蜘蛛回更新 JSON 再复 result（主线程复，与 asyncCall
                // 同款「后台等、主线程复」；callback.apply 本身不阻塞）。
                "spiderDialogResult" -> {
                    val requestId = call.argument<String>("requestId") ?: ""
                    val request = pendingDialogs.remove(requestId)
                    if (request == null) {
                        result.error(
                            "SPIDER_DIALOG_GONE",
                            "Unknown spider dialog request: $requestId",
                            null,
                        )
                    } else {
                        val error = call.argument<String>("error")
                        if (error != null) {
                            request.future.completeExceptionally(
                                IllegalArgumentException(error),
                            )
                        } else {
                            request.future.complete(
                                call.argument<String>("result"),
                            )
                        }
                        result.success(null)
                    }
                }
                "spiderDialogEvent" -> {
                    val requestId = call.argument<String>("requestId") ?: ""
                    val event = call.argument<String>("event") ?: ""
                    val request = pendingDialogs[requestId]
                    val callback = request?.callback
                    if (request == null) {
                        result.error(
                            "SPIDER_DIALOG_GONE",
                            "Unknown spider dialog request: $requestId",
                            null,
                        )
                    } else if (callback == null) {
                        result.error(
                            "SPIDER_DIALOG_NO_CALLBACK",
                            "Spider dialog has no callback",
                            null,
                        )
                    } else {
                        try {
                            callback.apply(event).whenComplete { value, error ->
                                main.post {
                                    if (error != null) {
                                        result.error(
                                            "SPIDER_DIALOG_EVENT_FAILED",
                                            "${error.javaClass.simpleName}: ${error.message}",
                                            null,
                                        )
                                    } else {
                                        result.success(value)
                                    }
                                }
                            }
                        } catch (e: Throwable) {
                            result.error(
                                "SPIDER_DIALOG_EVENT_FAILED",
                                "${e.javaClass.simpleName}: ${e.message}",
                                null,
                            )
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    // spider 六方法 + 常用附加方法。返回一律 JSON 字符串（bool 方法返回
    // "true"/"false"）；J2 的 JarSpiderClient 按方法名传 args。
    private fun invokeSpider(spider: Spider, method: String, args: Map<String, Any?>): String {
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

    // 蜘蛛弹窗（Runtime.dialog 的宿主实现，FongMi SpiderDialog::show
    // 同款语义）：建 future 立刻返回，不阻塞蜘蛛工作线程；Dart 侧
    // SpiderDialogService 弹框、回结果后 spiderDialogResult 回填。
    // 无可用 Activity 时直接异常完成（FongMi 抛的
    // "No Activity available for dialog" 原句），蜘蛛 dialog() 侧
    // 抛错、桥 asyncCall 接住回 JAR_FAILED，不杀进程。
    // 注意：invokeMethod 必须在主线程调，蜘蛛工作线程来时先 main.post。
    private fun showSpiderDialog(
        options: String,
        callback: Function<String, CompletableFuture<String>>?,
    ): CompletableFuture<String> {
        val future = CompletableFuture<String>()
        val activity = activityRef?.get()
        if (activity == null || activity.isFinishing || activity.isDestroyed) {
            future.completeExceptionally(
                IllegalStateException("No Activity available for dialog"),
            )
            return future
        }
        val requestId = UUID.randomUUID().toString()
        pendingDialogs[requestId] = SpiderDialogRequest(future, callback)
        main.post {
            channel.invokeMethod(
                "showSpiderDialog",
                mapOf(
                    "requestId" to requestId,
                    "options" to options,
                    "hasCallback" to (callback != null),
                ),
            )
        }
        return future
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
        val data = (res[2] as? InputStream)?.use { it.readBytes() } ?: ByteArray(0)
        return mapOf(
            "code" to code,
            "contentType" to contentType,
            "data" to Base64.encodeToString(data, Base64.NO_WRAP),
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
