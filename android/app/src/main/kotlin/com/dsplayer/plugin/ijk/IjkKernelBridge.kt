package com.dsplayer.plugin.ijk

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.view.Surface
import com.dsplayer.ds_player.kernel_bridge.IKernelBridge
import com.dsplayer.ds_player.kernel_bridge.IKernelEventSink
import tv.danmaku.ijk.media.player.IMediaPlayer
import tv.danmaku.ijk.media.player.IjkLibLoader
import tv.danmaku.ijk.media.player.IjkMediaPlayer

/**
 * IJK 内核桥实现（docs/player/BRIDGE-KERNEL-DESIGN.md）。
 *
 * 一个桥实例 = 一个 IjkMediaPlayer（setDataSource 前 reset 复用；release
 * 后置 null，下次 setDataSource 懒重建）。native 三件套（libijkffmpeg/
 * libijksdl/libijkplayer）在主程序 nativeLibraryDir（Stage 5c 内置，
 * Maven 依赖 ex_so AAR 自带），System.loadLibrary 搜不到——
 * 经 IjkLibLoader 绝对路径 System.load（loadLibrariesOnce 全局幂等，
 * 带 loader 构造保证 initNative 同源）。
 *
 * 所有 listener 回调在 IJK 自有线程；KernelBridgeHost 的 sink 实现负责
 * post 主线程，桥内不切线程。options 约定（Dart 侧下发）：
 * {hwDecode: bool, isLive: bool}。
 */
class IjkKernelBridge : IKernelBridge {
    private var sink: IKernelEventSink? = null
    private var player: IjkMediaPlayer? = null
    private var surface: Surface? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var nativeLibDir = ""
    private var speed = 1.0f

    // IJK 状态机守卫（ijkmp_start_l/pause_l 对非 prepared 态的 start/pause
    // 直接忽略并打 W 日志——Dart 侧 play() 在 prepareAsync 返回后立即调，
    // 彼时仍在 PREPARING，start 必被吞 → prepared 后无人补放，无声无画
    // 实锤。三标志跟踪真实状态：preparing 期间的 play 记 pendingStart，
    // onPrepared 补 start；COMPLETED 态的 start 须先 seekTo(0)（重播语义）
    private var prepared = false
    private var pendingStart = false
    private var completed = false

    /** 500ms 位置上报（prepared 起跑、release/completed 停止） */
    private val positionTick = object : Runnable {
        override fun run() {
            val p = player ?: return
            try {
                sink?.onEvent(
                    mapOf(
                        "type" to "position",
                        "ms" to p.currentPosition,
                        "duration" to p.duration,
                    ),
                )
            } catch (_: Throwable) {}
            mainHandler.postDelayed(this, 500)
        }
    }

    private val libLoader = IjkLibLoader { moduleName ->
        // 模块名 → 主程序 nativeLibraryDir 绝对路径（nativeLibDir 由 init 注入，
        // init 必须先于任何加载触发——本体 load 流程已保证）
        System.load("$nativeLibDir/lib$moduleName.so")
    }

    override fun init(context: Context, nativeLibDir: String) {
        this.nativeLibDir = nativeLibDir
        IjkMediaPlayer.loadLibrariesOnce(libLoader)
    }

    override fun setEventSink(sink: IKernelEventSink?) {
        this.sink = sink
    }

    private fun ensurePlayer(): IjkMediaPlayer {
        player?.let { return it }
        val p = IjkMediaPlayer(libLoader)
        p.setOnPreparedListener { mp ->
            prepared = true
            try {
                (mp as? IjkMediaPlayer)?.setSpeed(speed)
            } catch (_: Throwable) {}
            sink?.onEvent(
                mapOf(
                    "type" to "prepared",
                    "duration" to (try {
                        mp.duration
                    } catch (_: Throwable) {
                        0L
                    }),
                ),
            )
            // preparing 期间收到的 play：此处补 start（ijkmp_start_l 在
            // PREPARING 态会忽略调用）
            if (pendingStart) {
                pendingStart = false
                try {
                    mp.start()
                    sink?.onEvent(mapOf("type" to "state", "value" to "started"))
                } catch (e: Throwable) {
                    sink?.onEvent(mapOf("type" to "error", "msg" to "start: $e"))
                }
            }
            mainHandler.post(positionTick)
        }
        p.setOnCompletionListener {
            completed = true
            mainHandler.removeCallbacks(positionTick)
            sink?.onEvent(mapOf("type" to "completed"))
        }
        p.setOnErrorListener { _, what, extra ->
            mainHandler.removeCallbacks(positionTick)
            sink?.onEvent(
                mapOf("type" to "error", "msg" to "what=$what extra=$extra"),
            )
            true
        }
        p.setOnInfoListener { _, what, _ ->
            when (what) {
                IMediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START ->
                    sink?.onEvent(mapOf("type" to "firstFrame"))
                IMediaPlayer.MEDIA_INFO_BUFFERING_START ->
                    sink?.onEvent(mapOf("type" to "state", "value" to "bufferingStart"))
                IMediaPlayer.MEDIA_INFO_BUFFERING_END ->
                    sink?.onEvent(mapOf("type" to "state", "value" to "bufferingEnd"))
            }
            false
        }
        p.setOnVideoSizeChangedListener { _, w, h, _, _ ->
            sink?.onEvent(mapOf("type" to "videoSize", "w" to w, "h" to h))
        }
        p.setOnBufferingUpdateListener { _, percent ->
            sink?.onEvent(mapOf("type" to "buffering", "percent" to percent))
        }
        p.setOnSeekCompleteListener {
            sink?.onEvent(mapOf("type" to "seekComplete"))
        }
        player = p
        return p
    }

    override fun setSurface(surface: Surface?) {
        this.surface = surface
        player?.setSurface(surface)
    }

    override fun setDataSource(
        url: String,
        headers: Map<String, String>,
        options: Map<String, Any?>,
    ) {
        val p = ensurePlayer()
        // reset 是 shutdown+重建级别且清 surface——三标志与 pendingStart
        // 一并归零，surface 在下方重绑
        prepared = false
        pendingStart = false
        completed = false
        p.reset()
        applyOptions(p, options)
        // headers 里的 UA 走 ffmpeg http 协议的独立 AVOption "user_agent"：
        // IJK n4.3 实测 headers 字典项未生效到 http 请求头（format-opts 里
        // 可见 headers=User-Agent:xxx 但服务器仍收默认 UA——mgtv CDN 400
        // 复现实锤），user_agent 作为 URLContext 级 option 直达协议层
        headers.entries.firstOrNull {
            it.key.equals("User-Agent", ignoreCase = true)
        }?.let {
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, "user_agent", it.value)
        }
        // headers 原生支持（IjkMediaPlayer.setDataSource(String, Map)）
        p.setDataSource(url, headers)
        // ijkplayer Java 层 setDataSource 对 rtmp URL 内部强写默认
        // protocol_whitelist（不含 rtmp 系——真机 format-opts 字典顺序实锤：
        // 它恒为最后写入项）——本项必须在它之后覆盖注入
        (options["protocol_whitelist"] as? String)?.let {
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, "protocol_whitelist", it)
        }
        surface?.let { p.setSurface(it) }
        p.prepareAsync()
    }

    private fun applyOptions(p: IjkMediaPlayer, options: Map<String, Any?>) {
        val hwDecode = options["hwDecode"] as? Boolean ?: true
        val isLive = options["isLive"] as? Boolean ?: false
        // 播控时序手动管理：prepared 后由宿主决定起播
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "start-on-prepared", 0)
        // 丢帧保时钟（弱机防累积延迟）
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "framedrop", 1)
        if (hwDecode) {
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_CODEC, "mediacodec", 1)
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_CODEC, "mediacodec-hevc", 1)
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_CODEC, "mediacodec-auto-rotate", 1)
            p.setOption(
                IjkMediaPlayer.OPT_CATEGORY_CODEC,
                "mediacodec-handle-resolution-change",
                1,
            )
        } else {
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_CODEC, "mediacodec", 0)
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_CODEC, "mediacodec-hevc", 0)
        }
        // 断流重连（点播/直播通用）
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, "reconnect", 1)
        if (isLive) {
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, "rtsp_transport", "tcp")
            p.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, "fast", 1)
        }
        // 其余 option 透传 FORMAT 类（Dart 层等直达 ffmpeg；未知 key ffmpeg
        // 忽略无副作用）。protocol_whitelist 例外：Java setDataSource 会强写
        // 默认值，必须在其后覆盖注入（见 setDataSource 内注释）
        android.util.Log.i("IJKBRIDGE", "applyOptions extra=${options.keys - setOf("hwDecode", "isLive")}")
        for ((k, v) in options) {
            if (k == "hwDecode" || k == "isLive" || k == "protocol_whitelist") continue
            if (k == "hwDecode" || k == "isLive") continue
            when (v) {
                is String -> p.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, k, v)
                is Boolean -> p.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, k, if (v) 1L else 0L)
                is Number -> p.setOption(IjkMediaPlayer.OPT_CATEGORY_FORMAT, k, v.toLong())
            }
        }
    }

    override fun play() {
        val p = player ?: return
        // COMPLETED 态的 start 同样被 ijkmp_start_l 守卫忽略——重播先回零
        if (completed) {
            completed = false
            try {
                p.seekTo(0)
            } catch (_: Throwable) {}
        }
        if (prepared) {
            try {
                p.start()
                sink?.onEvent(mapOf("type" to "state", "value" to "started"))
            } catch (e: Throwable) {
                sink?.onEvent(mapOf("type" to "error", "msg" to "start: $e"))
            }
        } else {
            // PREPARING 中：onPrepared 补 start（根修「prepared 后停住」）
            pendingStart = true
        }
        mainHandler.removeCallbacks(positionTick)
        mainHandler.post(positionTick)
    }

    override fun pause() {
        pendingStart = false
        val p = player ?: return
        if (!prepared) return
        p.pause()
        sink?.onEvent(mapOf("type" to "state", "value" to "paused"))
    }

    override fun seekTo(positionMs: Long) {
        val p = player ?: return
        if (completed) completed = false // seek 离开 EOF 态
        p.seekTo(positionMs)
    }

    override fun setSpeed(speed: Float) {
        this.speed = speed
        try {
            player?.setSpeed(speed)
        } catch (_: Throwable) {}
    }

    override fun release() {
        mainHandler.removeCallbacks(positionTick)
        prepared = false
        pendingStart = false
        completed = false
        player?.let { p ->
            try {
                p.setSurface(null)
                p.release()
            } catch (_: Throwable) {}
        }
        player = null
    }
}
