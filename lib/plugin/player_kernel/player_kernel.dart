import 'dart:async' show StreamSubscription, Timer, unawaited;
import 'dart:io' show Platform;
import 'dart:math' show min;
import 'dart:ui' as ui;

import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/models/common/super_resolution_type.dart';
import 'package:ds_player/models/video/play/url.dart' show Volume;
import 'package:ds_player/models/danmaku/danmaku_model.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/plugin/player_kernel/kernel_capabilities.dart';
import 'package:ds_player/services/diag/detail_trace.dart'
    show DetailTrace;
import 'package:ds_player/services/diag/play_diag.dart';
import 'package:ds_player/services/subtitle/sub_entry.dart';
import 'package:ds_player/utils/duration_utils.dart';
import 'package:ds_player/utils/image_save.dart' show saveImageBytes;

export 'package:ds_player/plugin/player_kernel/kernel_capabilities.dart';
import 'package:ds_player/plugin/player_kernel/models/data_source.dart';
import 'package:ds_player/plugin/player_kernel/models/data_status.dart';
import 'package:ds_player/plugin/player_kernel/models/double_tap_type.dart';
import 'package:ds_player/plugin/player_kernel/models/duration.dart';
import 'package:ds_player/plugin/player_kernel/models/fullscreen_mode.dart';
import 'package:ds_player/plugin/player_kernel/models/long_press_boost.dart';
import 'package:ds_player/plugin/player_kernel/models/play_repeat.dart';
import 'package:ds_player/plugin/player_kernel/models/play_status.dart';
import 'package:ds_player/plugin/player_kernel/models/video_fit_type.dart';
import 'package:ds_player/plugin/player_kernel/utils/fullscreen.dart';
import 'package:ds_player/services/player/audio_session.dart' show audioSessionHandler;
import 'package:ds_player/utils/extension/num_ext.dart';
import 'package:ds_player/utils/feed_back.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter/services.dart'
    show DeviceOrientation, HapticFeedback;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart'
    show SmartDialog;
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:native_device_orientation/native_device_orientation.dart';
import 'package:screen_brightness_platform_interface/screen_brightness_platform_interface.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';

/// 播放器内核抽象基类：承载 UI 状态/控制条/全屏/手势/音量亮度等**平台层**逻辑，
/// 解码与播放流由子类实现（MpvKernel=media_kit/mpv，ExoKernel=ExoPlayer）。
abstract class PlayerKernel extends GetxController {
  // ===== 供子类使用的监听集合 =====
  final Set<ValueChanged<Duration>> positionListeners = {};
  final Set<ValueChanged<PlayerStatus>> statusListeners = {};

  void addPositionListener(ValueChanged<Duration> listener) {
    positionListeners.add(listener);
  }

  void removePositionListener(ValueChanged<Duration> listener) {
    positionListeners.remove(listener);
  }

  void addStatusLister(ValueChanged<PlayerStatus> listener) {
    statusListeners.add(listener);
  }

  void removeStatusLister(ValueChanged<PlayerStatus> listener) {
    statusListeners.remove(listener);
  }

  // ===== 内核抽象（子类实现） =====

  /// 长按计时取消（各内核自持计时器）
  void cancelLongPressTimer() {}

  /// 首帧时间戳（HARMONY-DIAG-DESIGN §5.4 钩子）：子类在首个可靠出画信号
  /// （Exo=尺寸事件首次非零；mpv=videoParams 首次非零）调 [notifyFirstFrame]，
  /// setDataSource 入口由子类重置。PlayDiag first.frame 埋点与 P3 首帧
  /// watchdog 共用此信号，宿主层经 firstFrameAt 读取，禁 is/as 具体内核
  DateTime? firstFrameAt;

  void notifyFirstFrame() {
    if (firstFrameAt != null) return;
    firstFrameAt = DateTime.now();
    final start = PlayDiag.currentStart;
    PlayDiag.event(
        'first.frame',
        start == null
            ? ''
            : 'latency=${firstFrameAt!.difference(start).inMilliseconds}ms');
  }

  /// 加载数据源（各内核实现）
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
  });

  DataSource get dataSource;

  Future<void> play({bool repeat = false, bool hideControls = true});
  Future<void> pause({bool notify = true, bool isInterrupt = false});
  Future<void> seekTo(Duration position, {bool isSeek = true});
  Future<void> setPlaybackSpeed(double speed);
  Future<void> kernelSetVolume(double volume);
  /// 播放/暂停切换；已播完则重播
  Future<void> replayOrToggle();

  /// 宿主页退出时释放播放计数：归零即销毁内核实例（停掉后台播放、
  /// 释放解码器）。各内核引用计数独立，宿主页禁止 is/as 具体内核，
  /// 统一经本方法释放
  void releasePlayCount();

  bool get isCompleted;
  int get positionInMilliseconds;

  /// 字幕样式刷新（mpv 内核使用）
  void updateSubtitleStyle() {}

  // ===== 截图（三内核统一入口，2026-10-09）=====

  /// 截图预览弹窗防重复标记（函数体守卫覆盖三通道）
  bool _screenshotShowing = false;

  /// 截图入口（控制层截图钮）：捕获 → 预览弹窗 → 点击/OK 落盘
  Future<void> takeScreenshot() async {
    if (_screenshotShowing) return;
    _screenshotShowing = true;
    SmartDialog.showToast('截图中');
    final image = await captureVideoFrame();
    if (image == null) {
      SmartDialog.showToast('截图失败');
      _screenshotShowing = false;
      return;
    }
    await showScreenshotPreview(image);
  }

  /// 帧捕获（三子类 override）：MPV = media_kit 原生截图；Exo/IJK =
  /// MediaMetadataRetriever 按当前 URL+位置抽帧（services/media/shot_service.dart）
  /// ——RepaintBoundary.toImage 对外部纹理不可靠（video_player/IJK 桥
  /// 均是 Texture，实机「截图中」后无下文，MIUI 实锤）。公开命名——
  /// Dart 私有跨库不可 override
  Future<ui.Image?> captureVideoFrame() async => null;

  /// 截图预览弹窗（MPV 原版上提三内核共用）：右缘缩略图，点击/OK 保存
  Future<void> showScreenshotPreview(ui.Image image) async {
    SmartDialog.showToast('点击弹窗保存截图');
    final time = DurationUtils.formatDuration(positionInMilliseconds / 1000)
        .replaceAll(':', '-');
    await showDialog(
      context: Get.context!,
      // TV：OK 保存（autofocus 直达；点按原样，2026-10-07 焦点二期）
      builder: (context) => DsFocusable(
        autofocus: true,
        showBadge: false,
        borderRadius: 10,
        onActivate: () => _saveScreenshot(image, time),
        child: GestureDetector(
          onTap: () => _saveScreenshot(image, time),
          child: Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.only(right: 12),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: min(MediaQuery.widthOf(context) / 3, 350),
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(
                      width: 5,
                      color: ColorScheme.of(context).surface,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(5),
                    child: RawImage(image: image),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ).whenComplete(() {
      image.dispose();
      _screenshotShowing = false; // 弹窗关闭复位守卫
    });
  }

  /// 预览弹窗的保存动作（点按/OK 共用）：转 PNG 落盘后关弹窗
  Future<void> _saveScreenshot(
      ui.Image image, String time) async {
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    if (bytes != null) {
      await saveImageBytes(
        bytes: bytes.buffer.asUint8List(),
        fileName: 'screenshot_$time',
      );
    } else {
      SmartDialog.showToast('保存失败');
    }
    Get.back();
  }

  /// 外挂字幕挂载（docs/player/SUBTITLE-DESIGN.md §4.3）：内核按能力分流
  /// 实现——mpv 子类 sub-add 归一后本地缓存路径；Exo/IJK 走自绘 Overlay
  /// 管线（字幕状态在宿主 ExternalSubController），基类默认 no-op 即无需
  /// 内核动作。null = 关闭外挂（mpv 内嵌轨回 auto）
  Future<void> loadExternalSubtitle(SubEntry? sub) async {}

  /// 当前内核内嵌字幕轨列表（无内嵌轨能力的内核返回 const []；
  /// mpv 从 state.tracks.subtitle 映射并排除已注入的外挂轨）
  List<SubEntry> get embeddedSubtitles => const [];

  /// 选择内嵌字幕轨（轨道面板；仅 mpv 有内嵌轨可枚举，基类默认 no-op）。
  /// 与外挂互斥由宿主编排（选内嵌前先关外挂）
  Future<void> selectEmbeddedSubtitle(SubEntry sub) async {}

  /// 内嵌字幕 cue 直通（fork D5，docs/player/EXO-EMBEDDED-SUBTITLE-DESIGN.md
  /// §四）：Exo 通道上报的文本行（已原生节流，空列表=清屏）；宿主起播时
  /// 统一接线到 [ExternalSubController.pushEmbeddedCue]（全内核都赋值，
  /// 仅 Exo 原生链会调用——MPV/IJK 挂着不触发，零开销）
  void Function(List<String> texts)? embeddedCueSink;

  // ===== 数据状态（子类填充） =====
  Rx<DataStatus> get dataStatus;
  RxInt get position;
  RxInt get buffered;
  RxInt get duration;
  int get durationInMilliseconds;
  RxBool get isBuffering;
  MpvPlayerStatus get playerStatus;
  RxBool get onlyPlayAudio;

  /// 纯音频流判定（双内核实现：起播 2s 无视频尺寸即真，music 源封面
  /// 显示与音乐播放器 P1 兜底接管共用此信号）
  RxBool get isAudioTrack;

  /// 弹幕控制器与开关（T4 弹幕 P3 接入点）
  DanmakuController<DanmakuExtra>? danmakuController;
  late final RxBool enableShowDanmaku = Pref.enableShowDanmaku.obs;
  late final RxDouble danmakuOpacity = Pref.danmakuOpacity.obs;

  // ===== UI/平台状态（基类实现，与内核无关） =====
  late double lastPlaybackSpeed = 1.0;
  double get playbackSpeed;
  late final RxDouble _longPressSpeed = Pref.longPressSpeedDefault.obs;
  double get longPressSpeed => _longPressSpeed.value;
  late List<double> speedList = Pref.speedList;
  late bool enableAutoLongPressSpeed = Pref.enableAutoLongPressSpeed;

  final RxDouble volume = RxDouble(
    PlatformUtils.isDesktop ? Pref.desktopVolume : 1.0,
  );
  final setSystemBrightness = Pref.setSystemBrightness;
  final RxDouble brightness = (-1.0).obs;
  final RxBool showControls = false.obs;
  final RxBool showBrightnessStatus = false.obs;
  final RxBool showVolumeStatus = false.obs;
  final RxBool longPressStatus = false.obs;
  final RxBool controlsLock = false.obs;
  final RxBool isFullScreen = false.obs;
  final RxBool isSeeking = false.obs;
  Duration? seekToPos;
  bool hasToasted = false;
  final RxBool isVertical = false.obs;

  /// 全屏画面旋转（quarterTurns 0-3，2026-10-17 用户需求「全屏旋转按钮」）：
  /// 视图层消费（buildScaledVideoBox / MPV FittedBox 的 RotatedBox）；
  /// **退出全屏自动复位**（用户拍板：全屏内的临时观看姿态，不跨全屏、
  /// 不持久化；切内核 = 新实例天然归零）
  final RxInt videoRotation = 0.obs;

  void cycleVideoRotation() {
    videoRotation.value = (videoRotation.value + 1) % 4;
  }

  Worker? _rotationResetWorker;

  PlayerKernel() {
    // 退出全屏复位旋转 + 长按加压（ever 覆盖三内核全部 isFullScreen=false
    // 写点；实例是 getInstance 手动 new、非 Get.put，不能用 onInit 钩子）。
    // 长按加压必须在这里兜底：按住屏幕时退全屏/系统手势打断，手势层随
    // 路由销毁收不到 onLongPressEnd，不复位就永久停在 3x。
    _rotationResetWorker = ever<bool>(isFullScreen, (fs) {
      if (!fs) {
        videoRotation.value = 0;
        unawaited(cancelLongPressBoost());
      }
      // 3.0.7：重力翻转监听挂 isFullScreen 统一收口——三内核视图层
      // _enterFullScreen 推路由直接置 isFullScreen=true、不走
      // triggerFullScreen（3.0.6 挂 triggerFullScreen 对正常全屏
      // 路径无效，审计定罪）；ever 覆盖全部写点：视图进/退全屏、
      // 切内核 resume 回填、triggerFullScreen 兜底路径。
      if (fs) {
        initOrientationListener();
      } else {
        _stopOrientationListener();
      }
    });
  }

  @override
  void onClose() {
    _rotationResetWorker?.dispose();
    // 内核销毁：清加压状态（此时写速度无意义，播放器即将释放）
    resetLongPressBoostState();
    super.onClose();
  }

  /// 当前视频分辨率标签（1080P 等，控制栏左上显示；空=未知）
  final RxString resolutionLabel = ''.obs;

  /// 换源信号：内核更换 video controller 实例时 ++（Exo 换集是销毁重建），
  /// 视图层订阅它重建 VideoPlayer，否则全屏页（无流驱动的 StatelessWidget）换集后黑屏
  final RxInt vcEpoch = 0.obs;
  bool isLive = false;

  /// 控制栏自动隐藏时长（2026-09-12 暴露到设置页）：getter 实时读设置，
  /// 开关切换即时生效（late final 会钉死在实例创建时刻，要重进播放页）。
  /// TV 式形态（TV/桌面）延至 8s（遥控/键盘反应节奏，docs/ui/
  /// TV-FOCUS-NAV-DESIGN.md §六）
  Duration get showControlDuration {
    if (Pref.enableLongShowControl) return const Duration(seconds: 30);
    if (PlatformUtils.tvLike) return const Duration(seconds: 8);
    return const Duration(seconds: 3);
  }
  late final fastForBackwardDuration = Duration(
    seconds: Pref.fastForBackwardDuration,
  );

  final RxBool mountSeekBackwardButton = false.obs;
  final RxBool mountSeekForwardButton = false.obs;

  late final enableQuickDouble = Pref.enableQuickDouble;
  late final fullScreenGestureReverse = Pref.fullScreenGestureReverse;
  late final enableSlideVolumeBrightness = Pref.enableSlideVolumeBrightness;
  late final enableSlideFS = Pref.enableSlideFS;
  late final bool autoEnterFullScreen = Pref.autoEnterFullScreen;
  late final bool autoExitFullscreen = Pref.autoExitFullscreen;
  late final bool enableVerticalExpand = Pref.enableVerticalExpand;
  late final bool tempPlayerConf = Pref.tempPlayerConf;
  late final keyboardControl = Pref.keyboardControl;
  late final showFSActionItem = Pref.showFSActionItem;
  late final showFsLockBtn = Pref.showFsLockBtn;
  late final showFsScreenshotBtn = Pref.showFsScreenshotBtn;
  late final enableShrinkVideoSize = Pref.enableShrinkVideoSize;
  late final darkVideoPage = Pref.darkVideoPage;
  late final RxBool continuePlayInBackground =
      Pref.continuePlayInBackground.obs;

  // 播放顺序
  late PlayRepeat playRepeat = Pref.playRepeat;

  // 画面比例（2026-10-17 根修）：唯一事实源 = 用户选择（持久化
  // Pref.cacheVideoFit），跨内核经持久化天然一致。旧「fill+竖屏→contain
  // 保护」特例已删——三内核触发时机不一致（Exo 尺寸就绪即降级 /
  // MPV _initializePlayer 时 isVertical 未就绪 / IJK 判定式写反），表现
  // 为「同一设置切内核后比例横跳」（用户实锤：Exo 设拉伸 → 切 MPV·IJK
  // 拉伸 → 切回 Exo 变自动）；且它会静默推翻用户显式选择。用户选什么就
  // 什么，不再有隐式改写。
  late final Rx<VideoFitType> videoFit =
      Rx(VideoFitType.values[Pref.cacheVideoFit]);

  void toggleVideoFit(VideoFitType value) {
    videoFit.value = value;
    GStorage.video.put(VideoBoxKey.cacheVideoFit, value.index);
  }

  late final isRelative = Pref.useRelativeSlide;
  late final offset = isRelative
      ? Pref.sliderDuration / 100
      : Pref.sliderDuration * 1000;
  num get sliderScale =>
      isRelative ? durationInMilliseconds * offset : offset;

  // ===== 桌面 PiP（基类通用，窗口级） =====
  bool isDesktopPip = false;
  late Rect _lastWindowBounds;
  late final showWindowTitleBar = Pref.showWindowTitleBar;
  late final RxBool isAlwaysOnTop = false.obs;

  bool get isPipMode => PlatformUtils.isDesktop && isDesktopPip;

  Future<void> setAlwaysOnTop(bool value) {
    isAlwaysOnTop.value = value;
    return windowManager.setAlwaysOnTop(value);
  }

  Future<void> exitDesktopPip() {
    isDesktopPip = false;
    return Future.wait([
      if (showWindowTitleBar)
        windowManager.setTitleBarStyle(TitleBarStyle.normal),
      windowManager.setMinimumSize(const Size(400, 700)),
      windowManager.setBounds(_lastWindowBounds),
      setAlwaysOnTop(false),
      windowManager.setAspectRatio(0),
    ]);
  }

  Future<void> enterDesktopPip() async {
    if (isFullScreen.value) return;
    isDesktopPip = true;
    _lastWindowBounds = await windowManager.getBounds();
    if (showWindowTitleBar) {
      windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    }
    final Size size;
    final ratio = videoAspect;
    if (ratio == null || ratio == 0) {
      size = const Size(280.0, 158.0);
      await windowManager.setMinimumSize(size);
      setAlwaysOnTop(true);
      windowManager.setSize(size);
    } else if (ratio < 1) {
      size = Size(280.0 / ratio, 280.0);
      await windowManager.setMinimumSize(size);
      setAlwaysOnTop(true);
      windowManager
        ..setSize(size)
        ..setAspectRatio(ratio);
    } else {
      size = Size(280.0 * ratio, 280.0 / ratio);
      await windowManager.setMinimumSize(size);
      setAlwaysOnTop(true);
      windowManager
        ..setSize(size)
        ..setAspectRatio(ratio);
    }
  }

  void toggleDesktopPip() {
    if (isDesktopPip) {
      exitDesktopPip();
    } else {
      enterDesktopPip();
    }
  }

  /// 当前视频宽高比（子类提供；null 表示未知）
  double? get videoAspect;

  // ===== 方向与全屏 =====
  DeviceOrientation? _orientation;
  late final checkIsAutoRotate = Platform.isAndroid && mode != .gravity;
  StreamSubscription<OrientationParams>? _orientationListener;
  double screenRatio = 0.0;
  bool isManualFS = true;
  late final FullScreenMode mode = Pref.fullScreenMode;
  late final horizontalScreen = Pref.horizontalScreen;
  late final removeSafeArea = Pref.removeSafeArea;

  void _stopOrientationListener() {
    _orientationListener?.cancel();
    _orientationListener = null;
  }

  void _onOrientationChanged(OrientationParams param) {
    // TV/横屏形态恒横屏：重力方向机不介入（会锁竖转走整个 TV 布局）
    if (isLandscapeUiForm) return;
    // 切内核后旧实例监听可能残留（refcount 提前 return 跳过 dispose）：
    // 非现任内核一律不处理，防死实例冲掉现任的方向/系统栏
    final current = PlayerKernel.currentKernel;
    if (current != null && current != this) return;
    _orientation = param.orientation;
    // 取证：全屏重力翻转是否到达（3.0.6 起监听只在全屏期注册）
    DetailTrace.line('orient',
        'event=${param.orientation} fs=${isFullScreen.value} '
        'vertical=${isVertical.value} autoRotate=${param.isAutoRotate}');
    if (Platform.isIOS && !visible) return;
    final orientation = param.orientation;
    final fs = isFullScreen.value;
    if (checkIsAutoRotate &&
        param.isAutoRotate != true &&
        (!fs ||
            isVertical.value ||
            orientation == DeviceOrientation.portraitUp ||
            orientation == DeviceOrientation.portraitDown)) {
      return;
    }
    switch (orientation) {
      case DeviceOrientation.portraitUp:
        if (!isVertical.value && controlsLock.value) return;
        if (!horizontalScreen && !isVertical.value && fs) {
          if (!isManualFS) {
            triggerFullScreen(status: false, orientation: orientation);
          }
        } else if (fs || !horizontalScreen) {
          portraitUpMode();
        }
        // 平板非全屏不锁竖直：竖持瞬间被 portraitUpMode 锁死后，转横
        // 回来无人解锁（非全屏态重力事件不锁方向）
      case DeviceOrientation.portraitDown:
        if (!horizontalScreen || !fs) return;
        if (!isVertical.value && controlsLock.value) return;
        portraitDownMode();
      case DeviceOrientation.landscapeLeft:
        // 竖屏视频全屏不跟横翻（3.0.6：监听只在全屏期注册，竖屏内容
        // 物理横持也不锁横屏，避开 2026-10-19「先横后竖」）
        if (isVertical.value) return;
        // 3.0.7 审计：none（不改变方向）/vertical（强制竖屏）两档
        // 不被重力横翻推翻；锁定控制栏时不翻边
        if (mode == FullScreenMode.none ||
            mode == FullScreenMode.vertical ||
            controlsLock.value) {
          return;
        }
        if (!fs) {
          // 非全屏只保留「横屏自动全屏」语义（非平板），绝不在非全屏态
          // 直接锁横屏——平板横持退出全屏会被系统自动旋转钉死横屏
          if (!horizontalScreen) {
            triggerFullScreen(orientation: orientation, isManualFS: false);
          }
          return;
        }
        landscapeLeftMode();
      case DeviceOrientation.landscapeRight:
        if (isVertical.value) return;
        if (mode == FullScreenMode.none ||
            mode == FullScreenMode.vertical ||
            controlsLock.value) {
          return;
        }
        if (!fs) {
          if (!horizontalScreen) {
            triggerFullScreen(orientation: orientation, isManualFS: false);
          }
          return;
        }
        landscapeRightMode();
    }
  }

  void initOrientationListener() {
    if (PlatformUtils.isMobile) {
      // 防重复订阅：进全屏/切内核重入时先退订旧监听
      _stopOrientationListener();
      _orientationListener = NativeDeviceOrientationPlatform.instance
          .onOrientationChanged(
            checkIsAutoRotate: checkIsAutoRotate,
            angleDegrees: Platform.isAndroid ? Pref.angleDegrees : null,
          )
          .listen(_onOrientationChanged);
    }
  }

  Future<void>? changeOrientation({
    required bool isVertical,
    DeviceOrientation? orientation,
  }) {
    // TV/横屏形态恒横屏：竖屏内容 letterbox 播放，方向机不锁竖——锁竖
    // 会把整个 TV 布局转竖（tv34 实锤「点书架变竖屏」）；方向统一由
    // applyUiFormOrientation 的双横锁管理
    if (isLandscapeUiForm) return null;
    if (orientation == null &&
        (mode == FullScreenMode.none || mode == FullScreenMode.gravity)) {
      return null;
    }
    if (orientation == null &&
        (mode == FullScreenMode.vertical ||
            (mode == FullScreenMode.auto && isVertical) ||
            (mode == FullScreenMode.ratio &&
                (isVertical || screenRatio < kScreenRatio)))) {
      return portraitUpMode();
    } else {
      if (Platform.isAndroid) {
        if ((orientation ?? _orientation) == .landscapeRight) {
          return landscapeRightMode();
        } else {
          return landscapeLeftMode();
        }
      } else {
        if (orientation == .landscapeLeft) {
          return landscapeLeftMode();
        } else {
          return landscapeRightMode();
        }
      }
    }
  }

  bool _fsProcessing = false;

  Future<void> triggerFullScreen({
    bool status = true,
    bool inAppFullScreen = false,
    DeviceOrientation? orientation,
    bool isManualFS = true,
  }) async {
    if (isDesktopPip) return;
    if (isFullScreen.value == status) return;
    if (_fsProcessing) return;
    _fsProcessing = true;
    this.isManualFS = isManualFS;
    if (kDebugMode) {
      debugPrint(
          '[fs] trigger status=$status isVertical=${isVertical.value} '
          'mode=$mode orientation=$orientation');
    }
    try {
      if (status) {
        if (PlatformUtils.isMobile) {
          // 进屏前快照方向集，退出按快照恢复（防平板退全屏被 fullMode
          // 钉横屏，见 fullscreen.dart snapshotOrientationForFs 注释）
          snapshotOrientationForFs();
          hideSystemBar();
          await changeOrientation(
            isVertical: isVertical.value,
            orientation: orientation,
          );
          // 重力翻转监听由构造函数 ever(isFullScreen) 统一收口
          // （3.0.7；此处 isFullScreen 在 finally 置位后自动注册）
        } else {
          await enterDesktopFullScreen(inAppFullScreen: inAppFullScreen);
        }
      } else {
        if (PlatformUtils.isMobile) {
          if (!removeSafeArea) {
            showSystemBar();
          }
          if (orientation == null && mode == FullScreenMode.none) {
            return;
          }
          await restoreOrientationAfterFs();
        } else {
          await exitDesktopFullScreen();
        }
      }
    } finally {
      isFullScreen.value = status;
      updateSubtitleStyle();
      _fsProcessing = false;
    }
  }

  Future<void>? resetScreenRotation() {
    // TV/横屏形态：回到壳的双横锁基准——锁竖会把整个 TV 布局转竖
    // （tv34 实锤：播放器 dispose 回首页即变竖屏）
    if (isLandscapeUiForm) {
      return landscapeMode();
    }
    if (horizontalScreen) {
      return fullMode();
    } else {
      return portraitUpMode();
    }
  }

  bool _isCloseAll = false;
  bool get isCloseAll => _isCloseAll;

  void onCloseAll() {
    _isCloseAll = true;
    if (PlatformUtils.isDesktop) exitDesktopFullScreen();
    dispose();
    Get.until((route) => route.isFirst);
  }

  // ===== 控制条显隐 =====
  Timer? _timer;

  set controls(bool visible) {
    showControls.value = visible;
    _timer?.cancel();
    if (visible) {
      hideTaskControls();
    }
  }

  bool tripling = false;

  /// 控制栏常显（刷剧模式专用，2026-10-18 真机反馈）：true 时
  /// [hideTaskControls] 不设定时器——控制栏只在用户点 chrome 的收起按钮时
  /// 隐藏，不自动隐藏（红果式连刷：控制栏常驻，避免「要滑切集先等 3s」和
  /// 「看着看着控件突然消失」）。默认 false = 标准形态逐帧不变；
  /// 只由刷剧 chrome 挂载期置位、卸载即复位，不持久化、不跨会话
  bool pinControls = false;

  void hideTaskControls() {
    _timer?.cancel();
    // 刷剧模式：控制栏常显，不排自动隐藏定时器
    if (pinControls) return;
    _timer = Timer(showControlDuration, () {
      if (!isSeeking.value && !tripling) {
        controls = false;
      }
      _timer = null;
    });
  }

  void onSeekEnd() {
    if (seekToPos != null) {
      feedBack();
    }
    hasToasted = false;
    isSeeking.value = false;
    hideTaskControls();
  }

  /// 关闭控制栏
  void onLockControl(bool val) {
    feedBack();
    controlsLock.value = val;
    if (!val && showControls.value) {
      showControls.refresh();
    }
    controls = !val;
  }

  // ===== 音量/亮度 =====
  final RxBool volumeIndicator = false.obs;
  Timer? volumeTimer;
  Timer? brightnessTimer;
  bool volumeInterceptEventStream = false;

  double get maxVolume => PlatformUtils.isDesktop ? Pref.maxVolume : 1.0;

  Future<void> setVolume(double volume, {bool showIndicator = true}) async {
    if (this.volume.value != volume) {
      this.volume.value = volume;
      try {
        if (PlatformUtils.isDesktop) {
          await kernelSetVolume(volume);
        } else {
          FlutterVolumeController.updateShowSystemUI(false);
          await FlutterVolumeController.setVolume(volume);
        }
      } catch (err) {
        if (kDebugMode) debugPrint(err.toString());
      }
    }
    if (showIndicator) {
      volumeIndicator.value = true;
    }
    volumeInterceptEventStream = true;
    volumeTimer?.cancel();
    volumeTimer = Timer(const Duration(milliseconds: 200), () {
      volumeIndicator.value = false;
      volumeInterceptEventStream = false;
      if (PlatformUtils.isDesktop) {
        GStorage.setting
            .put(SettingBoxKey.desktopVolume, volume.toPrecision(3));
      }
    });
  }

  Future<void> setBrightness(double value) async {
    try {
      if (setSystemBrightness) {
        await ScreenBrightnessPlatform.instance.setSystemScreenBrightness(
          value,
        );
      } else {
        await ScreenBrightnessPlatform.instance.setApplicationScreenBrightness(
          value,
        );
      }
    } catch (_) {}
  }

  // ===== 长按倍速 =====

  /// 长按加压状态机（快照/配对/重复事件防抖，纯逻辑见该类的注释）
  final LongPressBoost _longPressBoost = LongPressBoost();

  /// 倍速操作串行队列：加压/恢复排队执行，杜绝「恢复先落地、加压的
  /// _playbackSpeed 赋值后到」把 UI 与内核实际速率写反（长按后快速松手
  /// 再按 = 两次调用重叠，实测可复现）。
  Future<void> _speedOpQueue = Future<void>.value();

  Future<void> _enqueueSpeedOp(Future<void> Function() op) {
    final next = _speedOpQueue
        .then((_) => op())
        .catchError((Object _) {}); // 平台侧异常不外溢（调用点均 fire-and-forget）
    _speedOpQueue = next;
    return next;
  }

  /// 换内核快照/换集重建要带的「用户选择的速度」：临时加压中取加压前基准，
  /// 否则会把临时的 3x 当成用户设置带进新会话（切内核后永久 3x 实锤通道）。
  double get basePlaybackSpeed => _longPressBoost.boosting
      ? (_longPressBoost.baseSpeed ?? lastPlaybackSpeed)
      : playbackSpeed;

  /// 加压/恢复（2026-10-17 偶发「松手仍卡 3 倍速」根修）：
  /// - 恢复只认 [LongPressBoost] 里加压前的快照，不再读 [lastPlaybackSpeed]
  ///   （后者每次 setPlaybackSpeed 都会被覆盖，异步乱序时会把 3.0 写回）；
  /// - **只有「开始加压」受 controlsLock 拦截**——松手必须无条件执行，
  ///   否则锁定控制层/电视标记变化会让加压永久残留；
  /// - 两次调用都进串行队列，落盘顺序与事件顺序一致。
  Future<void> setLongPressStatus(bool val) async {
    if (isLive) return;
    if (val) {
      if (controlsLock.value) return;
      final target = _longPressBoost.press(
        currentSpeed: playbackSpeed,
        isPlaying: playerStatus.isPlaying,
        autoDouble: enableAutoLongPressSpeed,
        longPressSpeed: longPressSpeed,
      );
      if (target == null) return; // 已加压/未播放：幂等
      longPressStatus.value = true;
      HapticFeedback.lightImpact();
      await _enqueueSpeedOp(() async {
        // 排队期间已松手：由松手侧负责复位，这里不再动速度
        if (!_longPressBoost.boosting) return;
        await setPlaybackSpeed(target);
      });
    } else {
      final wasBoosting = longPressStatus.value || _longPressBoost.boosting;
      // 只认加压前快照；快照异常缺失（旧版本残留态）时退回默认速，
      // 绝不能用 lastPlaybackSpeed（它可能正是加压后的 3.0）
      final restore = _longPressBoost.release();
      if (restore == null && !wasBoosting) return;
      longPressStatus.value = false;
      await _enqueueSpeedOp(
        () => setPlaybackSpeed(restore ?? Pref.playSpeedDefault),
      );
    }
  }

  /// 事件丢失兜底（2026-10-17）：全屏长按后手势被拦截/组件销毁/换集时，
  /// Flutter 的 LongPressGestureRecognizer 在**已 accepted 后**被 reject
  /// 只调 `_reset()`，既不发 onLongPressEnd 也不发 onLongPressCancel
  /// （gestures/long_press.dart 实锤）——加压状态就再也不会被复位。
  /// 退全屏/换源/新触摸等确定性时机统一调本方法复位。
  Future<void> cancelLongPressBoost() async {
    if (!_longPressBoost.boosting && !longPressStatus.value) {
      _longPressBoost.reset();
      return;
    }
    await setLongPressStatus(false);
  }

  /// 媒体重建/内核销毁前同步清状态（不写速度：新会话按宿主传入的基准速度
  /// 初始化）——残留 true 会让新片/新内核直接继承 3x
  void resetLongPressBoostState() {
    _longPressBoost.reset();
    longPressStatus.value = false;
  }

  bool get isCompletedNow => isCompleted;

  // ===== 双击/快进快退 =====
  Future<void> onDoubleTapCenter() async {
    if (!isLive && isCompleted) {
      await seekTo(Duration.zero, isSeek: false);
      await play();
    } else {
      await replayOrToggle();
    }
  }

  void onDoubleTapSeekBackward() {
    mountSeekBackwardButton.value = true;
  }

  void onDoubleTapSeekForward() {
    mountSeekForwardButton.value = true;
  }

  void onForward(Duration duration) {
    onForwardBackward(
      Duration(seconds: position.value) + duration,
    );
  }

  void onBackward(Duration duration) {
    onForwardBackward(
      Duration(seconds: position.value) - duration,
    );
  }

  void onForwardBackward(Duration duration) {
    seekTo(
      duration.clamp(
          Duration.zero, Duration(seconds: this.duration.value)),
      isSeek: false,
    ).whenComplete(play);
  }

  void doubleTapFuc(DoubleTapType type) {
    if (!enableQuickDouble) {
      onDoubleTapCenter();
      return;
    }
    switch (type) {
      case DoubleTapType.left:
        onDoubleTapSeekBackward();
        break;
      case DoubleTapType.center:
        onDoubleTapCenter();
        break;
      case DoubleTapType.right:
        onDoubleTapSeekForward();
        break;
    }
  }

  // ===== 通用开关 =====
  void setPlayRepeat(PlayRepeat type) {
    playRepeat = type;
    if (!tempPlayerConf) {
      GStorage.video.put(VideoBoxKey.playRepeat, type.index);
    }
  }

  void setContinuePlayInBackground() {
    continuePlayInBackground.toggle();
    if (!tempPlayerConf) {
      GStorage.setting.put(
        SettingBoxKey.continuePlayInBackground,
        continuePlayInBackground.value,
      );
    }
  }

  // ===== 通用生命周期 =====
  bool visible = true;

  void kernelCommonInit() {
    initOrientationListener();
  }

  void kernelCommonDispose() {
    _stopOrientationListener();
    // 长按加压状态随会话清零：残留 true 会让下一片/下一内核直接继承 3x
    //（2026-10-17 偶发「松手仍 3 倍速」兜底，见 resetLongPressBoostState）
    resetLongPressBoostState();
    if (playerStatus.isPlaying) {
      WakelockPlus.disable();
    }
    if (PlatformUtils.isDesktop && isAlwaysOnTop.value) {
      windowManager.setAlwaysOnTop(false);
    }
    if (Platform.isAndroid && !setSystemBrightness) {
      try {
        ScreenBrightnessPlatform.instance
            .resetApplicationScreenBrightness();
      } catch (_) {}
    }
    danmakuController = null;
    _timer?.cancel();
    volumeTimer?.cancel();
    brightnessTimer?.cancel();
    setPlayCallBack(null);
    audioSessionHandler?.setActive(false);
  }

  /// 全屏路由进出过渡中（push 前置位、pop 续体收尾复位，内嵌视图维护）：
  /// 过渡期内宿主页返回键不再触发退出全屏/退宿主页——全屏 pop 动画 +
  /// 恢复续体完成前 isFullScreen 尚未复位，此时返回打到宿主 PopScope
  /// 会穿透 pop 详情页且无人再复位方向/系统栏
  bool fsRouteTransition = false;

  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (didPop) {
      if (playerStatus.isPlaying) {
        pause();
      }
      setPlayCallBack(null);
      if (Platform.isAndroid && !setSystemBrightness) {
        try {
          ScreenBrightnessPlatform.instance
              .resetApplicationScreenBrightness();
        } catch (_) {}
      }
      return;
    }
    if (controlsLock.value) {
      onLockControl(false);
      return;
    }
    if (isDesktopPip) {
      exitDesktopPip();
      return;
    }
    if (isFullScreen.value) {
      if (fsRouteTransition) return; // 全屏路由 pop 过渡中：吞掉穿透返回
      triggerFullScreen(status: false);
      return;
    }
    Get.back();
  }

  // ===== 静态回调与当前内核引用 =====
  static PlayerKernel? currentKernel;

  static void setPlayCallBack(PlayCallback? playCallBack) {
    _playCallBack = playCallBack;
  }

  static PlayCallback? _playCallBack;
  static Future<void>? playIfExists() => _playCallBack?.call();

  static PlayerStatus? getPlayerStatusIfExists() =>
      currentKernel?.playerStatus.value;

  static Future<void> pauseIfExists({
    bool notify = true,
    bool isInterrupt = false,
  }) async {
    if (currentKernel?.playerStatus.value.isPlaying ?? false) {
      await currentKernel?.pause(notify: notify, isInterrupt: isInterrupt);
    }
  }

  static Future<void> seekToIfExists(
    Duration position, {
    bool isSeek = true,
  }) async {
    await currentKernel?.seekTo(position, isSeek: isSeek);
  }

  static double? getVolumeIfExists() => currentKernel?.volume.value;

  static Future<void>? setVolumeIfExists(
    double volumeNew, {
    bool showIndicator = true,
  }) {
    return currentKernel?.setVolume(volumeNew, showIndicator: showIndicator);
  }

  /// 全屏入口（视图 build 时注入，DebugAutomation 的 fs action 走真实全屏路由；
  /// Exo/MPV 均实现，null 时调用方回退 triggerFullScreen）
  VoidCallback? onEnterFullScreenRequest;

  /// 刷剧模式进屏请求（与 [onEnterFullScreenRequest] 同族字段，不加状态机）：
  /// 内嵌视图 initState 注册「进全屏续体 + chrome=binge」，dispose 按
  /// identical 守卫清理；null = 内核视图未挂载（未起播），宿主走 pending
  VoidCallback? onEnterBingeRequest;

  /// 退出全屏请求（全屏路由页实例注入 pop 闭包，内嵌实例不设）：
  /// MPV 顶栏返回按钮与 UiAction player.exit_fullscreen 统一走它
  VoidCallback? onExitFullScreenRequest;

  /// 退全屏续体完成回调（一次性，2026-10-18 刷剧「全屏观看」用）：
  /// 三个视图在 `_fullscreenRouteOpen=false` / 方向 / 系统栏全部恢复**之后**
  /// 调用并自清。刷剧页要从「退刷剧」无缝接上「进标准全屏」，必须等这条
  /// 续体真的走完，否则新 push 会被 `_fullscreenRouteOpen` 守卫挡掉
  VoidCallback? onFullscreenExitCompleted;

  /// 宿主语义返回（非全屏顶栏返回按钮出口，2026-09-12 播放器机制统一）：
  /// 经 [attachCallbacks] 注入——详情页缺省 null 回退 Get.back()（pop
  /// 详情路由），电视页注入「销毁播放器 + 切回点播 tab」。新内核经基类
  /// 继承该机制。仅 registerEntries 实例可注入（注册表归宿主视图）
  VoidCallback? onHostBackRequest;

  /// 回调字段注入的显式生命周期方法（AUDIT §D5/M7：替代 build 期直写
  /// 字段，注入时机可审计）。registerEntries=false 的 PiP 覆盖页实例
  /// 不得调用——内核是单例，注册表归内嵌/全屏页实例所有，抢占会丢注册。
  /// 全屏入口/退出回调由两内核视图在 initState/dispose 注入并带
  /// identical 守卫（视图生命周期职责），不经此方法
  void attachCallbacks({VoidCallback? onHostBack}) {
    if (onHostBack != null) onHostBackRequest = onHostBack;
  }

  // ===== 内核能力位（子类按真实能力覆写，docs/player/CONTROL-BAR-UNIFY-DESIGN.md §3.1） =====
  KernelCapabilities get capabilities => const KernelCapabilities();

  /// 超分辨率状态（仅 capabilities.superResolution 的内核消费；
  /// 基类默认禁用，mpv 子类按片源类型回填记忆值）
  final Rx<SuperResolutionType> superResolutionType =
      SuperResolutionType.disable.obs;

  /// 切换超分 shader（默认 no-op；mpv 子类实现；无参 = 重应用当前选择）
  Future<void> setShader([SuperResolutionType? type]) async {}

  /// 画面翻转状态（仅 capabilities.flip 的内核消费；基类占位恒不翻转，
  /// 面板条目按能力位隐藏）
  final RxBool flipX = false.obs;
  final RxBool flipY = false.obs;

  /// 听视频开关应用（仅 capabilities.listenVideo 的内核消费；
  /// no-op 缺省——开关语义 = 音频轨切换，mpv 子类实现）
  Future<void> setOnlyPlayAudio(bool on) async {}
}

/// 分辨率直显：宽x高（竖屏视频自然呈现 1080x1920），未知返回空串
String resolutionTextOf(int width, int height) =>
    (width <= 0 || height <= 0) ? '' : '${width}x$height';

typedef PlayCallback = Future<void>? Function();
