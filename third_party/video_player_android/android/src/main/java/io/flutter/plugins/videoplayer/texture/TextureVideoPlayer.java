// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package io.flutter.plugins.videoplayer.texture;

import android.content.Context;
import android.util.Log;
import android.view.Surface;
import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.OptIn;
import androidx.annotation.RestrictTo;
import androidx.annotation.VisibleForTesting;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MediaItem;
import androidx.media3.common.Player;
import androidx.media3.common.TrackSelectionOverride;
import androidx.media3.common.Tracks;
import androidx.media3.common.text.Cue;
import androidx.media3.common.text.CueGroup;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.exoplayer.DefaultLoadControl;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector;
import io.flutter.plugins.videoplayer.ExoPlayerEventListener;
import io.flutter.plugins.videoplayer.VideoAsset;
import io.flutter.plugins.videoplayer.VideoPlayer;
import io.flutter.plugins.videoplayer.VideoPlayerCallbacks;
import io.flutter.plugins.videoplayer.VideoPlayerOptions;
import io.flutter.plugins.videoplayer.VideoPlayerPlugin;
import io.flutter.view.TextureRegistry.SurfaceProducer;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * A subclass of {@link VideoPlayer} that adds functionality related to texture view as a way of
 * displaying the video in the app.
 *
 * <p>It manages the lifecycle of the texture and ensures that the video is properly displayed on
 * the texture.
 */
public final class TextureVideoPlayer extends VideoPlayer implements SurfaceProducer.Callback {
  // True when the ExoPlayer instance has a null surface.
  private boolean needsSurface = true;

  // ---- D5 内嵌字幕轨透出（docs/player/EXO-EMBEDDED-SUBTITLE-DESIGN.md §三）----

  private static final String SUBS_LOG_TAG = "ExoSubs";

  /** D5 单槽字幕源（§二 决策 2）：Exo 单活跃实例（切集先销毁旧、新建覆写），
   * TextureVideoPlayer 是 texture 模式唯一实现，构造置位 / dispose 清位；
   * VideoPlayerPlugin.selectTextTrack 据此转发选轨指令。 */
  @VisibleForTesting static TextureVideoPlayer currentSubsSource;

  /** cue 文本节流锚点：与上次相同不上抛（CueGroup 随帧重发是常态）；
   * 轨道变化时清空，强制换轨后第一组 cue 必达（清屏语义）。 */
  private String lastCueText = "";

  /** D5：Dart→native 选轨转发入口（id 为 onTextTracks 上报的扁平序号；
   * -1 = 关闭并禁选文本轨；单槽实例不存在时静默）。 */
  @OptIn(markerClass = UnstableApi.class)
  public static void selectTextTrack(int id) {
    TextureVideoPlayer src = currentSubsSource;
    if (src == null) {
      return;
    }
    src.selectTextTrackInternal(id);
  }

  @OptIn(markerClass = UnstableApi.class)
  private void selectTextTrackInternal(int id) {
    if (trackSelector == null) {
      return;
    }
    DefaultTrackSelector.Parameters.Builder builder = trackSelector.buildUponParameters();
    if (id < 0) {
      // 关闭：清 override + 禁选文本轨（防自动选轨出双字幕，与外挂互斥同语义）
      trackSelector.setParameters(
          builder
              .clearOverridesOfType(C.TRACK_TYPE_TEXT)
              .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
              .build());
      Log.i(SUBS_LOG_TAG, "selectTextTrack: off");
      return;
    }
    Tracks tracks = exoPlayer.getCurrentTracks();
    int flat = 0;
    for (Tracks.Group group : tracks.getGroups()) {
      if (group.getType() != C.TRACK_TYPE_TEXT) {
        continue;
      }
      for (int i = 0; i < group.length; i++) {
        if (flat == id) {
          TrackSelectionOverride override =
              new TrackSelectionOverride(group.getMediaTrackGroup(), i);
          trackSelector.setParameters(
              builder
                  .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false)
                  .setOverrideForType(override)
                  .build());
          Log.i(SUBS_LOG_TAG, "selectTextTrack: id=" + id);
          return;
        }
        flat++;
      }
    }
    // id 过期（换流后轨道表已变）：回禁选态而非放任自动选轨
    trackSelector.setParameters(
        builder
            .clearOverridesOfType(C.TRACK_TYPE_TEXT)
            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
            .build());
    Log.i(SUBS_LOG_TAG, "selectTextTrack: id=" + id + " expired, disabled");
  }

  /** 文本轨枚举（与 selectTextTrackInternal 同序扁平编号）：HLS rendition 与
   * 容器内封轨统一形态；group.isTrackSelected 反映当前选择态。 */
  @OptIn(markerClass = UnstableApi.class)
  private static List<Map<String, Object>> enumerateTextTracks(@NonNull Tracks tracks) {
    List<Map<String, Object>> out = new ArrayList<>();
    int flat = 0;
    for (Tracks.Group group : tracks.getGroups()) {
      if (group.getType() != C.TRACK_TYPE_TEXT) {
        continue;
      }
      for (int i = 0; i < group.length; i++) {
        Format format = group.getTrackFormat(i);
        Map<String, Object> track = new HashMap<>();
        track.put("id", flat);
        track.put("language", format.language);
        track.put("label", format.label);
        track.put("selected", group.isTrackSelected(i));
        out.add(track);
        flat++;
      }
    }
    return out;
  }

  /**
   * Creates a texture video player.
   *
   * @param context application context.
   * @param events event callbacks.
   * @param surfaceProducer produces a texture to render to.
   * @param asset asset to play.
   * @param options options for playback.
   * @return a video player instance.
   */
  // TODO: Migrate to stable API, see https://github.com/flutter/flutter/issues/147039.
  @UnstableApi
  @NonNull
  public static TextureVideoPlayer create(
      @NonNull Context context,
      @NonNull VideoPlayerCallbacks events,
      @NonNull SurfaceProducer surfaceProducer,
      @NonNull VideoAsset asset,
      @NonNull VideoPlayerOptions options) {
    return new TextureVideoPlayer(
        events,
        surfaceProducer,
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

  // TODO: Migrate to stable API, see https://github.com/flutter/flutter/issues/147039.
  @UnstableApi
  @VisibleForTesting
  public TextureVideoPlayer(
      @NonNull VideoPlayerCallbacks events,
      @NonNull SurfaceProducer surfaceProducer,
      @NonNull MediaItem mediaItem,
      @NonNull VideoPlayerOptions options,
      @NonNull ExoPlayerProvider exoPlayerProvider) {
    super(events, mediaItem, options, surfaceProducer, exoPlayerProvider);

    surfaceProducer.setCallback(this);

    Surface surface = surfaceProducer.getSurface();
    this.exoPlayer.setVideoSurface(surface);
    needsSurface = surface == null;

    // D5（§三）：单槽置位 + 起播禁选文本轨（红线 5：防自动选轨双字幕，
    // 用户经面板选择才启用）+ cue/轨道监听
    currentSubsSource = this;
    if (trackSelector != null) {
      trackSelector.setParameters(
          trackSelector
              .buildUponParameters()
              .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
              .build());
    }
    exoPlayer.addListener(
        new Player.Listener() {
          @Override
          public void onCues(@NonNull CueGroup cueGroup) {
            // cue 只取文本（红线 4）：样式/位移动作丢弃，join 成行列表上抛；
            // 空列表 = 清屏信号。文本比对节流（同文本随帧重发是常态）
            List<String> lines = new ArrayList<>();
            for (Cue cue : cueGroup.cues) {
              if (cue.text != null && cue.text.length() > 0) {
                lines.add(cue.text.toString());
              }
            }
            String joined = String.join("\n", lines);
            if (joined.equals(lastCueText)) {
              return;
            }
            lastCueText = joined;
            Log.d(SUBS_LOG_TAG, "onCues: " + joined);
            VideoPlayerPlugin.onExoCues(lines);
          }

          @Override
          public void onTracksChanged(@NonNull Tracks tracks) {
            List<Map<String, Object>> textTracks = enumerateTextTracks(tracks);
            // 轨道变化（含选轨生效）即重置节流锚点：换轨后清屏 cue 必达
            lastCueText = "";
            Log.d(SUBS_LOG_TAG, "onTextTracks: " + textTracks.size());
            VideoPlayerPlugin.onExoTextTracks(textTracks);
          }
        });
  }

  @NonNull
  @Override
  protected ExoPlayerEventListener createExoPlayerEventListener(
      @NonNull ExoPlayer exoPlayer, @Nullable SurfaceProducer surfaceProducer) {
    if (surfaceProducer == null) {
      throw new IllegalArgumentException(
          "surfaceProducer cannot be null to create an ExoPlayerEventListener for"
              + " TextureVideoPlayer.");
    }
    boolean surfaceProducerHandlesCropAndRotation = surfaceProducer.handlesCropAndRotation();
    return new TextureExoPlayerEventListener(
        exoPlayer, videoPlayerEvents, surfaceProducerHandlesCropAndRotation);
  }

  @RestrictTo(RestrictTo.Scope.LIBRARY)
  public void onSurfaceAvailable() {
    if (needsSurface) {
      // TextureVideoPlayer must always set a surfaceProducer.
      assert surfaceProducer != null;
      exoPlayer.setVideoSurface(surfaceProducer.getSurface());
      needsSurface = false;
    }
  }

  @RestrictTo(RestrictTo.Scope.LIBRARY)
  public void onSurfaceCleanup() {
    exoPlayer.setVideoSurface(null);
    needsSurface = true;
  }

  public void dispose() {
    // D5：单槽清位先行——release 过程的残余 cue 不再外抛
    if (currentSubsSource == this) {
      currentSubsSource = null;
    }
    // Super must be called first to ensure the player is released before the surface.
    super.dispose();

    // TextureVideoPlayer must always set a surfaceProducer.
    assert surfaceProducer != null;
    surfaceProducer.release();
  }
}
