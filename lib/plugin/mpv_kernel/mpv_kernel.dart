import 'dart:async' show StreamSubscription, Timer, unawaited;
import 'dart:convert' show utf8;
import 'package:path/path.dart' as path;
import 'dart:ui' show Image;

import 'package:ds_player/common/assets.dart' show Assets;
import 'package:ds_player/models/common/super_resolution_type.dart';
import 'package:ds_player/http/browser_ua.dart';
import 'package:ds_player/models/common/audio_normalization.dart'
    show AudioNormalizationMixin;
import 'package:ds_player/models/video/play/url.dart' show Volume;
import 'package:ds_player/plugin/mpv_kernel/mpv_url.dart'
    show appendPathSuffix, splitMediaHeaders;
import 'package:ds_player/plugin/mpv_kernel/utils/mpv_write_guard.dart';
import 'package:ds_player/plugin/player_kernel/media_container.dart'
    show containerExtOf, stripUrlFragment;
import 'package:ds_player/plugin/player_kernel/models/data_source.dart';
import 'package:ds_player/plugin/player_kernel/models/data_status.dart';
import 'package:ds_player/plugin/player_kernel/models/play_status.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/services/diag/play_diag.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:ds_player/services/subtitle/sub_entry.dart';
import 'package:ds_player/utils/asset_utils.dart' show AssetUtils;
import 'package:ds_player/utils/network_tier.dart';
import 'package:ds_player/utils/path_utils.dart'
    show PathUtils, appSupportDirPath;
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode, VoidCallback;
import 'package:flutter/painting.dart'
    show Color, EdgeInsets, Paint, PaintingStyle, TextStyle, FontWeight;
import 'package:ds_player/utils/extension/box_ext.dart';
import 'package:material_ui/material_ui.dart' show Colors;
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// 播放器软音量上限（mpv volume-max；放大增益场景）
const double kMpvMaxVolume = 300.0;

/// MPV 内核（De-GPL B3，2026-10-19）：基于 media_kit（MIT）直接实现的
/// 自研控制器（替代早期移植版控制器）——平台层（全屏/手势/
/// 音量亮度/长按加压/双击）全部继承 [PlayerKernel] 基类，本类只承担
/// 播放原语与 media_kit 流→内核状态的映射。
///
/// mpv 兼容性知识（配置/属性集，均来自本仓既有真机实锤，属事实参数）：
/// - fork 的 `Media` 无 httpHeaders——UA/Referer 走 `setMediaHeader` 独立
///   通道，且 open 前用 `setProperty` 复设一次（open 会重建 playlist 存在
///   property 重置窗口；Referer 是全局属性对 DASH/HLS 分片请求生效）；
/// - mpv/ffmpeg 不按 RFC 剥离 URL fragment——`#` 后整串会被发给服务器，
///   容器提示（`#.mpd`）须转成路径后缀（[appendPathSuffix]）；
/// - Android 真机不设 vo（media_kit render 上下文 + gpu-context=android），
///   模拟器例外走 mediacodec_embed 直渲（GL 桥 SIGTRAP 绕行）。
///
/// 引用计数语义（与 KernelFactory/KernelSwitcher 对齐）：getInstance 每次成功
/// 起播 +1，宿主 releasePlayCount 归零即整体销毁；disposeIfAlive 供降级链
/// （rebuildSoftDecode）完整重建。
class MpvKernel extends PlayerKernel with AudioNormalizationMixin {
  MpvKernel._();

  static MpvKernel? _instance;

  /// 活实例（net_speed 网速读数等外部消费；与 Exo/IJK 的 instance 访问面对齐）
  static MpvKernel? get instance => _instance;

  /// 活引用检查（KernelSwitcher 回滚链用）
  static bool get hasInstance => _instance != null;

  /// 完整销毁活实例（D1 软解降级重建等场景：计数直接置 1 走完整销毁分支）
  static void disposeIfAlive() {
    final inst = _instance;
    if (inst == null) return;
    inst
      .._refCount = 1
      ..releasePlayCount();
  }

  /// 取内核单例（计数 +1；isLive 影响缓冲参数集）
  static MpvKernel getInstance({bool isLive = false}) {
    final inst = _instance ??= MpvKernel._();
    PlayerKernel.currentKernel = inst;
    // **不调 kernelCommonInit()**（2026-10-19 真机实锤「全屏切内核先横后竖」）：
    // 它唯一内容是 initOrientationListener（重力姿态监听）。早期移植版显式
    // 注明不注册（见其私有构造注释），Exo/IJK 也从未调用——全屏方向统一由
    // changeOrientation 按视频竖横决定。注册后切内核瞬间监听按设备物理姿态
    // 抢先 landscapeLeftMode() 锁横屏，等 videoParams 到达才按竖屏纠正，
    // 表现为「先横着 → 过一会儿自动变竖」；预览态因 portraitUpMode 恰好与
    // 物理姿态一致而不显形。
    inst
      .._refCount += 1
      ..isLive = isLive;
    return inst;
  }

  // ===== 播放器与视频输出 =====

  Player? _mpv;
  final List<StreamSubscription<Object>> _subs = [];

  /// 播放器实例只读访问（net_speed 网速读数等外部诊断消费）
  Player? get mpvPlayer => _mpv;

  /// media_kit 视频控制器（Rxn：视图/字幕层 Obx 实时读——mount 早于
  /// setDataSource 就绪的场景禁止 initState 拍照，CLAUDE.md 全屏换面实锤）
  final Rxn<VideoController> videoController = Rxn<VideoController>();

  int _refCount = 0;
  bool _hasVideoParams = false;
  bool _pendingAutoFullScreen = false;
  Timer? _autoFsFallbackTimer;
  String? _mpvUa;
  String? _mpvReferer;
  int _videoW = 0;
  int _videoH = 0;

  // ===== 内核状态（宿主消费面） =====

  @override
  final Rx<DataStatus> dataStatus = DataStatus.none.obs;
  @override
  final RxInt position = 0.obs;
  @override
  final RxInt buffered = 0.obs;
  @override
  final RxInt duration = 0.obs;
  @override
  int durationInMilliseconds = 0;
  @override
  final RxBool isBuffering = false.obs;
  @override
  final MpvPlayerStatus playerStatus = PlayerStatus.paused.obs;
  @override
  final RxBool onlyPlayAudio = false.obs;
  @override
  final RxBool isAudioTrack = false.obs;

  /// 播放速率（Rx 驱动）：控制层倍速钮的 Obx 直接读本 getter——
  /// **必须是 Rx**，普通 double 会让 Obx 零依赖 → GetX 抛 improper use
  /// → RenderErrorBox（无界约束下 100000×100000）撑爆控制层（实测根因）
  final RxDouble _playbackSpeed = Pref.playSpeedDefault.obs;

  @override
  double get playbackSpeed => _playbackSpeed.value;

  @override
  DataSource get dataSource => _dataSource;
  DataSource _dataSource = NetworkSource(videoSource: '');

  // ===== 字幕（mpv sub-text 管线：内嵌轨 + 外挂 sub-add 注入轨统一经
  // media_kit SubtitleView 渲染；样式热更新 = 重写 subtitleConfig） =====

  late int subtitlePaddingH = Pref.subtitlePaddingH;
  late int subtitlePaddingB = Pref.subtitlePaddingB;
  late double subtitleBgOpacity = Pref.subtitleBgOpacity;
  late double subtitleStrokeWidth = Pref.subtitleStrokeWidth;
  late int subtitleFontWeight = Pref.subtitleFontWeight;
  late double subtitleFontScale = Pref.subtitleFontScale;
  late double subtitleFontScaleFS = Pref.subtitleFontScaleFS;

  late final bool enableDragSubtitle = Pref.enableDragSubtitle;

  TextStyle get subTitleStyle => TextStyle(
        height: 1.5,
        fontSize:
            16 * (isFullScreen.value ? subtitleFontScaleFS : subtitleFontScale),
        letterSpacing: 0.1,
        wordSpacing: 0.1,
        color: Color(Pref.subtitleTextColor),
        fontWeight: FontWeight.values[subtitleFontWeight],
        backgroundColor: subtitleBgOpacity == 0
            ? null
            : Colors.black.withValues(alpha: subtitleBgOpacity),
      );

  final Rx<SubtitleViewConfiguration> subtitleConfig =
      const SubtitleViewConfiguration(style: TextStyle()).obs;

  SubtitleViewConfiguration get subtitleConfigOf {
    final style = subTitleStyle;
    return SubtitleViewConfiguration(
      style: style,
      strokeStyle: subtitleBgOpacity == 0
          ? style.copyWith(
              color: null,
              background: null,
              backgroundColor: null,
              foreground: Paint()
                ..color = Colors.black
                ..style = PaintingStyle.stroke
                ..strokeWidth = subtitleStrokeWidth,
            )
          : null,
      padding: EdgeInsets.only(
        left: subtitlePaddingH.toDouble(),
        right: subtitlePaddingH.toDouble(),
        bottom: subtitlePaddingB.toDouble(),
      ),
      textScaleFactor: 1,
    );
  }

  @override
  void updateSubtitleStyle() {
    subtitleConfig.value = subtitleConfigOf;
  }

  /// 拖拽字幕落点持久化（SubtitleView 拖字幕回调）
  void onUpdatePadding(EdgeInsets padding) {
    subtitlePaddingB = padding.bottom.round().clamp(0, 200);
    _persistSubtitleSettings();
  }

  void _persistSubtitleSettings() {
    GStorage.setting.putAllNE({
      SettingBoxKey.subtitleFontScale: subtitleFontScale,
      SettingBoxKey.subtitleFontScaleFS: subtitleFontScaleFS,
      SettingBoxKey.subtitlePaddingH: subtitlePaddingH,
      SettingBoxKey.subtitlePaddingB: subtitlePaddingB,
      SettingBoxKey.subtitleBgOpacity: subtitleBgOpacity,
      SettingBoxKey.subtitleStrokeWidth: subtitleStrokeWidth,
      SettingBoxKey.subtitleFontWeight: subtitleFontWeight,
    });
  }

  /// 像素分辨率（原始档画面比例用；videoParams 实时更新）
  ({int w, int h})? get videoPixelDims =>
      (_videoW > 0 && _videoH > 0) ? (w: _videoW, h: _videoH) : null;

  @override
  KernelCapabilities get capabilities => const KernelCapabilities(
        superResolution: true,
        screenshot: true,
        videoFit: true,
        netSpeed: true,
        flip: true,
        listenVideo: true,
        playerVolume: true,
      );

  @override
  double? get videoAspect {
    if (_videoW <= 0 || _videoH <= 0) return null;
    return _videoW / _videoH;
  }

  // ===== 数据源加载 =====

  @override
  Future<void> setDataSource(
    DataSource dataSource, {
    bool isLive = false,
    bool autoplay = true,
    Duration? seekTo,
    double speed = 1.0,
    int? width,
    int? height,
    Duration? duration,
    bool? isVertical,
    VoidCallback? onInit,
    Volume? volume,
    bool autoFullScreenFlag = false,
    Map<String, String> httpHeaders = const {},
  }) async {
    // 新会话不继承长按加压态；播完态重置（守卫链与 Exo 同款教训）
    resetLongPressBoostState();
    playerStatus.value = PlayerStatus.paused;
    this.isLive = isLive;
    _dataSource = dataSource;
    // 与 MPV 内核一致（勿改成「仅显式值才覆盖」）：初值一律 false，方向
    // 完全交由 videoParams 按真实分辨率判定——早期移植版的「全屏切内核一次
    // 到位」正是这条时序（若保留宿主回填的竖屏快照，先收到的中间尺寸
    // 会把屏幕转横、真值到达再转竖，表现为先横后竖的两次翻转）。
    this.isVertical.value = isVertical ?? false;
    dataStatus.value = DataStatus.loading;
    isBuffering.value = true;
    isAudioTrack.value = false;
    _hasVideoParams = false;
    // 外挂字幕注入轨记录随新媒体清空（旧轨不复存在；宿主换集链负责
    // loadExternalSubtitle(null) 与重挂，SUBTITLE-DESIGN §4.5）
    _externalSubTrackIds.clear();
    firstFrameAt = null;
    danmakuController?.clear();
    PlayDiag.sessionStart(
      dataSource.videoSource,
      kernel: 'mpv',
      isLive: isLive,
      headers: httpHeaders,
    );

    try {
      final player = await _ensurePlayer();

      // URL 形态修正（DASH/无后缀源实锤链）：剥 fragment + 容器提示转后缀
      final rawSrc = dataSource.videoSource;
      final hintExt = containerExtOf(rawSrc);
      var video = stripUrlFragment(rawSrc);
      if (hintExt != null && !video.contains(hintExt)) {
        video = appendPathSuffix(video, hintExt);
      }
      PlayDiag.event('url.into.mpv', 'tail=${_tailOf(video)}');

      // 缓冲档位（2.1.4，WiFi/有线=快起步、其余=保守）：点播才分档，
      // 直播走 initLiveBuffer 不变；本地文件 cache=no 不变。
      // 档位判断 300ms 超时回落保守档，绝不拖起播。
      final fastStart = !isLive && dataSource is! FileSource
          ? await NetworkTier.isFastStart()
          : false;
      // 双流源（视频+独立音频）：mpv EDL 串联（字节长度声明供 demuxer 定界）
      final extras = <String, String>{
        if (dataSource is FileSource)
          'cache': 'no'
        else if (isLive)
          ...Pref.initLiveBuffer()
        else
          ...Pref.initBuffer(playbackSpeed: speed, fastStart: fastStart),
      };
      if (dataSource.audioSource case final rawAudio? when rawAudio.isNotEmpty) {
        final audio = stripUrlFragment(rawAudio);
        final fileSrc = dataSource is FileSource;
        if (onlyPlayAudio.value) {
          video = audio;
        } else {
          video = 'edl://'
              '!no_chapters;'
              '%${fileSrc ? utf8.encode(video).length : video.length}%$video;'
              '!new_stream;!no_chapters;'
              '%${fileSrc ? utf8.encode(audio).length : audio.length}%$audio';
        }
        audioFilterExtras(volume, map: extras);
      }

      // 请求头三通道分离 + open 前属性复设（open 内部重建 playlist 有
      // property 重置窗口——双保险见类注释）
      if (httpHeaders.isNotEmpty) {
        final h = splitMediaHeaders(httpHeaders);
        _mpvUa = h.ua ?? BrowserUa.pc;
        _mpvReferer = h.referer;
        player.setMediaHeader(
          userAgent: _mpvUa,
          referer: _mpvReferer,
          headers: h.rest.isEmpty ? null : h.rest,
        );
      }
      if (_mpvUa != null) {
        player.setProperty('user-agent', _mpvUa!);
      }
      if (_mpvReferer != null) {
        player.setProperty('referrer', _mpvReferer!);
      }

      await player.open(
        Media(video, start: seekTo, extras: extras.isEmpty ? null : extras),
        play: false,
      );
      if (_refCount == 0) {
        // 加载飞行中宿主已退出：不进 loaded/不回调，按失败面收尾
        PlayDiag.event('race.abort', 'open 返回后宿主已销毁(count=0)');
        dataStatus.value = DataStatus.error;
        return;
      }

      updateDuration(duration ?? player.state.duration);
      position.value = buffered.value = seekTo?.inSeconds ?? 0;
      dataStatus.value = DataStatus.loaded;

      if (autoFullScreenFlag && autoEnterFullScreen) {
        // 推迟到首帧分辨率参数到达（videoParams 监听补触发，竖屏源一次进
        // 对方向）；3s 未到按横屏兜底
        _pendingAutoFullScreen = true;
        _autoFsFallbackTimer?.cancel();
        _autoFsFallbackTimer = Timer(const Duration(seconds: 3), () {
          if (_pendingAutoFullScreen) {
            _pendingAutoFullScreen = false;
            triggerFullScreen(status: true);
          }
        });
      }

      // 会话基准倍速（宿主按 basePlaybackSpeed 传值：长按临时 3x 不带入）
      lastPlaybackSpeed = speed;
      _playbackSpeed.value = speed;
      await player.setRate(speed);
      if (autoplay) {
        await play();
      }
      onInit?.call();
    } catch (err, stackTrace) {
      dataStatus.value = DataStatus.error;
      PlayDiag.event('init.error', '$err');
      PlayDiag.sessionEnd('error');
      LogBus.instance.log(LogLevel.error, 'kernel', 'mpv init: $err',
          detail: '$stackTrace');
      if (kDebugMode) debugPrint('[mpv-kernel] setDataSource failed: $err');
    }
  }

  // ===== 播放器创建 =====

  Future<Player> _ensurePlayer() async {
    final existing = _mpv;
    if (existing != null) return existing;

    final mpvOptions = <String, String>{
      'video-sync': Pref.videoSync,
      if (PlatformUtils.isAndroid) 'ao': Pref.audioOutput,
      // 移动端 mpv 内部音量恒满（实际声量=系统媒体音量）；桌面走软音量
      'volume':
          (PlatformUtils.isMobile ? 100 : volume.value * 100).toString(),
      'volume-max': kMpvMaxVolume.toString(),
      if (Pref.autosync != '0') 'autosync': Pref.autosync,
    };

    final player = await Player.create(
      configuration: PlayerConfiguration(
        logLevel: kDebugMode ? MPVLogLevel.debug : MPVLogLevel.error,
        options: mpvOptions,
      ),
    );
    _mpv = player;

    // 视频输出：真机不设 vo（render 上下文 + android gpu-context）、
    // attachAfter=false；模拟器 GL 桥 SIGTRAP → mediacodec_embed 直渲绕行
    final emulator = PlatformUtils.isEmulator;
    videoController.value = await VideoController.create(
      player,
      configuration: VideoControllerConfiguration(
        enableHardwareAcceleration: emulator ? true : Pref.hwRender,
        androidAttachSurfaceAfterVideoParameters: false,
        vo: emulator ? 'mediacodec_embed' : null,
        hwdec: emulator ? 'mediacodec' : null,
      ),
    );
    // 默认 UA（无源下发时的兜底，与浏览器一致）
    player.setMediaHeader(userAgent: BrowserUa.pc);
    _wireStreams(player);
    return player;
  }

  // ===== 流 → 内核状态映射 =====

  void _wireStreams(Player player) {
    final s = player.stream;
    _subs.addAll([
      s.playing.listen((playing) {
        WakelockPlus.toggle(enable: playing);
        // 播放已开始但 dataStatus 仍卡 loading（duration 事件迟到）兜底
        if (playing && dataStatus.value == DataStatus.loading) {
          dataStatus.value = DataStatus.loaded;
        }
        playerStatus.value =
            playing ? PlayerStatus.playing : PlayerStatus.paused;
        for (final cb in statusListeners) {
          cb(playerStatus.value);
        }
      }),
      s.completed.listen((completed) {
        if (!completed) return;
        playerStatus.value = PlayerStatus.completed;
        PlayDiag.sessionEnd('ended');
        for (final cb in statusListeners) {
          cb(PlayerStatus.completed);
        }
      }),
      s.videoParams.listen((params) {
        final w = params.w ?? 0;
        final h = params.h ?? 0;
        if (w <= 0 || h <= 0) {
          // 纯音频轨判定：无视频参数且已有时长
          if (dataStatus.value == DataStatus.loaded && duration.value > 0) {
            isAudioTrack.value = true;
          }
          return;
        }
        _hasVideoParams = true;
        _videoW = w;
        _videoH = h;
        isAudioTrack.value = false;
        notifyFirstFrame();
        final vertical = h > w;
        if (isVertical.value != vertical) {
          isVertical.value = vertical;
          // 全屏中参数迟到：立即纠正全屏方向
          if (isFullScreen.value) {
            changeOrientation(isVertical: vertical);
          }
        }
        resolutionLabel.value = resolutionTextOf(w, h);
        if (_pendingAutoFullScreen) {
          _pendingAutoFullScreen = false;
          _autoFsFallbackTimer?.cancel();
          triggerFullScreen(status: true);
        }
      }),
      s.position.listen((pos) {
        // 事件源加倍：有声播放 position 必然持续到达，单点 playing 未到
        // 也能解除 loading 蒙层
        if (dataStatus.value == DataStatus.loading) {
          dataStatus.value = DataStatus.loaded;
        }
        final sec = pos.inSeconds;
        if (sec != position.value && !isSeeking.value) {
          position.value = sec;
        }
        for (final cb in positionListeners) {
          cb(pos);
        }
      }),
      s.duration.listen(updateDuration),
      s.buffer.listen((buf) => buffered.value = buf.inSeconds),
      s.buffering.listen((b) => isBuffering.value = b),
      s.log.listen((log) {
        final lt = log.text.toLowerCase();
        if (lt.contains('codec') ||
            lt.contains('vdec') ||
            lt.contains('hwdec')) {
          PlayDiag.event('codec.event', '${log.prefix}: ${log.text}');
        }
        if (log.level == 'error' || log.level == 'fatal') {
          LogBus.instance.log(LogLevel.error, 'kernel',
              'mpv ${log.level}: ${log.prefix}: ${log.text}');
        } else if (LogSettings.enabled.value) {
          debugPrint(log.toString());
        }
      }),
      s.error.listen((err) {
        if (dataSource is FileSource && err.startsWith('Failed to open file')) {
          return;
        }
        final le = err.toLowerCase();
        if (le.contains('http') || le.contains('tcp') || le.contains('ssl')) {
          PlayDiag.event('net.error', err);
        }
        LogBus.instance.log(LogLevel.warn, 'kernel', 'mpv error: $err');
        // 打不开媒体（URL 失效/格式不可识别）→ 显式错误面（否则 UI 停 loading）
        if (le.contains('failed to open') || le.contains('failed to recognize')) {
          if (dataStatus.value != DataStatus.error) {
            dataStatus.value = DataStatus.error;
            PlayDiag.sessionEnd('error');
          }
        }
      }),
    ]);
  }

  void _unwireStreams() {
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
  }

  // ===== 字幕轨（mpv 管线：外挂 sub-add 注入 + 内嵌轨枚举/选择） =====

  /// 本会话经 sub-add 注入的 mpv 轨道 id（embeddedSubtitles 映射时排除
  /// 防双计）；换集清空
  final Set<String> _externalSubTrackIds = {};

  @override
  Future<void> loadExternalSubtitle(SubEntry? sub) async {
    final player = _mpv;
    if (player == null) return;
    // 关闭外挂：内嵌轨回 auto（mpv 自动选择语义，互斥解除）
    if (sub?.normalizedPath == null) {
      _externalSubTrackIds.clear();
      await MpvWriteGuard.async(
        'sub.close',
        () => player.setSubtitleTrack(SubtitleTrack.auto()),
      );
      return;
    }
    // 禁直挂远程 URL（SUBTITLE-DESIGN 红线 2）：normalizedPath 已是
    // Loader 归一后的本地缓存文件——mpv sub-add 带不上播放流的
    // Referer/UA，直挂必 403
    final before = player.state.tracks.subtitle.map((t) => t.id).toSet();
    await MpvWriteGuard.async(
      'sub.add',
      () => player.setSubtitleTrack(SubtitleTrack.uri(
            sub!.normalizedPath!,
            title: sub.name,
            language: sub.lang ?? 'auto',
          )),
    );
    // sub-add 落地后 track-list 事件异步到达：轮询 diff 出本次注入轨 id
    String? injectedId;
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final added = player.state.tracks.subtitle
          .where((t) =>
              !before.contains(t.id) && !_externalSubTrackIds.contains(t.id))
          .toList();
      if (added.isNotEmpty) {
        injectedId = added.first.id;
        break;
      }
    }
    if (injectedId == null) return;
    _externalSubTrackIds.add(injectedId);
    // media_kit 的 uri 分支是 `sub-add <path> cached`（加载不选中）：
    // 显式切 sid 激活（关闭外挂经上方 auto 分支恢复）
    final entry = sub;
    await MpvWriteGuard.async(
      'sub.select',
      () => player.setSubtitleTrack(
        SubtitleTrack(injectedId!, entry!.name, entry.lang),
      ),
    );
  }

  @override
  List<SubEntry> get embeddedSubtitles {
    final player = _mpv;
    if (player == null) return const [];
    final selectedId = player.state.track.subtitle.id;
    return [
      for (final t in player.state.tracks.subtitle)
        if (!_externalSubTrackIds.contains(t.id))
          SubEntry(
            id: t.id,
            name: (t.title?.isNotEmpty == true)
                ? t.title!
                : (t.language?.isNotEmpty == true)
                    ? t.language!
                    : '轨道 ${t.id}',
            origin: SubOrigin.embedded,
            lang: t.language,
            selected: t.id == selectedId,
          ),
    ];
  }

  @override
  Future<void> selectEmbeddedSubtitle(SubEntry sub) async {
    final player = _mpv;
    if (player == null) return;
    await MpvWriteGuard.async(
      'sub.embedded',
      () => player.setSubtitleTrack(SubtitleTrack(sub.id, sub.name, sub.lang)),
    );
  }

  // ===== 超分 shader（Anime4K，MIT glsl；选择不持久化——与现行为一致） =====

  String? _shadersDir;
  Future<String> get _shadersDirReady async {
    if (_shadersDir != null) return _shadersDir!;
    return _shadersDir = await AssetUtils.getOrCopy(
      'assets/shaders',
      Assets.mpvAnime4KShaders.followedBy(Assets.mpvAnime4KShadersLite),
      path.join(appSupportDirPath, 'anime_shaders'),
    );
  }

  @override
  Future<void> setShader([SuperResolutionType? type]) async {
    final player = _mpv;
    if (player == null) return;
    if (type != null) {
      superResolutionType.value = type;
    } else {
      type = superResolutionType.value;
    }
    // glsl-shaders 写经守卫（闭包直接 await 无 catch，dispose 竞态裸抛）；
    // shader 落盘刻意留在守卫外——落盘失败是真实初始化错误须走 init.error
    switch (type) {
      case SuperResolutionType.disable:
        await MpvWriteGuard.async(
          'glsl.clr',
          () => player.command(const ['change-list', 'glsl-shaders', 'clr', '']),
        );
      case SuperResolutionType.efficiency:
        final lite = PathUtils.buildShadersAbsolutePath(
          await _shadersDirReady,
          Assets.mpvAnime4KShadersLite,
        );
        await MpvWriteGuard.async(
          'glsl.set',
          () => player.command(['change-list', 'glsl-shaders', 'set', lite]),
        );
      case SuperResolutionType.quality:
        final full = PathUtils.buildShadersAbsolutePath(
          await _shadersDirReady,
          Assets.mpvAnime4KShaders,
        );
        await MpvWriteGuard.async(
          'glsl.set',
          () => player.command(['change-list', 'glsl-shaders', 'set', full]),
        );
    }
  }

  /// 时长到达（含纯音频兜底判定：duration 先于 videoParams 时在此补判）
  void updateDuration(Duration value) {
    duration.value = value.inSeconds;
    durationInMilliseconds = value.inMilliseconds;
    if (!_hasVideoParams &&
        dataStatus.value == DataStatus.loaded &&
        value.inMilliseconds > 0) {
      isAudioTrack.value = true;
    }
  }

  // ===== 播放原语 =====

  @override
  Future<void> play({bool repeat = false, bool hideControls = true}) async {
    if (_refCount == 0) return;
    controls = !hideControls;
    if (repeat) {
      await seekTo(Duration.zero, isSeek: false);
    }
    await _mpv?.play();
    playerStatus.value = PlayerStatus.playing;
  }

  @override
  Future<void> pause({bool notify = true, bool isInterrupt = false}) async {
    await _mpv?.pause();
    playerStatus.value = PlayerStatus.paused;
  }

  @override
  Future<void> seekTo(Duration pos, {bool isSeek = true}) async {
    await _mpv?.seek(pos);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    lastPlaybackSpeed = speed;
    _playbackSpeed.value = speed;
    await _mpv?.setRate(speed);
  }

  /// 桌面软音量（0~1 → mpv 0~100；移动端音量走系统，不消费本方法）
  @override
  Future<void> kernelSetVolume(double vol) async {
    if (!PlatformUtils.isDesktop) return;
    _mpv?.setProperty(
        'volume', (vol.clamp(0.0, 1.0) * 100).toString());
  }

  @override
  Future<void> replayOrToggle() async {
    if (isCompleted) {
      await seekTo(Duration.zero, isSeek: false);
      await play();
    } else if (playerStatus.value.isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  @override
  bool get isCompleted => playerStatus.value.isCompleted;

  @override
  int get positionInMilliseconds => position.value * 1000;

  /// 听视频（vid=no 关画面只出声；再开回 auto）
  @override
  Future<void> setOnlyPlayAudio(bool on) async {
    onlyPlayAudio.value = on;
    _mpv?.setProperty('vid', on ? 'no' : 'auto');
  }

  /// 截图（mpv 原生 screenshot-raw → ui.Image）
  @override
  Future<Image?> captureVideoFrame() async {
    try {
      return await _mpv?.screenshot();
    } catch (_) {
      return null;
    }
  }

  // ===== 生命周期 =====

  @override
  void releasePlayCount() {
    if (_refCount > 0) _refCount -= 1;
    if (_refCount > 0) return;
    _teardown();
  }

  void _teardown() {
    _autoFsFallbackTimer?.cancel();
    _unwireStreams();
    final mpv = _mpv;
    _mpv = null;
    videoController.value = null;
    _mpvUa = null;
    _mpvReferer = null;
    _videoW = _videoH = 0;
    unawaited(mpv?.dispose());
    kernelCommonDispose();
    _instance = null;
    onClose();
  }

  static String _tailOf(String u) =>
      u.length <= 90 ? u : '…${u.substring(u.length - 90)}';
}
