package com.dsplayer.ds_player.kernel_bridge

import android.app.Activity
import android.os.Handler
import android.os.Looper
import com.dsplayer.plugin.ijk.IjkKernelBridge
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

/**
 * 桥接式内核宿主（docs/player/BRIDGE-KERNEL-DESIGN.md）。
 *
 * 与 so-dlopen 型内核插件（MPV/QJS/FJS 走 DynamicLibrary）不同：IJK
 * 播放器 API 在 Java 层。Stage 5c 起 IJK 内置：桥实现类 IjkKernelBridge
 * 随主程序打包，"load" 直接实例化（不再走插件 APK 的 PathClassLoader
 * 加载，也无签名校验/包探测——桥就是主程序自己的代码）。
 *
 * 桥 = 进程内单例（同进程一个桥，桥内自管播放器实例与懒重建）；
 * SurfaceProducer 每次内核会话建一个，releaseTexture 时释放。
 */
object KernelBridgeHost {
    private const val CHANNEL = "com.dsplayer/kernel_bridge"

    private val mainHandler = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var engine: FlutterEngine? = null
    private var producer: TextureRegistry.SurfaceProducer? = null
    private var bridge: IKernelBridge? = null

    /** 事件转发：桥回调线程 → 主线程 → Dart（MethodChannel 约定主线程调用） */
    private val sink = IKernelEventSink { event ->
        mainHandler.post { channel?.invokeMethod("event", event) }
    }

    fun register(activity: Activity, messenger: BinaryMessenger, flutterEngine: FlutterEngine) {
        engine = flutterEngine
        channel = MethodChannel(messenger, CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                try {
                    handle(activity, call, result)
                } catch (e: Throwable) {
                    result.error("BRIDGE_ERR", e.toString(), null)
                }
            }
        }
    }

    private fun handle(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "load" -> {
                // Stage 5c 起 IJK 内置：桥类随主程序打包，直接实例化，不再
                // 走插件 APK 的 PathClassLoader 加载（无签名校验、无包探测
                // ——桥就是主程序自己的代码）。Dart 侧不再传 package/lib/
                // className 参数（忽略传入值）。
                if (bridge == null) {
                    val b = IjkKernelBridge()
                    b.init(
                        activity.applicationContext,
                        activity.applicationInfo.nativeLibraryDir,
                    )
                    b.setEventSink(sink)
                    bridge = b
                }
                result.success(
                    mapOf("libDir" to activity.applicationInfo.nativeLibraryDir)
                )
            }
            "createTexture" -> {
                producer?.release()
                val p = engine?.renderer?.createSurfaceProducer()
                if (p == null) {
                    result.error("NO_ENGINE", "FlutterEngine 未就绪", null)
                    return
                }
                producer = p
                result.success(mapOf("id" to p.id()))
            }
            "releaseTexture" -> {
                producer?.release()
                producer = null
                result.success(true)
            }
            "attachSurface" -> {
                bridge?.setSurface(producer?.surface)
                result.success(true)
            }
            "setDataSource" -> {
                bridge?.setDataSource(
                    call.argument<String>("url") ?: "",
                    call.argument<Map<String, String>>("headers") ?: emptyMap(),
                    call.argument<Map<String, Any?>>("options") ?: emptyMap(),
                )
                result.success(true)
            }
            "play" -> { bridge?.play(); result.success(true) }
            "pause" -> { bridge?.pause(); result.success(true) }
            "seekTo" -> {
                bridge?.seekTo((call.argument<Number>("ms") ?: 0).toLong())
                result.success(true)
            }
            "setSpeed" -> {
                bridge?.setSpeed((call.argument<Number>("speed") ?: 1.0).toFloat())
                result.success(true)
            }
            "release" -> {
                try {
                    bridge?.release()
                } catch (_: Throwable) {}
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }
}
