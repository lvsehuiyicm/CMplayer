import 'dart:async' show Timer, unawaited;
import 'dart:ui' as ui show Image;

import 'package:ds_player/models/video/play/url.dart' show Volume;
import 'package:ds_player/plugin/player_kernel/exo_embedded_subs.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/services/media/shot_service.dart';
import 'package:ds_player/plugin/player_kernel/media_container.dart'
    show effectivePathOf;
import 'package:ds_player/plugin/mpv_kernel/models/data_source.dart';
import 'package:ds_player/plugin/mpv_kernel/models/data_status.dart';
import 'package:ds_player/plugin/mpv_kernel/models/play_status.dart';
import 'package:ds_player/services/diag/play_diag.dart';
import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/t4/play_resolver.dart' show probeStream;
import 'package:ds_player/services/subtitle/sub_entry.dart';
import 'package:ds_player/utils/local_path.dart';
import 'package:ds_player/utils/network_tier.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart'
    show VoidCallback, debugPrint, kDebugMode;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

/// ExoPlayer 内核（video_player 官方插件，Android 底层 ExoPlayer/Media3）。
/// 轻量优先：不支持超分 shader/截图/PiP（UI 按 capability 隐藏）。
class ExoKernel extends PlayerKernel with WidgetsBindingObserver {
  ExoKernel() {
    // 锁屏/退后台中断语义自管（见 didChangeAppLifecycleState）：构造仅在
    // getInstance 的 _instance ??= 处发生一次，注册/注销与 dispose 对称
    WidgetsBinding.instance.addObserver(this);
  }

  VideoPlayerController? _vc;

  /// 锁屏时被本 observer 暂停的标记：回前台只恢复自己暂停的，
  /// 不碰用户手动暂停的（对齐 MPV 视图 _pauseDueToPauseUponEnteringBackgroundMode）
  bool _pausedByLifecycle = false;

  /// 人为停住标记：任何显式暂停路径（pause()/lifecycle 退后台/replayOrToggle
  /// 暂停分支）置位，play 类路径清除——片尾截断兜底（见 _onTick）用它排除
  /// 「用户主动暂停在片尾附近」被误判成播完
  bool _heldByPause = false;

  /// 本源是否已向宿主发过播完事件（连播幂等依据，2026-09-23 断链实锤后
  /// 从 playerStatus==completed 改为独立标志）：真机日志实锤 playerStatus
  /// 会在宿主未收到通知的情况下已是 completed（状态写入与通知失步），以它
  /// 做幂等判据会把本该通知宿主的播完静默吞掉 → 连播断链。setDataSource/
  /// play/replayOrToggle 重播时重置
  bool _completedNotified = false;

  /// 片尾停住确认定时器（截断兜底，恒单实例）
  Timer? _endConfirmTimer;

  void _clearEndConfirm() {
    _endConfirmTimer?.cancel();
    _endConfirmTimer = null;
  }

  /// 进入人为停住态（清兜底定时器：截断判定只认自然停住）
  void _holdPause() {
    _heldByPause = true;
    _clearEndConfirm();
  }

  /// 离开人为停住态（恢复播放类路径共用）
  void _releaseHold() {
    _heldByPause = false;
    _clearEndConfirm();
  }

  /// 播完收口（精确到点与截断兜底共用）：置态 + 断 wakelock + 通知宿主。
  /// 幂等依据 = [_completedNotified]（宿主通知专属标志），**不用
  /// playerStatus**——它会被外部写成 completed 而宿主从未收到（断链实锤），
  /// 以它判重会把本该通知的播完吞掉。[via] = precise/buffered，
  /// pos/dur 为收口现场（连播断链诊断留痕）
  void _fireCompleted(String via, int posSec, int durSec) {
    _clearEndConfirm();
    if (_completedNotified) {
      debugPrint('[DSDEBUG] exo 播完收口幂等跳过(via=$via pos=$posSec/'
          'dur=$durSec status=${playerStatus.value})');
      return;
    }
    _completedNotified = true;
    debugPrint('[DSDEBUG] exo 播完收口(via=$via pos=$posSec/dur=$durSec '
        'prev=${playerStatus.value})');
    playerStatus.value = .completed;
    WakelockPlus.toggle(enable: false);
    PlayDiag.sessionEnd('ended');
    for (final element in statusListeners) {
      element(.completed);
    }
  }

  // ---- E1 解码方式切换（docs/player/EXO-DECODER-MODE-DESIGN.md §3.3/§4）----
  // fork 自注册通道：下发解码偏好（setMode）+ 接收实际 decoder 上报
  //（onVideoDecoder）。偏好是 native 进程级静态，首播前无条件下发（幂等）。
  static const MethodChannel _decoderChannel =
      MethodChannel('io.flutter.plugins.videoplayer/exo_decoder');

  // ---- 缓冲档位（2.1.4，MarcoMovie 播放缓冲调优）：起播/重缓冲时长按网络
  // 分档（WiFi/有线=fast 500/1400ms，其余=standard 2500/5000ms）；native
  // 侧进程级静态，Dart 每次 setDataSource 前下发（未下发默认 fast）。
  // 通道异常不炸播放——下发失败时 native 侧按默认 fast 档建 player。
  static const MethodChannel _loadControlChannel =
      MethodChannel('io.flutter.plugins.videoplayer/load_control');

  static Future<void> _pushLoadControlProfile() async {
    try {
      final fast = await NetworkTier.isFastStart();
      await _loadControlChannel.invokeMethod<void>(
          'setLoadControlProfile', fast ? 1 : 0);
    } catch (_) {
      // 通道异常不炸播放：native 侧默认 fast 档
    }
  }
  static bool _decoderBridgeReady = false;

  static void _ensureDecoderBridge() {
    if (_decoderBridgeReady) return;
    _decoderBridgeReady = true;
    _decoderChannel.setMethodCallHandler((call) async {
      if (call.method == 'onVideoDecoder' && call.arguments is String) {
        _instance?._onDecoderReported(call.arguments as String);
      }
      return null;
    });
  }

  static Future<void> _pushDecoderMode() async {
    try {
      await _decoderChannel.invokeMethod<void>(
          'setMode', Pref.exoDecoderMode == 'sw' ? 'sw_first' : 'auto');
    } catch (_) {
      // 偏好/诊断面，通道异常不炸播放
    }
  }

  // ---- D5 内嵌字幕轨（docs/player/EXO-EMBEDDED-SUBTITLE-DESIGN.md §四）----
  // 旁路通道（fork D5b）+ 内核消费（D5c）：轨道快照 → embeddedSubtitles 映射；
  // cue → embeddedCueSink（宿主接线 ExternalSubController live cue 模式）。
  static bool _subsBridgeReady = false;

  static void _ensureSubsBridge() {
    if (_subsBridgeReady) return;
    _subsBridgeReady = true;
    ExoSubsChannel.init(
      onCues: (texts) => _instance?.embeddedCueSink?.call(texts),
      onTracks: (tracks) => _instance?._onEmbeddedTracks(tracks),
    );
  }

  /// native onTextTracks 快照（换集/dispose 清空，新流 prepare 后重报）
  final List<ExoTextTrack> _embeddedTracks = [];

  void _onEmbeddedTracks(List<ExoTextTrack> tracks) {
    _embeddedTracks
      ..clear()
      ..addAll(tracks);
    if (tracks.isNotEmpty) {
      final desc = tracks
          .map((t) =>
              'id=${t.id} ${t.label ?? t.language ?? '?'} sel=${t.selected}')
          .join(' | ');
      debugPrint('[DSDEBUG] exo 内嵌字幕轨: $desc');
    }
  }

  /// 换集/dispose 清理：轨道快照清空 + 回禁选态（起播默认，红线 5）
  void _exoSubsReset() {
    _embeddedTracks.clear();
    unawaited(ExoSubsChannel.select(-1));
  }

  /// 内嵌轨表（字幕面板内嵌区；轨道面板打开时宿主拉取）
  @override
  List<SubEntry> get embeddedSubtitles => [
        for (final t in _embeddedTracks)
          SubEntry(
            id: '${t.id}',
            name: (t.label?.isNotEmpty == true)
                ? t.label!
                : (t.language?.isNotEmpty == true)
                    ? t.language!
                    : '轨道 ${t.id}',
            origin: SubOrigin.embedded,
            lang: t.language,
            selected: t.selected,
          ),
      ];

  @override
  Future<void> selectEmbeddedSubtitle(SubEntry sub) =>
      ExoSubsChannel.select(int.tryParse(sub.id) ?? -1);

  @override
  Future<void> loadExternalSubtitle(SubEntry? sub) async {
    // 自绘外挂管线纯 Dart（ExternalSubController），内核无挂载动作；此处只
    // 做互斥收口：外挂激活/关闭一律回禁选态——与 mpv「外挂激活时内嵌静音」
    // 同语义（红线 5：防双字幕）
    await ExoSubsChannel.select(-1);
  }

  /// 当前会话实际视频解码器（null=未上报；换集重置）
  final Rxn<DecoderInfo> decoderInfo = Rxn<DecoderInfo>();

  /// 模拟器拦截（2026-09-15 用户闪退反馈）：模拟器无视频硬解（转译环境下
  /// 硬解初始化有 native crash 风险，Java 层回退救不了），hw 偏好归一为 auto
  static String normalizeMode(String mode) {
    if (mode == 'hw' && PlatformUtils.isEmulator) return 'auto';
    return mode;
  }

  /// 公开下发入口（设置页切换用）：ExoKernel 未实例化时通道未注册，invoke
  /// 异常被 _pushDecoderMode 内部吞掉，下次首播 getInstance 后会再推（幂等）
  static void pushDecoderMode() {
    _ensureDecoderBridge();
    unawaited(_pushDecoderMode());
  }

  bool _decoderFallbackToasted = false;

  void _onDecoderReported(String name) {
    final info = DecoderInfo(name, isSoftwareDecoderName(name));
    decoderInfo.value = info;
    PlayDiag.event('decoder.actual', '${info.name} (${info.isSoftware ? 'sw' : 'hw'})');
    // 「硬解优先却软解在播」= D4 回退正在发生，明示一次（每会话至多一次）
    if (Pref.exoDecoderMode == 'hw' && info.isSoftware && !_decoderFallbackToasted) {
      _decoderFallbackToasted = true;
      SmartDialog.showToast('硬解失败，已切换软解播放');
    }
  }

  /// 格式自适应重试状态：无显式后缀 URL 的容器推断（HLS↔渐进）失败后
  /// 按对立格式重试一次（电视页固定 isLive:true 会强制 HLS 提示，
  /// 点播 mp4 直链混入电视源时反向踩坑——双向覆盖）
  bool _formatRetried = false;
  int _stallTicks = 0;
  Future<void> Function()? _formatRetry;

  /// 起播前快速失败已落 error 面的幂等标志（2.1.4）：首帧未出即 hasError
  /// 只报一次；换集/setDataSource 重置
  bool _preFrameErrorSurfaced = false;

  static ExoKernel? _instance;
  int _playerCount = 0;

  static ExoKernel getInstance() {
    _ensureDecoderBridge();
    _ensureSubsBridge();
    _instance ??= ExoKernel();
    _instance!._playerCount += 1;
    PlayerKernel.currentKernel = _instance;
    return _instance!;
  }

  static void updatePlayCount() {
    final inst = _instance;
    if (inst == null) return;
    if (inst._playerCount <= 1) {
      inst.dispose();
    } else {
      inst._playerCount -= 1;
    }
  }

  @override
  void releasePlayCount() => updatePlayCount();

  final Rx<DataStatus> _dataStatus = Rx(.none);

  @override
  Rx<DataStatus> get dataStatus => _dataStatus;

  @override
  final playerStatus = MpvPlayerStatus(.playing);

  @override
  final RxInt position = RxInt(0);

  @override
  final RxInt buffered = RxInt(0);

  @override
  final RxInt duration = RxInt(0);

  @override
  int durationInMilliseconds = 0;

  @override
  final RxBool isBuffering = true.obs;

  /// 纯音频流（无视频轨）：播放 2 秒后仍无视频尺寸即判定（2 秒保护窗避开
  /// HLS master playlist 异步解析导致的 size 迟到误判），视图用它切换封面
  @override
  final RxBool isAudioTrack = false.obs;

  @override
  final RxBool onlyPlayAudio = false.obs;

  @override
  DataSource get dataSource => _dataSource;
  late DataSource _dataSource;

  int? width;
  int? height;

  final RxDouble _playbackSpeed = Pref.playSpeedDefault.obs;

  @override
  double get playbackSpeed => _playbackSpeed.value;

  @override
  bool get isCompleted {
    final v = _vc?.value;
    if (v == null) return false;
    if (v.duration == Duration.zero) return false;
    return v.position >= v.duration;
  }

  @override
  int get positionInMilliseconds => _vc?.value.position.inMilliseconds ?? 0;

  @override
  double? get videoAspect {
    final v = _vc?.value;
    final size = v?.size;
    if (size == null || size == Size.zero) return null;
    return size.width / size.height;
  }

  @override
  KernelCapabilities get capabilities =>
      // Android TrafficStats 出实时网速；无超分 shader。
      // videoFit（画面比例）视图层经共享 scaled_video_box 消费。
      // playerVolume：与 MPV/IJK 同口径——移动端音量统一系统媒体音量
      //（基类 setVolume，YouTube/B站系主流做法），本条目三内核一致
      // screenshot：MediaMetadataRetriever 抽帧（shot_service，基类
      // boundary 路径对外部纹理不可靠已弃）
      const KernelCapabilities(
          videoFit: true, netSpeed: true, playerVolume: true, screenshot: true);

  /// 最近一次播放的 headers（截图抽帧防盗链用）
  Map<String, String> _lastHttpHeaders = const {};

  @override
  Future<ui.Image?> captureVideoFrame() => ShotService.captureAt(
      dataSource.videoSource, positionInMilliseconds, _lastHttpHeaders);

  VideoPlayerController? get videoPlayerController => _vc;

  /// 外部加载直链（对齐 PlayerKernel.setDataSource 主参数）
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
    // 截图帧服务消费（captureVideoFrame override → MediaMetadataRetriever）
    _lastHttpHeaders = httpHeaders;
    // 新会话不继承长按加压态（换集/切内核时手势事件已断，残留 true 会让
    // 新片直接按 3x 起播且 UI 显示「倍速中」）
    resetLongPressBoostState();
    this.isLive = isLive;
    this.width = width;
    this.height = height;
    _dataSource = dataSource;
    // 必须重置：上一轮播完会把状态卡在 completed，而 _onTick 的守卫
    // （!= completed 才写 playing/paused）会永久挡住后续流转 → 第二轮
    // 播完 completed 不再发出，单集循环/连播第二轮即断（实测 zblj 嗅探源）
    playerStatus.value = PlayerStatus.paused;
    this.isVertical.value = isVertical ?? false;
    dataStatus.value = DataStatus.loading;
    isBuffering.value = true;
    isAudioTrack.value = false; // 换源重置，重新判定音/视频
    // 新会话不继承锁屏暂停标记：残留 true 会在回前台时误播刚换上、
    // 本处于暂停态的源
    _pausedByLifecycle = false;
    // 同理清截断兜底现场：上集尾部停住的定时器/人为停住标志不得跨会话；
    // 播完通知标志一并重置（新源播完必须重新通知宿主）
    _releaseHold();
    _clearEndConfirm();
    _completedNotified = false;
    _preFrameErrorSurfaced = false;
    danmakuController?.clear();
    // E1 解码方式：新会话重置实况 + 下发偏好（native static 幂等；切换后
    // 需重建 controller 才生效，故每次 setDataSource 都要推）
    _ensureDecoderBridge();
    decoderInfo.value = null;
    _decoderFallbackToasted = false;
    unawaited(_pushDecoderMode());
    // D5 内嵌字幕清理：换集回禁选态 + 轨道快照清空（新流 prepare 后重报）
    _ensureSubsBridge();
    _exoSubsReset();
    // 播放诊断会话（HARMONY-DIAG-DESIGN §4.3）：一次 setDataSource 一会话
    firstFrameAt = null;
    PlayDiag.sessionStart(
      dataSource.videoSource,
      kernel: 'exo',
      isLive: isLive,
      headers: httpHeaders,
    );

    // 静音旧源（2026-09-23 连播断链实锤）：旧 vc 若停在 EOF 态，dispose
    // 前的残余 tick（value 字段抖动）会再次触发播完收口——此时新源的
    // _completedNotified 刚被重置，残余收口把它重新置 true → 新源播完被
    // 误判「已通知宿主」→ 连播断链。凡连播进入的集（旧源必停在 EOF）必
    // 中招；手动选集旧源停在中间不触发。旧源状态从本入口起全部作废
    _vc?.removeListener(_onTick);
    await _vc?.pause();
    await _disposeController();
    // FFmpeg 软解 so 兜底加载（plugin_ffmpeg）：Activity onCreate 已后台预载，
    // 此处 await 原生 once 秒回——覆盖「插件后装/预载竞态」场景。必须早于
    // 首次 supportsFormat（buildAndInit 的 initialize 才建渲染器），且必须在
    // 旧源清理之后：它原本插在「重置 _completedNotified」与「摘旧源
    // listener」之间，await 原生往返的窗口内旧源 EOF 残余 tick 钻进来二次
    // 收口，把刚重置的标志重新置 true → 新集播完被幂等跳过 → 自动连播断
    // （v0.7.0 回归根因，小米真机短剧源两轮实锤）。未装插件/加载失败静默
    // 回落官方 MediaCodec。
    await KernelPluginManager.ensureFfmpegLoaded();

    if (_playerCount == 0) {
      // S6 守卫埋点（§5.3）：行为不变，只留痕——竞态不再查无此案
      PlayDiag.event('race.abort', 'setDataSource 入口：宿主已销毁(count=0)');
      return;
    }

    // 提示决策三级（PLAYBACK-COMPAT-DESIGN §四）：外部显式提示（电视选址
    // 探测产物 hlsHint）→ 内核自查 probe（无后缀 http 直链、点播等未探测
    // 路径——中转无后缀 HLS 曾走渐进首猜失败再 4s stall.retry，自查首猜
    // 即中）→ [effectivePathOf] 既有后缀/电视推断。后缀命中不 probe（明示
    // 无歧义）；probe 判不出/失败时行为与旧链完全一致
    final urlPath = effectivePathOf(dataSource.videoSource);
    final hasExplicitSuffix = urlPath.endsWith('.m3u8') ||
        urlPath.endsWith('.mpd') ||
        urlPath.endsWith('.ss') ||
        urlPath.endsWith('.ts') ||
        urlPath.endsWith('.flv') ||
        urlPath.endsWith('.mp4');
    var probedHls =
        dataSource is NetworkSource ? dataSource.hlsHint : null;
    bool? probedDash;
    if (probedHls == null &&
        !hasExplicitSuffix &&
        dataSource.videoSource.startsWith('http')) {
      final probe = await probeStream(dataSource.videoSource);
      probedHls = probe.isHls;
      probedDash = probe.isDash;
      PlayDiag.event(
          'container.probe', 'isHls=$probedHls isDash=$probedDash');
    }
    // DASH 终裁优先：jar 蜘蛛经 proxy 出的 DASH 清单无后缀，probe
    // 首字节 <MPD 判出后必须按 DASH 建源（渐进/HLS 兜底对 XML 清单
    // 必失败，2026-12-10 哔哩 jar 源实锤链）
    final hint = probedDash == true
        ? VideoFormat.dash
        : probedHls == null
            ? _formatHintOf(dataSource.videoSource, isLive)
            : (probedHls ? VideoFormat.hls : null);
    PlayDiag.event('container.hint',
        'hint=$hint 显式后缀=$hasExplicitSuffix');
    // 可重试 = HLS 提示或渐进推断（无显式容器后缀，真实容器存疑）；
    // 失败后按对立格式重试一次（电视源混点播 mp4 / 点播混电视 HLS 双向覆盖）
    final formatRetryable =
        (hint == VideoFormat.hls || hint == null) && !hasExplicitSuffix;
    final altHint = hint == VideoFormat.hls ? null : VideoFormat.hls;
    _stallTicks = 0;
    _formatRetry = null;
    // 每轮 setDataSource 重置重试标志：不重置则首集重试后，后续换集/
    // 换台的重试全被 !_formatRetried 挡住（「切集不能播、销毁 Exo 才
    // 恢复」实锤）
    _formatRetried = false;

    Future<bool> buildAndInit(VideoFormat? formatHint) async {
      final vc = VideoPlayerController.networkUrl(
        // 裸本地路径自适应：非标准源直给的 sdcard 绝对路径补 file:// 头，
        // Exo 按 scheme=file 走 FileDataSource（无 scheme 的装载行为不定）
        Uri.parse(ensureFileScheme(dataSource.videoSource)),
        httpHeaders: httpHeaders,
        formatHint: formatHint,
        // 锁屏听歌：video_player Dart 层默认注册 _VideoAppLifeCycleObserver
        // （allowBackgroundPlayback=false 时），锁屏（lifecycle paused）自动
        // pause、回前台恢复，且行为不可配置——「后台播放」开关对它无效。
        // 恒 true 压掉该观察者；中断/恢复语义由 ExoKernel 自管的
        // didChangeAppLifecycleState 现读 Pref.backgroundPlay 决定
        videoPlayerOptions: VideoPlayerOptions(
          allowBackgroundPlayback: true,
        ),
      );
      _vc = vc;
      final swInit = Stopwatch()..start();
      await vc.initialize();
      swInit.stop();
      PlayDiag.event('init.ok', '${swInit.elapsedMilliseconds}ms');
      if (_playerCount == 0 || _vc != vc) {
        // S6 守卫埋点（§5.3）：init 飞行中撞上销毁/换绑——H7 关键证据
        PlayDiag.event('race.abort',
            'init 返回后换绑/销毁（vc 失配或 count=0），本轮 init 结果丢弃');
        await vc.dispose();
        return false;
      }

      vc.addListener(_onTick);
      vcEpoch.value++; // 通知视图层（含全屏页）换绑新 controller
      updateDuration(vc.value.duration);
      // 首帧信号（尺寸首次非零；HLS 后续持续校正走 _onTick 的钩子）
      final size0 = vc.value.size;
      if (size0.width > 0 && size0.height > 0) {
        notifyFirstFrame();
      }
      // 竖屏自动判定：未显式指定时按实际分辨率（短剧竖屏全屏适配）
      final size = vc.value.size;
      this.isVertical.value = isVertical ?? (size.height > size.width);
      if (seekTo != null && seekTo > Duration.zero) {
        await vc.seekTo(seekTo);
        position.value = seekTo.inSeconds;
      }
      dataStatus.value = .loaded;

      if (autoplay) {
        await vc.play();
      }
      // 应用倍速（参数原先声明了但从未使用）：换集重建 controller 后速度
      // 会回落 1x 而 UI 仍显示旧倍速（自动连播后倍速丢失的实锤根因）。
      // 走 setPlaybackSpeed 而不是 vc 直调：同时同步 _playbackSpeed，
      // 目标就是 1x 时也把长按加压残留的 UI 值纠正回来
      await setPlaybackSpeed(speed);
      onInit?.call();
      return true;
    }

    // 缓冲档位下发（2.1.4）：必须在 buildAndInit（initialize 建 native
    // player）之前完成——档位是建 player 时的静态参数，建好改不了。
    await _pushLoadControlProfile();

    // 初始化（含播放启动）：任何异常按失败处理，由下方统一决定 HLS 重试
    var ok = false;
    var lastErr = '';
    try {
      await buildAndInit(hint);
      ok = true;
    } catch (e) {
      // 显式 E 级入 LogBus（HARMONY-DIAG-DESIGN §3.2，S3 消灭）：原先仅
      // kDebugMode debugPrint，release 下失败无任何原因记录；D7：cls= 分类
      // token 供诊断报告判读 codec/source 分布
      lastErr = '$e';
      final cls = classifyExoError(lastErr);
      PlayDiag.event('init.error', 'cls=${cls.name} $lastErr');
      if (kDebugMode) {
        debugPrint('exoPlayer init err: $e');
      }
      LogBus.instance.log(LogLevel.error, 'exo',
          'Exo 初始化失败(hint=$hint cls=${cls.name}): $e');
    }

    // 初始化失败 → 按对立格式重试一次（D5：codec 类跳过——解码器初始化失败
    // 与容器推断无关，重试只是 315ms 后再烧一次 + Source error 噪声
    // （docs/player/HARMONY-EXO-COMPAT-DESIGN.md §4.2），直接落 error 走降级状态机）
    if (!ok &&
        formatRetryable &&
        !_formatRetried &&
        _playerCount > 0 &&
        classifyExoError(lastErr) != ExoErrorClass.codec) {
      _formatRetried = true;
      _stallTicks = 0;
      await _disposeController();
      try {
        debugPrint(
            'exoFormatRetry: 初始化失败，按 ${altHint ?? '渐进'} 重试');
        await buildAndInit(altHint);
        ok = true;
      } catch (e) {
        lastErr = '$e';
        final cls = classifyExoError(lastErr);
        PlayDiag.event('init.error', '重试: cls=${cls.name} $lastErr');
        if (kDebugMode) debugPrint('exoFormatRetry err: $e');
        LogBus.instance.log(LogLevel.error, 'exo',
            'Exo 初始化失败(hint=${altHint ?? '渐进'}重试 cls=${cls.name}): $e');
      }
    }

    if (!ok) {
      dataStatus.value = DataStatus.error;
      final cls = classifyExoError(lastErr);
      // 终态记录 URL 特征供诊断关联（host 而非全 URL，避免敏感 query 入日志）
      final u = Uri.tryParse(dataSource.videoSource);
      LogBus.instance.log(LogLevel.warn, 'exo',
          'Exo 起播失败终态: cls=${cls.name} hint=$hint 显式后缀=$hasExplicitSuffix '
          'host=${u?.host ?? '?'}');
      // 网络类错误单列（H3/H4/H6 判据）；会话以 error 收口
      final l = lastErr.toLowerCase();
      if (l.contains('http') || l.contains('tcp') || l.contains('ssl')) {
        PlayDiag.event('net.error', 'cls=${cls.name} $lastErr');
      }
      PlayDiag.sessionEnd('error');
      return;
    }
    // 初始化成功但可重试（无显式容器后缀）：注册播放期 stall 检测
    // （渐进拉 HLS 文本会「成功」但 4 秒无时长无尺寸 → 触发对立格式重试）
    if (formatRetryable) {
      _formatRetry = () async {
        _formatRetried = true;
        _stallTicks = 0;
        await _vc?.pause();
        await _disposeController();
        if (_playerCount == 0) {
          PlayDiag.event('race.abort', 'stall 重试前宿主已销毁(count=0)');
          return;
        }
        debugPrint(
            'exoFormatRetry: 容器推断失败，按 ${altHint ?? '渐进'} 重试');
        await buildAndInit(altHint);
      };
    }
  }

  void _onTick() {
    final v = _vc?.value;
    if (v == null) return;
    // 起播前快速失败（2.1.4，MarcoMovie ResilientLoadErrorPolicy）：首帧未出
    // 且 controller 已报 hasError（点播 VOD）→ 直接落 error 面，不原地转圈。
    // 初始化失败已由 formatRetry 重试一次（仅一次），此处不再重试；直播除外
    // （BehindLiveWindow 等瞬时错误 Exo 会自愈，误杀代价大）。
    if (!_preFrameErrorSurfaced &&
        firstFrameAt == null &&
        !isLive &&
        v.hasError) {
      _preFrameErrorSurfaced = true;
      dataStatus.value = DataStatus.error;
      PlayDiag.sessionEnd('error');
      LogBus.instance.log(LogLevel.warn, 'exo',
          'Exo 起播前失败（首帧未出即 hasError）：${v.errorDescription ?? ''}');
    }
    position.value = v.position.inSeconds;
    // 位置事件必须广播：宿主 positionListeners 驱动弹幕逐秒 emit / 每 5s
    // 进度记忆 / 跳片尾到点续播——漏发即三功能全哑（MPV 在 position 流
    // 里有对应触发，此处对齐其契约：payload 为原始 Duration）
    for (final element in positionListeners) {
      element(v.position);
    }
    // 纯音频判定：已有时长、播放 2 秒后仍无视频尺寸（保护窗避开 HLS
    // size 异步解析迟到误判——见下方竖屏判定注释）
    isAudioTrack.value = v.duration > Duration.zero &&
        v.size == Size.zero &&
        v.position.inSeconds >= 2;
    if (v.duration != Duration.zero) {
      updateDuration(v.duration);
    }
    buffered.value = v.buffered.isEmpty
        ? 0
        : v.buffered.last.end.inSeconds;
    isBuffering.value = v.isBuffering;

    // HLS 流的分辨率在 initialize 返回后可能仍为 0x0（master playlist
    // 异步解析），持续校正竖屏判定，否则短剧全屏方向失效
    if (v.size.width > 0 && v.size.height > 0) {
      notifyFirstFrame(); // 首帧信号（幂等，仅首次生效）
      final vertical = v.size.height > v.size.width;
      if (isVertical.value != vertical) {
        isVertical.value = vertical;
        // 全屏中才确认竖横（HLS master playlist 异步解析导致参数迟到）：纠正方向
        if (isFullScreen.value) {
          changeOrientation(isVertical: vertical);
        }
      }
      resolutionLabel.value =
          resolutionTextOf(v.size.width.round(), v.size.height.round());
    }

    final target =
        v.isPlaying ? PlayerStatus.playing : PlayerStatus.paused;
    // 缓冲中 video_player 的 isPlaying 恒为 false，是「还没出画面」而非
    // 「想暂停」——不回拉，保留 play()/pause() 写入的意图态，否则点播放
    // 按钮后图标永远停在 ▶
    // 播完守卫用 _completedNotified（通知过宿主就别再流转），不用
    // playerStatus==completed：它会被外部写坏（2026-09-23 断链实锤），
    // 卡住后这里永远短路，播放恢复/暂停态全部失真
    if (!v.isBuffering &&
        playerStatus.value != target &&
        !_completedNotified &&
        v.position < v.duration) {
      playerStatus.value = target;
      // 屏幕常亮（对齐 MPV 的 stream.playing toggle）：视频播放不算用户
      // 交互，系统闲置锁屏计时器只认 wakelock——不申请则播放中照常锁屏
      //（设置锁屏 10s 即播 10s 被锁的实锤）。tick 覆盖绕过 play()/pause()
      // 的状态流转（音频焦点抢占、replayOrToggle 等）。
      WakelockPlus.toggle(enable: target == PlayerStatus.playing);
    }

    // 无显式后缀 URL 的 HLS 重试检测：渐进推断下 initialize 可能成功
    // 但拉 HLS 播放列表文本当普通流——持续无时长无尺寸（4 秒）即按 HLS
    // 重试一次（点播详情页播电视类源的通用兜底）
    if (_formatRetry != null && _stallTicks < 8) {
      if (v.duration == Duration.zero && v.size == Size.zero) {
        _stallTicks++;
        if (_stallTicks >= 8) {
          final retry = _formatRetry;
          _formatRetry = null;
          // 「渐进拉 HLS 文本」假播现场的唯一信号（§3.2），W 级留痕
          LogBus.instance.log(LogLevel.warn, 'exo',
              'exoFormatRetry: 4s 无时长无尺寸，按对立格式重试');
          PlayDiag.event('stall.retry', 'exo 8tick 对立格式重试');
          retry?.call();
          return;
        }
      } else {
        _stallTicks = 0;
      }
    }

    // 播完事件（video_player 无 completed 回调），两段判定：
    // ① 精确到点：position >= duration，正常流尾必然命中一次；
    // ② 截断兜底：Web 源尾部数据不足时 Exo 停在 duration-ε 不再前进、
    //    value 不再更新，①永不满足 → completed 不发 → 宿主连播断链
    //    （「顺序播放 1→2→3 后自动停止」实锤）。非人为停住（_heldByPause）
    //    且非缓冲地停在片尾 2s 窗口内，2.5s 后复查仍满足即按播完收口——
    //    video_player 停住后 tick 不再来，只能靠定时器确认
    // 时长下限 2s（douyu 中转 FLV 实时流实锤）：电视型流在点播上下文
    // （推送进详情页）metadata duration 是亚秒假值，旧「>0 即可判」在
    // 首帧后 ~200ms 即被 precise 秒杀成 completed。实时流没有「播完」
    // 语义；真超短视频（<2s）播完停末帧不连播，代价远小于误杀
    if (v.duration >= const Duration(seconds: 2) &&
        v.position >= v.duration) {
      _fireCompleted('precise', v.position.inSeconds, v.duration.inSeconds);
    } else if (!_heldByPause &&
        !v.isPlaying &&
        !v.isBuffering &&
        v.duration >= const Duration(seconds: 2) &&
        v.duration - v.position <= const Duration(seconds: 2)) {
      if (_endConfirmTimer == null) {
        debugPrint('[DSDEBUG] exo 片尾停住(未到点)，2.5s 后复查：'
            'pos=${v.position} dur=${v.duration} buf=${v.isBuffering} '
            'playing=${v.isPlaying} hold=$_heldByPause');
      }
      _endConfirmTimer ??= Timer(const Duration(milliseconds: 2500), () {
        _endConfirmTimer = null;
        final vc = _vc;
        if (vc == null || _heldByPause) return;
        final val = vc.value;
        if (val.duration >= const Duration(seconds: 2) &&
            !val.isPlaying &&
            !val.isBuffering &&
            val.position >= val.duration - const Duration(seconds: 2)) {
          _fireCompleted('buffered', val.position.inSeconds,
              val.duration.inSeconds);
        }
      });
    } else {
      _clearEndConfirm();
    }
  }

  void updateDuration(Duration value) {
    duration.value = value.inSeconds;
    durationInMilliseconds = value.inMilliseconds;
  }

  @override
  Future<void> play({bool repeat = false, bool hideControls = true}) async {
    controls = !hideControls;
    debugPrint('[DSDEBUG] exo play() repeat=$repeat '
        'status=${playerStatus.value} hold=$_heldByPause');
    _releaseHold();
    // 重新播放（含 seekend 重播/焦点恢复）：允许下次 EOF 重新通知宿主
    _completedNotified = false;
    if (repeat) {
      await seekTo(Duration.zero, isSeek: false);
    }
    await _vc?.play();
    playerStatus.value = PlayerStatus.playing;
    WakelockPlus.toggle(enable: true);
  }

  @override
  Future<void> pause({bool notify = true, bool isInterrupt = false}) async {
    debugPrint('[DSDEBUG] exo pause() '
        'status=${playerStatus.value} pos=${position.value}');
    _holdPause();
    await _vc?.pause();
    playerStatus.value = PlayerStatus.paused;
    WakelockPlus.toggle(enable: false);
  }

  /// 锁屏/退后台中断语义（「后台播放」开关对 Exo 生效的关键）：
  /// controller 的 allowBackgroundPlayback 恒 true 压掉 video_player 内置
  /// 观察者（其行为不可配置），由此处每次现读 Pref.backgroundPlay 决定
  /// 是否暂停/恢复——与 MPV 视图同构，开关切换即时生效。
  /// 开关开 → 不干预（保活由前台服务 BackgroundPlay 负责）；
  /// 开关关 → 退后台暂停、回前台恢复（状态与 wakelock 由 _onTick 同步）。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final bgPlay = Pref.backgroundPlay;
    if (bgPlay) return;
    final vc = _vc;
    if (vc == null) return;
    if (const <AppLifecycleState>[.paused, .detached].contains(state)) {
      // 按意图态判定（playerStatus 含缓冲中）：锁屏时正在缓冲的也一并
      // 停住，避免缓冲完成后自动开播
      if (playerStatus.value == PlayerStatus.playing) {
        _pausedByLifecycle = true;
        _holdPause(); // 退后台停住不参与截断兜底判定
        debugPrint('[DSDEBUG] exo lifecycle: 退后台($state)→暂停'
            '（后台播放=off）');
        unawaited(vc.pause());
      }
    } else if (_pausedByLifecycle) {
      _pausedByLifecycle = false;
      _releaseHold();
      debugPrint('[DSDEBUG] exo lifecycle: 回前台→恢复播放');
      unawaited(vc.play());
    }
  }

  @override
  Future<void> replayOrToggle() async {
    final vc = _vc;
    if (vc == null) return;
    if (!isLive && isCompleted) {
      await vc.seekTo(Duration.zero);
      _releaseHold();
      _completedNotified = false; // 手动重播：允许下次 EOF 重新通知宿主
      await vc.play();
    } else if (vc.value.isPlaying) {
      _holdPause();
      await vc.pause();
    } else {
      _releaseHold();
      await vc.play();
    }
  }

  @override
  Future<void> seekTo(Duration position, {bool isSeek = true}) async {
    if (_playerCount == 0) {
      PlayDiag.event('race.abort', 'seekTo 时宿主已销毁(count=0)');
      return;
    }
    if (position < Duration.zero) position = Duration.zero;
    isSeeking.value = true;
    await _vc?.seekTo(position);
    this.position.value = position.inSeconds;
    isSeeking.value = false;
    onSeekEnd();
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    lastPlaybackSpeed = playbackSpeed;
    await _vc?.setPlaybackSpeed(speed);
    _playbackSpeed.value = speed;
  }

  @override
  Future<void> kernelSetVolume(double volume) async {
    // 移动端音量统一走系统媒体音量（基类 setVolume → FlutterVolumeController，
    // 三内核同口径）；桌面恒 MPV 不经此内核——软音量路径无消费方，保持 no-op
  }

  @override
  void cancelLongPressTimer() {}

  @override
  void dispose() {
    if (kDebugMode) {
      debugPrint('[DSDEBUG] ExoKernel.dispose: count=$_playerCount');
    }
    // 全屏中原位换内核时旧实例的死不动全局方向（有继任者接管，复位由
    // 内嵌视图 pop 续体落在 kernelHolder 现值上）；正常退出路径标志已被
    // 续体先复位为 false，清理照旧
    if (!isFullScreen.value) resetScreenRotation();
    if (!isCloseAll && _playerCount > 1) {
      _playerCount -= 1;
      return;
    }
    _playerCount = 0;
    kernelCommonDispose();
    statusListeners.clear();
    positionListeners.clear();
    _clearEndConfirm();
    _embeddedTracks.clear(); // D5：轨道快照随会话销毁（native 侧单槽已在 vc.dispose 清位）
    _disposeController();
    WidgetsBinding.instance.removeObserver(this);
    _instance = null;
    super.dispose();
  }

  Future<void> _disposeController() async {
    final vc = _vc;
    _vc = null;
    // 必须通知视图层换绑：video_player 的 dispose 会删掉 native player
    // （`_players[id]`），而 UI 的 VideoPlayer(vc) widget 下一帧 build 时
    // 会按旧 id 取 player → 抛 `Bad state: No active player with ID N`
    // （真机央视频实锤：初始化失败销毁后 UI 未重建，异常刷屏）。
    // 递增 vcEpoch 让 Obx 重跑 → vc==null → 渲染占位，避免持旧 controller
    vcEpoch.value++;
    try {
      await vc?.dispose();
    } catch (e) {
      if (kDebugMode) debugPrint('exo dispose: $e');
    }
  }
}

/// Exo 数据源格式提示：video_player 按 URI 后缀推断媒体源类型，电视中转
/// （如 `*.php?id=x` 302 → m3u8）后缀无特征会被推断成渐进流，拿到 HLS
/// 播放列表文本后全部 extractor sniff 失败（UnrecognizedInputFormatException，
/// 实测 zblj 电视 CCTV1 全黑转圈）。电视无显式视频后缀时按 HLS 提示；
/// 点播与 .m3u8/.mpd/.ts/.flv/.mp4 显式直链不受影响。
///
/// 2026-09-20：改用 [effectivePathOf] 穿透代理 URL（见其注释）。
VideoFormat? _formatHintOf(String url, bool isLive) {
  final path = effectivePathOf(url);
  if (path.endsWith('.m3u8')) return VideoFormat.hls;
  if (path.endsWith('.mpd')) return VideoFormat.dash;
  if (path.endsWith('.ss')) return VideoFormat.ss;
  final explicitVideo = path.endsWith('.ts') ||
      path.endsWith('.flv') ||
      path.endsWith('.mp4');
  if (isLive && !explicitVideo) return VideoFormat.hls;
  return null;
}

/// Exo 错误分类（D5，docs/player/HARMONY-EXO-COMPAT-DESIGN.md §4.1）：驱动
/// formatRetry 跳过与诊断 cls token。签名取自鸿蒙 4.2 真机日志实锤：
/// - codec：MediaCodecVideoRenderer 初始化/运行失败（media3 错误消息内嵌
///   `format_supported=` 能力诊断串），重试同管线无意义；
/// - source：拉流/容器问题（Source error），保留容器对立格式重试语义；
/// - unknown：其余维持现状。
enum ExoErrorClass { codec, source, unknown }

ExoErrorClass classifyExoError(String text) {
  final t = text.toLowerCase();
  if (t.contains('mediacodecvideorenderer') ||
      t.contains('format_supported=')) {
    return ExoErrorClass.codec;
  }
  if (t.contains('source error')) {
    return ExoErrorClass.source;
  }
  return ExoErrorClass.unknown;
}

/// Exo 实际视频解码器信息（E1，docs/player/EXO-DECODER-MODE-DESIGN.md §4）
class DecoderInfo {
  const DecoderInfo(this.name, this.isSoftware);

  /// MediaCodec decoder 名（如 `OMX.hisi.video.decoder.avc` 硬解 /
  /// `c2.android.avc.decoder` 系统软解）
  final String name;
  final bool isSoftware;
}

/// 解码器名硬/软分类（§4）：media3 低版本 API 的 hardwareAccelerated 靠名称
/// 推断，此处保守同向——已知软解命名归软解，其余默认硬解。
/// 规则：`c2.android*`（AOSP c2 软解）、`OMX.google*`（AOMP 软解）、
/// `*.sw` / `.sw.`（vendor c2 软解变体，如 c2.qti.avc.decoder.sw）、
/// `*ffmpeg*`（Fork 的 Ffmpeg 扩展渲染器上报名，E2 首帧通道，非 MediaCodec）。
bool isSoftwareDecoderName(String name) {
  final n = name.toLowerCase();
  return n.startsWith('c2.android') ||
      n.startsWith('omx.google') ||
      n.contains('ffmpeg') ||
      n.endsWith('.sw') ||
      n.contains('.sw.');
}
