package com.dsplayer.ds_player.kernel_bridge

import android.content.Context

/**
 * FFmpeg 软解 so 内置加载器（Stage 5c 起内置进主程序）。
 *
 * FongMi fork 的 media3-decoder-ffmpeg 仅 classes 进本体 dex，8 个 so 由
 * AAR 自带、随主程序打包进自身 nativeLibraryDir；本加载器按依赖序
 * System.load 主程序 nativeLibraryDir 下的文件——先 ffmpeg 基础库再
 * libffmpegJNI（其 DT_NEEDED 依赖前序已加载的库）。成功后
 * androidx.media3.decoder.ffmpeg.FfmpegLibrary.isAvailable() 为 true，
 * DefaultRenderersFactory 反射挂载的 FfmpegAudio/VideoRenderer 自动生效；
 * 加载失败返回 false，Exo 回落官方 MediaCodec 解码路径。
 *
 * libc++_shared.so 不在 AAR 里，随主程序 jniLibs 拷入一份
 * （android/app/src/main/jniLibs/arm64-v8a/libc++_shared.so，原 FFmpeg
 * 插件 jniLibs 的副本）：libavcodec.so 动态依赖它（readelf
 * DT_NEEDED 实锤），缺它 UnsatisfiedLinkError；Flutter 引擎不自带该文件
 * （主 APK 里没有它，libflutter.so 静态链接 C++ 运行时）。
 */
object FfmpegDecoderLoader {
    /** 加载顺序：C++ 运行时最先（真机实锤：FongMi so 动态依赖 libc++_shared，
     * 漏它 dlopen 直接 UnsatisfiedLinkError），avutil 为依赖根，libffmpegJNI 最后。 */
    private val LIBS = listOf(
        "libc++_shared.so",
        "libavutil.so",
        "libswresample.so",
        "libswscale.so",
        "libavcodec.so",
        "libavformat.so",
        "libavfilter.so",
        "libavdevice.so",
        "libffmpegJNI.so",
    )

    @Volatile
    private var loaded = false

    /** 幂等；失败不缓存（下次调用可重试）。加载失败返回 false（等同「没装」，
     * Exo 回落 MediaCodec），不抛异常打断播放。 */
    @Synchronized
    fun ensureLoaded(context: Context): Boolean {
        if (loaded) return true
        val dir = context.applicationInfo.nativeLibraryDir
        return try {
            for (name in LIBS) System.load("$dir/$name")
            loaded = true
            android.util.Log.i("DSDEBUG-NATIVE", "ffmpeg decoder so loaded from $dir")
            true
        } catch (e: Throwable) {
            // UnsatisfiedLinkError 是 Error 不是 Exception，必须 Throwable 兜
            android.util.Log.w("DSDEBUG-NATIVE", "ffmpeg decoder load failed: $e")
            false
        }
    }
}
