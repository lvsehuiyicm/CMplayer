import 'package:ds_player/models/t4/t4.dart' show T4Quality;
import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/plugin/player_kernel/gesture/touch_gesture_layer.dart';
import 'package:ds_player/plugin/player_kernel/player_sheet_callbacks.dart'
    show PlayerSheetCallbacks;
import 'package:ds_player/plugin/mpv_kernel/utils/fullscreen.dart'
    show
        hideSystemBar,
        recoverSystemBarsToShellDefault,
        restoreOrientationAfterFs,
        showSystemBar,
        snapshotOrientationForFs;
import 'package:ds_player/plugin/player_kernel/ijk_kernel.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/plugin/player_kernel/kernel_view_config.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/widgets/delayed_show.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_control_layer.dart';
import 'package:ds_player/plugin/player_kernel/widgets/subtitle_overlay.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_fullscreen_page.dart';
import 'package:ds_player/services/subtitle/external_sub_controller.dart';
import 'package:ds_player/plugin/player_kernel/widgets/scaled_video_box.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// IJK 内核播放视图：SurfaceProducer 纹理 + 手势层 + 共享控制层
/// （KernelControlLayer）。结构与 [ExoVideoView] 全同构（手势/全屏/弹幕
/// 单一活层三态），视频区是 `Texture(textureId)`——textureId 恒定（换集
/// 复用同一 SurfaceProducer），vcEpoch 只在纹理就绪时推进一次。
class IjkVideoView extends StatefulWidget {
  /// 字段经 [KernelViewConfig] 单一参数面展开（与 ExoVideoView 同款初始化列表）
  IjkVideoView({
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

  final IjkKernel kernel;
  final String title;

  /// 全屏模式（横屏沉浸页内为 true）
  final bool fullScreen;

  /// 播放场景（detail=vod、live=live）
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

  /// 内核名（底栏内核切换钮文案）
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

  /// 外挂字幕自绘层状态（null 不挂 Overlay）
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

  /// 刷剧 chrome（非空 = 本实例挂自定义 chrome，不挂标准控制层）
  final Widget? customChrome;

  /// 刷剧 chrome 构造器（宿主注入，仅内嵌实例持有）
  final Widget Function(BuildContext, PlayerKernel)? customChromeBuilder;

  @override
  State<IjkVideoView> createState() => _IjkVideoViewState();
}

class _IjkVideoViewState extends State<IjkVideoView> {
  late final IjkKernel ctr = widget.kernel;

  bool _fullscreenRouteOpen = false;

  /// 刷剧进屏闭包（方法 tearoff 保证 dispose 的 identical 守卫可比）
  void _enterBinge() => _enterFullScreen(binge: true);

  @override
  void initState() {
    super.initState();
    if (widget.onExitFullscreen != null) {
      ctr.onExitFullScreenRequest = widget.onExitFullscreen;
    } else if (widget.registerEntries) {
      ctr.onEnterFullScreenRequest = _enterFullScreen;
      ctr.onEnterBingeRequest = _enterBinge;
    }
  }

  @override
  void dispose() {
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

  // ============ 全屏（与 ExoVideoView 同构）============

  Future<void> _enterFullScreen({bool binge = false}) async {
    if (_fullscreenRouteOpen) return;
    setState(() => _fullscreenRouteOpen = true);
    ctr.isFullScreen.value = true;
    (widget.kernelHolder?.value ?? ctr).fsRouteTransition = true;
    final navigator = Navigator.of(context);
    if (PlatformUtils.isMobile) {
      snapshotOrientationForFs();
      // 刷剧模式（对标红果）：系统状态栏常显，不隐藏（同 exo）
      if (binge) {
        await showSystemBar();
      } else {
        await hideSystemBar();
      }
      // 刷剧模式恒竖屏（同 exo）：横屏内容竖屏居中，全屏观看另走标准全屏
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
        transitionsBuilder: (_, animation, _, child) => FadeTransition(
          opacity: animation,
          child: child,
        ),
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
          // 刷剧 chrome：仅显式 binge 进入且宿主给了构造器时才透传
          customChromeBuilder:
              useCustomChrome(binge, widget.customChromeBuilder != null)
              ? widget.customChromeBuilder
              : null,
        ),
      ),
    );
    final current = widget.kernelHolder?.value ?? ctr;
    current.isFullScreen.value = false;
    current.fsRouteTransition = false;
    if (PlatformUtils.isMobile) {
      await restoreOrientationAfterFs();
      // 刷剧页把状态栏图标改成了浅色：回详情页按主题纠正（同 exo）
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

  /// 退全屏续体完成（一次性回调，同 exo）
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
        : Obx(() {
            ctr.vcEpoch.value;
            // 必须订阅 videoAspectRx：videoSize 事件驱动比例更新（裸 Texture
            // 无内建监听，漏订阅则详情页预览停在 16:9 兜底拉伸竖屏源——实锤）
            final aspect = ctr.videoAspectRx.value ?? 16 / 9;
            final id = ctr.textureId;
            if (id == null) return const SizedBox.expand();
            // 画面比例（FongMi 同款）：三内核共享 helper 消费 videoFit，
            // MPV 同构语义；桥未透出分辨率，原始档回退自动
            return buildScaledVideoBox(
              key: ValueKey(ctr.dataSource.videoSource),
              fit: ctr.videoFit.value,
              videoAspect: aspect,
              // 全屏画面旋转（quarterTurns；退出全屏由内核 ever 自动复位）
              quarterTurns: ctr.videoRotation.value,
              child: Texture(textureId: id),
            );
          });

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // 视频区：共享触摸手势层（三分区竖滑亮度/音量 + 横滑 seek +
          // 竖屏全屏中 1/3 区切集 + 双击 1/4 分区 + 长按倍速 + 中央提示
          // 胶囊，docs/player/TOUCH-GESTURE-DESIGN.md §3/§4，与 Exo 同构）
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
                // 纯音频源（无视频画面）：详情海报铺满盖住黑 texture
                if (widget.coverUrl?.isNotEmpty == true)
                  Obx(
                    () => ctr.isAudioTrack.value
                        ? Positioned.fill(
                            child: T4Image(widget.coverUrl!),
                          )
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
          // 外挂字幕自绘层（Exo/IJK 管线，SUBTITLE-DESIGN.md §5.2）：
          // 视频 < 字幕 < 弹幕 < 控制层——必须插在弹幕层之前（下方）；
          // 桥接口/插件 APK 零改动（红线 1）。电视不传 externalSub 零开销
          if (widget.externalSub case final externalSub?)
            SubtitleOverlay(sub: externalSub, kernel: ctr),
          // 弹幕层（单一活层三态：内嵌非全屏挂/全屏中卸、全屏页实例恒挂）
          if (widget.danmuWidget != null)
            Positioned.fill(
              top: widget.fullScreen ? 12 : 18,
              child: Obx(
                () =>
                    ctr.enableShowDanmaku.value &&
                        (widget.fullScreen || !ctr.isFullScreen.value)
                    ? ExcludeSemantics(
                        child: IgnorePointer(child: widget.danmuWidget!),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          // 缓冲指示（刷剧模式延迟 400ms：换集瞬间的瞬时 isBuffering 不闪圈；
          // 标准路径 delay=null 透传，行为不变）
          Obx(
            () => DelayedShow(
              visible: ctr.isBuffering.value,
              delay: widget.customChrome != null
                  ? const Duration(milliseconds: 400)
                  : null,
              child: const Center(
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
          // 单一活层（同 exo：内嵌实例全屏中不挂，防焦点竞态——全屏页
          // 盖住的内嵌控制栏抢走唤出焦点，遥控全打空）
          Obx(
            () {
              // 先无条件读 Rx 再判条件：&& 短路会让全屏实例分支零依赖 →
              // improper use 红屏（收藏页 AppBar 同款实锤）
              final fs = ctr.isFullScreen.value;
              final hideEmbedded = !widget.fullScreen && fs;
              if (hideEmbedded) return const SizedBox.shrink();
              // 刷剧 chrome 与标准控制层二选一（单一活层）
              final custom = widget.customChrome;
              if (custom != null) return custom;
              return KernelControlLayer(
                      kernel: ctr,
                      uiScope: widget.fullScreen ? 'ijk_fs' : 'ijk',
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
