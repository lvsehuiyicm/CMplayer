// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package io.flutter.plugins.videoplayer;

import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.os.Build;
import android.util.LongSparseArray;
import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.OptIn;
import androidx.annotation.VisibleForTesting;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo;
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector;
import io.flutter.FlutterInjector;
import io.flutter.Log;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugins.videoplayer.platformview.PlatformVideoViewFactory;
import io.flutter.plugins.videoplayer.platformview.PlatformViewVideoPlayer;
import io.flutter.plugins.videoplayer.texture.TextureVideoPlayer;
import io.flutter.view.TextureRegistry;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/** Android platform implementation of the VideoPlayerPlugin. */
public class VideoPlayerPlugin implements FlutterPlugin, AndroidVideoPlayerApi {
  private static final String TAG = "VideoPlayerPlugin";
  private final LongSparseArray<VideoPlayer> videoPlayers = new LongSparseArray<>();
  private FlutterState flutterState;
  private final VideoPlayerOptions sharedOptions = new VideoPlayerOptions();
  private long nextPlayerIdentifier = 1;

  /** Register this with the v2 embedding for the plugin to respond to lifecycle callbacks. */
  public VideoPlayerPlugin() {}

  // ---- E1 解码方式切换（docs/player/EXO-DECODER-MODE-DESIGN.md §3，fork 专属）----

  private static final String DECODER_CHANNEL_NAME =
      "io.flutter.plugins.videoplayer/exo_decoder";

  /** 解码顺序偏好：auto（硬解优先，上游默认）| sw_first（软解置前）。进程级，
   * Dart 侧首播前下发（幂等）；hw 偏好与 auto 同行为，Dart 侧不发包。 */
  @VisibleForTesting static volatile String decoderOrderPreference = "auto";

  @Nullable private static volatile BinaryMessenger decoderEventMessenger;

  /** 软解置前 selector：委托默认实现取全量候选，再按 softwareOnly 稳定排序
   * （硬解仍留在列表尾部作回退候选，「尽力并回退」语义，不剔除）。 */
  @VisibleForTesting
  @OptIn(markerClass = UnstableApi.class)
  public static final MediaCodecSelector SOFTWARE_FIRST_SELECTOR =
      (mimeType, requiresSecureDecoder, requiresTunnelingDecoder) ->
          sortSoftwareFirst(
              MediaCodecSelector.DEFAULT.getDecoderInfos(
                  mimeType, requiresSecureDecoder, requiresTunnelingDecoder));

  /** 软解置前稳定排序（单测锚点）：softwareOnly 在前，相对顺序不变。 */
  @VisibleForTesting
  public static List<MediaCodecInfo> sortSoftwareFirst(List<MediaCodecInfo> infos) {
    List<MediaCodecInfo> sorted = new ArrayList<>(infos);
    Collections.sort(
        sorted, Comparator.comparingInt(info -> info.softwareOnly ? 0 : 1));
    return sorted;
  }

  public static boolean isSoftwareFirst() {
    return "sw_first".equals(decoderOrderPreference);
  }

  /** Dart→native：下发解码顺序偏好（auto/sw_first；hw 与 auto 同行为不发包）。 */
  static void setDecoderOrderPreference(@Nullable String mode) {
    decoderOrderPreference = "sw_first".equals(mode) ? "sw_first" : "auto";
  }

  /** native→Dart：实际视频 decoder 名上报（onVideoDecoderInitialized 转发；
   * 单活跃播放器简化，不带 playerId，Dart 按当前会话归属）。 */
  static void onVideoDecoderInitialized(@Nullable String decoderName) {
    BinaryMessenger messenger = decoderEventMessenger;
    if (messenger == null || decoderName == null) {
      return;
    }
    new MethodChannel(messenger, DECODER_CHANNEL_NAME)
        .invokeMethod("onVideoDecoder", decoderName);
  }

  private static void setupDecoderChannel(BinaryMessenger messenger) {
    decoderEventMessenger = messenger;
    new MethodChannel(messenger, DECODER_CHANNEL_NAME)
        .setMethodCallHandler(
            (call, result) -> {
              if (call.method.equals("setMode")) {
                setDecoderOrderPreference(
                    call.arguments instanceof String ? (String) call.arguments : null);
                result.success(null);
              } else {
                result.notImplemented();
              }
            });
  }

  // ---- 缓冲档位（2.1.4，MarcoMovie 播放缓冲调优；fork 专属）----

  private static final String LOAD_CONTROL_CHANNEL_NAME =
      "io.flutter.plugins.videoplayer/load_control";

  /**
   * 起播/重缓冲档位：1=fast（WiFi/有线：起播 500ms、重缓冲 1400ms），
   * 0=standard（蜂窝/未知：Media3 默认 2500/5000ms）。进程级，Dart 侧每次
   * setDataSource 前按当前联网类型下发；未下发时默认 fast（新默认）。
   * Texture/PlatformView 两路工厂建 player 时读取。
   */
  public static volatile int loadControlProfile = 1;

  /** Dart→native：下发缓冲档位（0=standard，1=fast；其它值按 fast 计）。 */
  static void setLoadControlProfile(int profile) {
    loadControlProfile = profile == 0 ? 0 : 1;
  }

  private static void setupLoadControlChannel(BinaryMessenger messenger) {
    new MethodChannel(messenger, LOAD_CONTROL_CHANNEL_NAME)
        .setMethodCallHandler(
            (call, result) -> {
              if (call.method.equals("setLoadControlProfile")) {
                setLoadControlProfile(
                    call.arguments instanceof Integer
                        ? (Integer) call.arguments
                        : 1);
                result.success(null);
              } else {
                result.notImplemented();
              }
            });
  }

  // ---- D5 内嵌字幕轨通道（docs/player/EXO-EMBEDDED-SUBTITLE-DESIGN.md §三，
  // fork 专属；旁路官方 video_player Dart 层，壳内 Dart 直连 setMethodCallHandler）----

  public static final String SUBS_CHANNEL_NAME = "ds_player/exoSubs";

  @Nullable private static volatile BinaryMessenger subsEventMessenger;

  /** native→Dart：cue 文本行上抛（TextureVideoPlayer.onCues 转发；文本节流后
   * 调用量与弹幕事件流同量级；空列表 = 清屏信号）。public——texture 子包跨包调用。 */
  public static void onExoCues(@Nullable List<String> texts) {
    BinaryMessenger messenger = subsEventMessenger;
    if (messenger == null || texts == null) {
      return;
    }
    Map<String, Object> args = new HashMap<>();
    args.put("texts", texts);
    new MethodChannel(messenger, SUBS_CHANNEL_NAME).invokeMethod("onCues", args);
  }

  /** native→Dart：文本轨枚举上抛（onTracksChanged 转发；仅变化时发）。
   * public——texture 子包跨包调用。 */
  public static void onExoTextTracks(@Nullable List<Map<String, Object>> tracks) {
    BinaryMessenger messenger = subsEventMessenger;
    if (messenger == null || tracks == null) {
      return;
    }
    new MethodChannel(messenger, SUBS_CHANNEL_NAME).invokeMethod("onTextTracks", tracks);
  }

  private static void setupSubsChannel(BinaryMessenger messenger) {
    subsEventMessenger = messenger;
    new MethodChannel(messenger, SUBS_CHANNEL_NAME)
        .setMethodCallHandler(
            (call, result) -> {
              if (call.method.equals("selectTextTrack")) {
                // 转发单槽实例（TextureVideoPlayer 构造置位/dispose 清位）；
                // -1 = 关闭并禁选文本轨
                TextureVideoPlayer.selectTextTrack(
                    call.arguments instanceof Number ? ((Number) call.arguments).intValue() : -1);
                result.success(null);
              } else {
                result.notImplemented();
              }
            });
  }

  /**
   * D4 鸿蒙/华为系 Exo 软解回退门控（docs/player/HARMONY-EXO-COMPAT-DESIGN.md §3.3，本 fork
   * 唯一行为补丁）：入选设备创建 ExoPlayer 时启用 {@code setEnableDecoderFallback(true)}——
   * 官方语义为「主解码器初始化失败时允许回退到更低优先级解码器（含软解
   * c2.android.* / OMX.google.*）」，健康播放路径零成本，入选即恒开。
   *
   * <p>debug 判定用 {@link ApplicationInfo#FLAG_DEBUGGABLE}（按 app 实际可调试性，
   * debug 包全开供任意设备/模拟器验证回退链无回归）。设备识别按 MANUFACTURER 与
   * DISPLAY（华为/荣耀/鸿蒙/MagicOS 字样）。
   */
  public static boolean shouldEnableDecoderFallback(@Nullable Context context) {
    boolean debuggable =
        context != null
            && (context.getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0;
    boolean enabled =
        shouldEnableDecoderFallback(debuggable, Build.MANUFACTURER, Build.DISPLAY);
    // 注意用 android.util.Log 而非 io.flutter.Log：后者在 release embedding 是
    // 空方法体（全 stub），鸿蒙验收要靠这行在 release 包确认门控状态
    android.util.Log.i(TAG, "ExoCompat decoderFallback=" + enabled);
    return enabled;
  }

  /** 真值表纯函数（单测锚点，android/src/test ExoCompatTest）。 */
  @VisibleForTesting
  public static boolean shouldEnableDecoderFallback(
      boolean debuggable, @Nullable String manufacturer, @Nullable String display) {
    if (debuggable) {
      return true;
    }
    String maker = manufacturer == null ? "" : manufacturer.toLowerCase(Locale.ROOT);
    String displayId = display == null ? "" : display.toLowerCase(Locale.ROOT);
    return maker.contains("huawei")
        || maker.contains("honor")
        || displayId.contains("harmonyos")
        || displayId.contains("magic");
  }

  @Override
  public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
    final FlutterInjector injector = FlutterInjector.instance();
    this.flutterState =
        new FlutterState(
            binding.getApplicationContext(),
            binding.getBinaryMessenger(),
            injector.flutterLoader()::getLookupKeyForAsset,
            injector.flutterLoader()::getLookupKeyForAsset,
            binding.getTextureRegistry());
    flutterState.startListening(this, binding.getBinaryMessenger());
    setupDecoderChannel(binding.getBinaryMessenger());
    setupLoadControlChannel(binding.getBinaryMessenger());
    setupSubsChannel(binding.getBinaryMessenger());

    binding
        .getPlatformViewRegistry()
        .registerViewFactory(
            "plugins.flutter.dev/video_player_android",
            new PlatformVideoViewFactory(videoPlayers::get));
  }

  @Override
  public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
    if (flutterState == null) {
      Log.wtf(TAG, "Detached from the engine before registering to it.");
    }
    flutterState.stopListening(binding.getBinaryMessenger());
    decoderEventMessenger = null;
    subsEventMessenger = null;
    flutterState = null;
    onDestroy();
  }

  private void disposeAllPlayers() {
    for (int i = 0; i < videoPlayers.size(); i++) {
      videoPlayers.valueAt(i).dispose();
    }
    videoPlayers.clear();
  }

  public void onDestroy() {
    // The whole FlutterView is being destroyed. Here we release resources acquired for all
    // instances
    // of VideoPlayer. Once https://github.com/flutter/flutter/issues/19358 is resolved this may
    // be replaced with just asserting that videoPlayers.isEmpty().
    // https://github.com/flutter/flutter/issues/20989 tracks this.
    disposeAllPlayers();
  }

  @Override
  public void initialize() {
    disposeAllPlayers();
  }

  @OptIn(markerClass = UnstableApi.class)
  @Override
  public long createForPlatformView(@NonNull CreationOptions options) {
    final VideoAsset videoAsset = videoAssetWithOptions(options);

    long id = nextPlayerIdentifier++;
    final String streamInstance = Long.toString(id);
    VideoPlayerOptions playerOptions = new VideoPlayerOptions(sharedOptions);
    playerOptions.backBufferDurationMs = options.getBackBufferDurationMs();

    VideoPlayer videoPlayer =
        PlatformViewVideoPlayer.create(
            flutterState.applicationContext,
            VideoPlayerEventCallbacks.bindTo(flutterState.binaryMessenger, streamInstance),
            videoAsset,
            playerOptions);

    registerPlayerInstance(videoPlayer, id);
    return id;
  }

  @OptIn(markerClass = UnstableApi.class)
  @Override
  public @NonNull TexturePlayerIds createForTextureView(@NonNull CreationOptions options) {
    final VideoAsset videoAsset = videoAssetWithOptions(options);

    long id = nextPlayerIdentifier++;
    final String streamInstance = Long.toString(id);
    TextureRegistry.SurfaceProducer handle = flutterState.textureRegistry.createSurfaceProducer();
    VideoPlayerOptions playerOptions = new VideoPlayerOptions(sharedOptions);
    playerOptions.backBufferDurationMs = options.getBackBufferDurationMs();

    VideoPlayer videoPlayer =
        TextureVideoPlayer.create(
            flutterState.applicationContext,
            VideoPlayerEventCallbacks.bindTo(flutterState.binaryMessenger, streamInstance),
            handle,
            videoAsset,
            playerOptions);

    registerPlayerInstance(videoPlayer, id);
    return new TexturePlayerIds(id, handle.id());
  }

  private @NonNull VideoAsset videoAssetWithOptions(@NonNull CreationOptions options) {
    final @NonNull String uri = options.getUri();
    if (uri.startsWith("asset:")) {
      return VideoAsset.fromAssetUrl(uri);
    } else if (uri.startsWith("rtsp:")) {
      return VideoAsset.fromRtspUrl(uri);
    } else if (uri.startsWith("rtmp:") || uri.startsWith("rtmps:")) {
      // LibRtmp 拉流（老 ExoPlayer 官方 rtmp 扩展同源）——直播/点播 rtmp 直链
      // Exo 原生可播；FLV 嗅探走 ProgressiveMediaSource
      return new RtmpVideoAsset(uri);
    } else {
      VideoAsset.StreamingFormat streamingFormat = VideoAsset.StreamingFormat.UNKNOWN;
      PlatformVideoFormat formatHint = options.getFormatHint();
      if (formatHint != null) {
        switch (formatHint) {
          case SS:
            streamingFormat = VideoAsset.StreamingFormat.SMOOTH;
            break;
          case DASH:
            streamingFormat = VideoAsset.StreamingFormat.DYNAMIC_ADAPTIVE;
            break;
          case HLS:
            streamingFormat = VideoAsset.StreamingFormat.HTTP_LIVE;
            break;
        }
      }
      return VideoAsset.fromRemoteUrl(
          uri, streamingFormat, options.getHttpHeaders(), options.getUserAgent());
    }
  }

  private void registerPlayerInstance(VideoPlayer player, long id) {
    // Set up the instance-specific API handler, and make sure it is removed when the player is
    // disposed.
    BinaryMessenger messenger = flutterState.binaryMessenger;
    final String channelSuffix = Long.toString(id);
    VideoPlayerInstanceApi.Companion.setUp(messenger, player, channelSuffix);
    player.setDisposeHandler(
        () -> VideoPlayerInstanceApi.Companion.setUp(messenger, null, channelSuffix));

    videoPlayers.put(id, player);
  }

  @NonNull
  private VideoPlayer getPlayer(long playerId) {
    VideoPlayer player = videoPlayers.get(playerId);

    // Avoid a very ugly un-debuggable NPE that results in returning a null player.
    if (player == null) {
      String message = "No player found with playerId <" + playerId + ">";
      if (videoPlayers.size() == 0) {
        message += " and no active players created by the plugin.";
      }
      throw new IllegalStateException(message);
    }

    return player;
  }

  @Override
  public void dispose(long playerId) {
    VideoPlayer player = getPlayer(playerId);
    player.dispose();
    videoPlayers.remove(playerId);
  }

  @Override
  public void setMixWithOthers(boolean mixWithOthers) {
    sharedOptions.mixWithOthers = mixWithOthers;
  }

  @Override
  public @NonNull String getLookupKeyForAsset(@NonNull String asset, @Nullable String packageName) {
    return packageName == null
        ? flutterState.keyForAsset.get(asset)
        : flutterState.keyForAssetAndPackageName.get(asset, packageName);
  }

  private interface KeyForAssetFn {
    String get(String asset);
  }

  private interface KeyForAssetAndPackageName {
    String get(String asset, String packageName);
  }

  private static final class FlutterState {
    final Context applicationContext;
    final BinaryMessenger binaryMessenger;
    final KeyForAssetFn keyForAsset;
    final KeyForAssetAndPackageName keyForAssetAndPackageName;
    final TextureRegistry textureRegistry;

    FlutterState(
        Context applicationContext,
        BinaryMessenger messenger,
        KeyForAssetFn keyForAsset,
        KeyForAssetAndPackageName keyForAssetAndPackageName,
        TextureRegistry textureRegistry) {
      this.applicationContext = applicationContext;
      this.binaryMessenger = messenger;
      this.keyForAsset = keyForAsset;
      this.keyForAssetAndPackageName = keyForAssetAndPackageName;
      this.textureRegistry = textureRegistry;
    }

    void startListening(VideoPlayerPlugin methodCallHandler, BinaryMessenger messenger) {
      AndroidVideoPlayerApi.Companion.setUp(messenger, methodCallHandler);
    }

    void stopListening(BinaryMessenger messenger) {
      AndroidVideoPlayerApi.Companion.setUp(messenger, null);
    }
  }
}
