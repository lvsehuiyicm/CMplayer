// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package io.flutter.plugins.videoplayer.platformview;

import android.content.Context;
import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.VisibleForTesting;
import androidx.media3.common.MediaItem;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.exoplayer.DefaultLoadControl;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.ExoPlayer;
import io.flutter.plugins.videoplayer.ExoPlayerEventListener;
import io.flutter.plugins.videoplayer.VideoAsset;
import io.flutter.plugins.videoplayer.VideoPlayer;
import io.flutter.plugins.videoplayer.VideoPlayerCallbacks;
import io.flutter.plugins.videoplayer.VideoPlayerOptions;
import io.flutter.plugins.videoplayer.VideoPlayerPlugin;
import io.flutter.view.TextureRegistry.SurfaceProducer;

/**
 * A subclass of {@link VideoPlayer} that adds functionality related to platform view as a way of
 * displaying the video in the app.
 */
public class PlatformViewVideoPlayer extends VideoPlayer {
  // TODO: Migrate to stable API, see https://github.com/flutter/flutter/issues/147039.
  @UnstableApi
  @VisibleForTesting
  public PlatformViewVideoPlayer(
      @NonNull VideoPlayerCallbacks events,
      @NonNull MediaItem mediaItem,
      @NonNull VideoPlayerOptions options,
      @NonNull ExoPlayerProvider exoPlayerProvider) {
    super(events, mediaItem, options, /* surfaceProducer */ null, exoPlayerProvider);
  }

  /**
   * Creates a platform view video player.
   *
   * @param context application context.
   * @param events event callbacks.
   * @param asset asset to play.
   * @param options options for playback.
   * @return a video player instance.
   */
  // TODO: Migrate to stable API, see https://github.com/flutter/flutter/issues/147039.
  @UnstableApi
  @NonNull
  public static PlatformViewVideoPlayer create(
      @NonNull Context context,
      @NonNull VideoPlayerCallbacks events,
      @NonNull VideoAsset asset,
      @NonNull VideoPlayerOptions options) {
    return new PlatformViewVideoPlayer(
        events,
        asset.getMediaItem(),
        options,
        () -> {
          // D4 鸿蒙/华为系软解回退门控（docs/player/HARMONY-EXO-COMPAT-DESIGN.md §3.2/§3.3，
          // 本 fork 唯一行为补丁；enableDecoderFallback 仅在主解码器初始化失败时生效）
          DefaultRenderersFactory renderersFactory =
              new DefaultRenderersFactory(context)
                  .setEnableDecoderFallback(
                      VideoPlayerPlugin.shouldEnableDecoderFallback(context));
          // E1 解码方式切换（docs/player/EXO-DECODER-MODE-DESIGN.md §3.1）：软解置前
          if (VideoPlayerPlugin.isSoftwareFirst()) {
            renderersFactory.setMediaCodecSelector(
                VideoPlayerPlugin.SOFTWARE_FIRST_SELECTOR);
          }
          // E2 ffmpeg 软解插件挂载：fork 工厂默认 EXTENSION_RENDERER_MODE_OFF，不设则
          // FfmpegVideo/AudioRenderer 永不反射挂载（插件零生效路径）。库就绪才开——
          // 未装插件 FfmpegLibrary.isAvailable()=false 恒 OFF 零开销；sw_first=PREFER
          // （ffmpeg 渲染器排 MediaCodec 前），auto/hw=ON（硬解不支持的格式才兜底）
          if (androidx.media3.decoder.ffmpeg.FfmpegLibrary.isAvailable()) {
            renderersFactory.setExtensionRendererMode(
                VideoPlayerPlugin.isSoftwareFirst()
                    ? DefaultRenderersFactory.EXTENSION_RENDERER_MODE_PREFER
                    : DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON);
          }
          ExoPlayer.Builder builder = new ExoPlayer.Builder(context, renderersFactory);
          // 缓冲档位（2.1.4，MarcoMovie 播放缓冲调优）：起播/重缓冲时长按网络
          // 分档（Dart 侧 setDataSource 前按联网类型下发，未下发默认 fast）；
          // fast = 500/1400ms（WiFi/有线），standard = Media3 默认 2500/5000ms
          // （蜂窝/未知）；min/max 缓冲目标维持 Media3 默认 50s 不动。
          DefaultLoadControl.Builder loadControlBuilder =
              new DefaultLoadControl.Builder();
          if (VideoPlayerPlugin.loadControlProfile == 0) {
            loadControlBuilder.setBufferDurationsMs(50000, 50000, 2500, 5000);
          } else {
            loadControlBuilder.setBufferDurationsMs(50000, 50000, 500, 1400);
          }
          if (options.backBufferDurationMs != null) {
            if (options.backBufferDurationMs < 0) {
              throw new IllegalArgumentException("backBufferDurationMs must be at least 0");
            }
            if (options.backBufferDurationMs > 0) {
              // Clamp the value to ensure it fits within the int range expected by
              // DefaultLoadControl.
              int backBufferInt =
                  (int) Math.min(options.backBufferDurationMs.longValue(), Integer.MAX_VALUE);
              loadControlBuilder.setBackBuffer(
                  backBufferInt, /* retainBackBufferFromKeyframe= */ true);
            }
          }
          builder.setLoadControl(loadControlBuilder.build());
          androidx.media3.exoplayer.trackselection.DefaultTrackSelector trackSelector =
              new androidx.media3.exoplayer.trackselection.DefaultTrackSelector(context);
          builder
              .setTrackSelector(trackSelector)
              .setMediaSourceFactory(asset.getMediaSourceFactory(context));
          return builder.build();
        });
  }

  @NonNull
  @Override
  protected ExoPlayerEventListener createExoPlayerEventListener(
      @NonNull ExoPlayer exoPlayer, @Nullable SurfaceProducer surfaceProducer) {
    return new PlatformViewExoPlayerEventListener(exoPlayer, videoPlayerEvents);
  }
}
