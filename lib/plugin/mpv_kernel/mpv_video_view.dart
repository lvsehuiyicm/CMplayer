import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/models/t4/t4.dart' show T4Quality;
import 'package:ds_player/plugin/mpv_kernel/mpv_kernel.dart';
import 'package:ds_player/plugin/player_kernel/gesture/touch_gesture_layer.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/plugin/player_kernel/kernel_view_config.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/player_sheet_callbacks.dart'
    show PlayerSheetCallbacks;
import 'package:ds_player/plugin/player_kernel/utils/fullscreen.dart'
    show
        hideSystemBar,
        recoverSystemBarsToShellDefault,
        restoreOrientationAfterFs,
        showSystemBar,
        snapshotOrientationForFs;
import 'package:ds_player/plugin/player_kernel/widgets/delayed_show.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_control_layer.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_fullscreen_page.dart';
import 'package:ds_player/services/subtitle/external_sub_controller.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage_pref.dart' show Pref;
import 'dart:async' show unawaited;
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart'
    show SimpleVideo, SubtitleView;

/// MPV 内核播放视图（De-GPL B3，2026-10-19 自研）：视频 surface（media_kit
/// `Video`）+ mpv 字幕层（`SubtitleView`，sub-text 管线）+ 共享触摸手势层
/// + 共享控制层（KernelControlLayer——MPV 此前已用共享控制层，切换零 UI
/// 变化）。
///
/// 结构与 ExoVideoView（自研范式）同构，差异仅在视频控件段与其来源
/// （Rxn VideoController 实时读 + vcEpoch 换集重建）。
class MpvVideoView extends StatefulWidget {
  MpvVideoView({
    super.key,
    required this.kernel,
    required KernelViewConfig config,
    String? kernelLabel,
  }) : title = config.title,
       kernelLabel = kernelLabel ?? config.kernelLabel,
       fullScreen = config.onExitFullscreen != null,
       scene = config.scene,
       onPrevEpisode = config.onPrevEpisode,
       onNextEpisode = config.onNextEpisode,
       episodeLabel = config.episodeLabel,
       episodeIndex = config.episodeIndex,
       episodeTotal = config.episodeTotal,
       hasPrevEpisode = config.hasPrevEpisode,
       hasNextEpisode = config.hasNextEpisode,
       onShowEpisodes = config.onShowEpisodes,
       qualities = config.qualities,
       qualityIndex = config.qualityIndex,
       onQualityChanged = config.onQualityChanged,
       headSkip = config.headSkip,
       tailSkip = config.tailSkip,
       onEditSkip = config.onEditSkip,
       onRecordIntroSkip = config.onRecordIntroSkip,
       onRecordOutroSkip = config.onRecordOutroSkip,
       onClearIntroSkip = config.onClearIntroSkip,
       onClearOutroSkip = config.onClearOutroSkip,
       headSkipRx = config.headSkipRx,
       tailSkipRx = config.tailSkipRx,
       onSpeedChanged = config.onSpeedChanged,
       onEnterPip = config.onEnterPip,
       danmuWidget = config.danmuWidget,
       danmuWidgetBuilder = config.danmuWidgetBuilder,
       externalSub = config.externalSub,
       repeatIcon = config.repeatIcon,
       repeatLabel = config.repeatLabel,
       onCycleRepeat = config.onCycleRepeat,
       onSwipeEpisode = config.onSwipeEpisode,
       coverUrl = config.coverUrl,
       sheets = config.sheets,
       showParserButton = config.showParserButton,
       onParserTap = config.onParserTap,
       onKernelPick = config.onKernelPick,
       onExitFullscreen = config.onExitFullscreen,
       kernelHolder = config.kernelHolder,
       registerEntries = config.registerEntries,
       customChrome = config.customChrome,
       customChromeBuilder = config.customChromeBuilder;

  final MpvKernel kernel;
  final String title;

  /// 全屏模式（KernelFullscreenPage 实例为 true）
  final bool fullScreen;

  final PlayerScene scene;

  final VoidCallback? onPrevEpisode;
  final VoidCallback? onNextEpisode;

  /// 集数标签/进度 getter（2.1.24 中央控制：顶栏集数 + 中央集数条）
  final String? Function()? episodeLabel;
  final int? Function()? episodeIndex;
  final int? Function()? episodeTotal;

  /// 首/末集判定 getter（中央三联钮置灰）
  final bool Function()? hasPrevEpisode;
  final bool Function()? hasNextEpisode;

  final VoidCallback? onShowEpisodes;
  final List<T4Quality>? qualities;
  final int? Function()? qualityIndex;
  final ValueChanged<int>? onQualityChanged;
  final String? kernelLabel;
  final int headSkip;
  final int tailSkip;
  final VoidCallback? onEditSkip;

  /// 全屏「片头」「片尾」按钮回调（经 KernelControlLayer 透传到底栏）
  final VoidCallback? onRecordIntroSkip;
  final VoidCallback? onRecordOutroSkip;

  /// 全屏「片头」「片尾」按钮长按回调（经 KernelControlLayer 透传到底栏）
  final VoidCallback? onClearIntroSkip;
  final VoidCallback? onClearOutroSkip;

  /// 全屏「片头」「片尾」按钮标签的实时值（经 KernelControlLayer 透传到底栏）
  final RxInt? headSkipRx;
  final RxInt? tailSkipRx;
  final ValueChanged<double>? onSpeedChanged;
  final VoidCallback? onEnterPip;
  final Widget? danmuWidget;

  /// 弹幕层实时取值 getter（2.1.26）：透传给全屏页，见 KernelViewConfig
  final Widget? Function()? danmuWidgetBuilder;

  /// 外挂字幕状态（mpv 走原生 sub-add 管线，本视图不挂自绘 Overlay；
  /// 字段保留给控制层的字幕面板入口消费）
  final ExternalSubController? externalSub;

  final IconData? Function()? repeatIcon;
  final String? Function()? repeatLabel;
  final VoidCallback? onCycleRepeat;
  final ValueChanged<bool>? onSwipeEpisode;
  final String? coverUrl;
  final PlayerSheetCallbacks? sheets;
  final bool showParserButton;
  final VoidCallback? onParserTap;
  final ValueChanged<KernelId>? onKernelPick;
  final VoidCallback? onExitFullscreen;
  final Rx<PlayerKernel?>? kernelHolder;
  final bool registerEntries;
  final Widget? customChrome;
  final Widget Function(BuildContext, PlayerKernel)? customChromeBuilder;

  @override
  State<MpvVideoView> createState() => _MpvVideoViewState();
}

class _MpvVideoViewState extends State<MpvVideoView>
    with WidgetsBindingObserver {
  late final MpvKernel ctr = widget.kernel;

  bool _fullscreenRouteOpen = false;

  /// 退后台因「后台播放=关」而暂停的标记（回前台据此恢复）——
  /// SimpleVideo 不带生命周期逻辑（MPV 视图同本语义），锁屏暂停语义
  /// 必须由视图自管：开关开 → 不干预（保活由 BackgroundPlay 前台服务负责）
  bool _pausedByLifecycle = false;

  void _enterBinge() => _enterFullScreen(binge: true);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.onExitFullscreen != null) {
      // 全屏页实例：退出走注入的 pop 闭包，不注册进屏入口
      ctr.onExitFullScreenRequest = widget.onExitFullscreen;
    } else if (widget.registerEntries) {
      // 内嵌实例：注册进屏入口（DebugAutomation fs / 刷剧）；identical
      // 守卫见 dispose
      ctr.onEnterFullScreenRequest = _enterFullScreen;
      ctr.onEnterBingeRequest = _enterBinge;
    }
  }

  /// 锁屏/退后台：仅「后台播放=关」时暂停并记标记，回前台恢复。
  /// 与 ExoKernel.didChangeAppLifecycleState 同语义（同一权威开关
  /// Pref.backgroundPlay）；开=完全不干预，播放由前台服务保活。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Pref.backgroundPlay || ctr.continuePlayInBackground.value) return;
    if (const [AppLifecycleState.paused, AppLifecycleState.detached]
        .contains(state)) {
      if (ctr.playerStatus.value.isPlaying) {
        _pausedByLifecycle = true;
        unawaited(ctr.pause(notify: false));
      }
    } else if (_pausedByLifecycle) {
      _pausedByLifecycle = false;
      unawaited(ctr.play());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // 单例内核：内嵌/全屏两实例共用，全屏实例 dispose 不得清内嵌注册
    if (widget.onExitFullscreen == null) {
      if (widget.registerEntries &&
          identical(ctr.onEnterFullScreenRequest, _enterFullScreen)) {
        ctr.onEnterFullScreenRequest = null;
      }
      if (widget.registerEntries &&
          identical(ctr.onEnterBingeRequest, _enterBinge)) {
        ctr.onEnterBingeRequest = null;
      }
    } else {
      ctr.onExitFullScreenRequest = null;
    }
    super.dispose();
  }

  // ============ 全屏（与 ExoVideoView 同构：路由页 + 系统栏/方向快照） ============

  Future<void> _enterFullScreen({bool binge = false}) async {
    if (_fullscreenRouteOpen) return;
    setState(() => _fullscreenRouteOpen = true);
    ctr.isFullScreen.value = true;
    (widget.kernelHolder?.value ?? ctr).fsRouteTransition = true;
    final navigator = Navigator.of(context);
    if (PlatformUtils.isMobile) {
      snapshotOrientationForFs();
      // 刷剧模式系统状态栏常显（对标红果）；标准全屏走 hideSystemBar
      if (binge) {
        await showSystemBar();
      } else {
        await hideSystemBar();
      }
      // 刷剧恒竖屏；标准全屏按视频竖横锁向
      await ctr.changeOrientation(
        isVertical: binge ? true : ctr.isVertical.value,
      );
    }
    await navigator.push(
      PageRouteBuilder<void>(
        opaque: true,
        barrierColor: Colors.black,
        transitionDuration: const Duration(milliseconds: 200),
        reverseTransitionDuration: const Duration(milliseconds: 200),
        transitionsBuilder: (_, animation, _, child) =>
            FadeTransition(opacity: animation, child: child),
        pageBuilder: (_, _, _) => KernelFullscreenPage(
          initialKernel: ctr,
          kernelHolder: widget.kernelHolder,
          onExit: navigator.pop,
          title: widget.title,
          scene: widget.scene,
          onPrevEpisode: widget.onPrevEpisode,
          onNextEpisode: widget.onNextEpisode,
          episodeLabel: widget.episodeLabel,
          episodeIndex: widget.episodeIndex,
          episodeTotal: widget.episodeTotal,
          hasPrevEpisode: widget.hasPrevEpisode,
          hasNextEpisode: widget.hasNextEpisode,
          onShowEpisodes: widget.onShowEpisodes,
          qualities: widget.qualities,
          qualityIndex: widget.qualityIndex,
          onQualityChanged: widget.onQualityChanged,
          headSkip: widget.headSkip,
          tailSkip: widget.tailSkip,
          onEditSkip: widget.onEditSkip,
          onRecordIntroSkip: widget.onRecordIntroSkip,
          onRecordOutroSkip: widget.onRecordOutroSkip,
          onClearIntroSkip: widget.onClearIntroSkip,
          onClearOutroSkip: widget.onClearOutroSkip,
          headSkipRx: widget.headSkipRx,
          tailSkipRx: widget.tailSkipRx,
          onSpeedChanged: widget.onSpeedChanged,
          onEnterPip: widget.onEnterPip,
          danmuWidget: widget.danmuWidget,
          danmuWidgetBuilder: widget.danmuWidgetBuilder,
          externalSub: widget.externalSub,
          repeatIcon: widget.repeatIcon,
          repeatLabel: widget.repeatLabel,
          onCycleRepeat: widget.onCycleRepeat,
          onSwipeEpisode: widget.onSwipeEpisode,
          coverUrl: widget.coverUrl,
          sheets: widget.sheets,
          showParserButton: widget.showParserButton,
          onParserTap: widget.onParserTap,
          onKernelPick: widget.onKernelPick,
          customChromeBuilder:
              useCustomChrome(binge, widget.customChromeBuilder != null)
              ? widget.customChromeBuilder
              : null,
        ),
      ),
    );
    // 复位不依赖 mounted：切集时内嵌视图可能已被 Obx 摘除（Exo 同款教训）
    final current = widget.kernelHolder?.value ?? ctr;
    current.isFullScreen.value = false;
    current.fsRouteTransition = false;
    if (PlatformUtils.isMobile) {
      await restoreOrientationAfterFs();
      if (binge) {
        await recoverSystemBarsToShellDefault();
      } else {
        await showSystemBar();
      }
    }
    if (!mounted) {
      _fireFullscreenExitCompleted(current);
      return;
    }
    setState(() => _fullscreenRouteOpen = false);
    ctr.controls = true;
    _fireFullscreenExitCompleted(current);
  }

  void _fireFullscreenExitCompleted(PlayerKernel current) {
    final done = current.onFullscreenExitCompleted;
    if (done == null) return;
    current.onFullscreenExitCompleted = null;
    done();
  }

  @override
  Widget build(BuildContext context) {
    final video = _fullscreenRouteOpen
        ? const SizedBox.expand()
        // vcEpoch 订阅换集重建；videoController 必须实时读（Rxn 订阅）——
        // 全屏原位换面时新视图 mount 早于 setDataSource 建 controller，
        // initState 拍照会永挂不上（2026-10-10 丢字幕根修同因）
        : Obx(() {
            ctr.vcEpoch.value;
            final vc = ctr.videoController.value;
            if (vc == null) return const SizedBox.expand();
            final fit = ctr.videoFit.value;
            // 听视频（vid=no）：mpv 停出帧后纹理保留最后一帧，容器布局
            // 变化时会被拉伸一下（用户实锤「一帧被拉伸的图片」）——直接
            // 不出图，纯黑底（控制栏/弹幕照常）
            if (ctr.onlyPlayAudio.value) {
              return const ColoredBox(color: Colors.black);
            }
            // 画面比例（MPV 视图同构，2026-10-19 真机实锤修正）：
            // SimpleVideo 负责「出图尺寸」——aspectRatio 为 null（自动档）
            // 时它按纹理真实宽高（VideoController.rect）出图，固定档
            // （4:3/16:9）才强制比例；FittedBox 再按档位 boxFit 缩放。
            // **不可用「基准盒 + 预估比例」的写法**：视频参数未就绪时任何
            // 兜底比例（如 16:9）都会把竖屏短剧压成横屏（拉伸）——真机实锤。
            // SimpleVideo 在尺寸未就绪时返回零尺寸，天然无拉伸窗口。
            //
            // SimpleVideo（纯 texture）而非 media_kit 的 Video：后者自带
            // AdaptiveVideoControls（抢竖滑手势）且 pauseUponEnteringBackgroundMode
            // 默认 true（锁屏自动暂停），两个真机 bug 的根因。
            return SizedBox.expand(
              key: ValueKey(vc),
              child: Transform.flip(
                flipX: ctr.flipX.value,
                flipY: ctr.flipY.value,
                child: FittedBox(
                  fit: fit.boxFit,
                  alignment: Alignment.center,
                  clipBehavior: Clip.hardEdge,
                  child: RotatedBox(
                    quarterTurns: ctr.videoRotation.value,
                    child: SimpleVideo(
                      controller: vc,
                      aspectRatio: fit.aspectRatio,
                    ),
                  ),
                ),
              ),
            );
          });

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // 视频区 + 共享触摸手势层（同 Exo：三分区竖滑/横滑 seek/双击/
          // 长按倍速/竖屏全屏滑切集）
          TouchGestureLayer(
            ctr: ctr,
            onEpisodeSwipe: widget.onSwipeEpisode,
            episodeSwipeEnabled: () => episodeSwipeAllowed(
              fullScreen: widget.fullScreen,
              hasEpisodeHandler: widget.onSwipeEpisode != null,
              isBinge: widget.customChrome != null,
              isVertical: ctr.isVertical.value,
              controlsVisible: ctr.showControls.value,
            ),
            child: Stack(
              children: [
                Center(child: video),
                // 纯音频源：详情海报铺满播放区
                if (widget.coverUrl?.isNotEmpty == true)
                  Obx(
                    () => ctr.isAudioTrack.value
                        ? Positioned.fill(child: T4Image(widget.coverUrl!))
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
          // mpv 字幕层（sub-text 管线：内嵌轨 + 外挂注入轨统一渲染）。
          // 层级 视频 < 字幕 < 弹幕 < 控制层（SUBTITLE-DESIGN 红线）；
          // controller 实时读（Rxn）
          if (!ctr.isLive)
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !ctr.enableDragSubtitle,
                child: Obx(() {
                  final vc = ctr.videoController.value;
                  if (vc == null) return const SizedBox.shrink();
                  return SubtitleView(
                    controller: vc,
                    configuration: ctr.subtitleConfig.value,
                    enableDragSubtitle: ctr.enableDragSubtitle,
                    onUpdatePadding: ctr.onUpdatePadding,
                  );
                }),
              ),
            ),
          // 弹幕层（单一活层：内嵌实例非全屏时挂、全屏中卸；全屏页恒挂）
          if (widget.danmuWidget != null)
            Positioned.fill(
              top: widget.fullScreen ? 12 : 18,
              child: Obx(
                () => ctr.enableShowDanmaku.value &&
                        (widget.fullScreen || !ctr.isFullScreen.value)
                    ? ExcludeSemantics(
                        child: IgnorePointer(child: widget.danmuWidget!),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          // 缓冲指示（重绘隔离；刷剧 400ms 延迟防切集闪圈）
          Obx(
            () => DelayedShow(
              visible: ctr.isBuffering.value,
              delay: widget.customChrome != null
                  ? const Duration(milliseconds: 400)
                  : null,
              child: const Center(
                child: RepaintBoundary(
                  child: SizedBox(
                    width: 26,
                    height: 26,
                    child: CircularProgressIndicator(
                      color: Colors.white,
                      strokeWidth: 2,
                    ),
                  ),
                ),
              ),
            ),
          ),
          // 共享控制层（单一活层：内嵌实例全屏中不挂；刷剧 chrome 与标准
          // 控制层二选一）。UiActions uiScope：mpv / mpv_fs。
          // 非定位子项（与 ExoVideoView 完全一致）：参与 Stack 尺寸协商，
          // 包 Positioned.fill 会让控制层脱离协商、随 Stack 尺寸放大
          Obx(
            () {
              final fs = ctr.isFullScreen.value;
              if (!widget.fullScreen && fs) {
                return const SizedBox.shrink();
              }
              final custom = widget.customChrome;
              if (custom != null) return custom;
              return KernelControlLayer(
                kernel: ctr,
                uiScope: widget.fullScreen ? 'mpv_fs' : 'mpv',
                title: widget.title,
                onToggleFullScreen: widget.fullScreen
                    ? (widget.onExitFullscreen ??
                          () => Navigator.of(context).pop())
                    : _enterFullScreen,
                scene: widget.scene,
                kernelLabel: widget.kernelLabel,
                onPrev: widget.onPrevEpisode,
                onNext: widget.onNextEpisode,
                episodeLabel: widget.episodeLabel,
                episodeIndex: widget.episodeIndex,
                episodeTotal: widget.episodeTotal,
                hasPrevEpisode: widget.hasPrevEpisode,
                hasNextEpisode: widget.hasNextEpisode,
                onShowEpisodes: widget.onShowEpisodes,
                onRecordIntroSkip: widget.onRecordIntroSkip,
                onRecordOutroSkip: widget.onRecordOutroSkip,
                onClearIntroSkip: widget.onClearIntroSkip,
                onClearOutroSkip: widget.onClearOutroSkip,
                headSkipRx: widget.headSkipRx,
                tailSkipRx: widget.tailSkipRx,
                qualities: widget.qualities,
                qualityIndex: widget.qualityIndex,
                onQualityChanged: widget.onQualityChanged,
                repeatIcon: widget.repeatIcon,
                repeatLabel: widget.repeatLabel,
                onCycleRepeat: widget.onCycleRepeat,
                onSpeedChanged: widget.onSpeedChanged,
                headSkip: widget.headSkip,
                tailSkip: widget.tailSkip,
                onEnterPip: widget.onEnterPip,
                danmuWidget: widget.danmuWidget,
                sheets: widget.sheets,
                externalSub: widget.externalSub,
                showParserButton: widget.showParserButton,
                onParserTap: widget.onParserTap,
                onKernelPick: widget.onKernelPick,
              );
            },
          ),
        ],
      ),
    );
  }
}
