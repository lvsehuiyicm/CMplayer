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
import 'package:ds_player/plugin/player_kernel/exo_kernel.dart';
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
import 'package:video_player/video_player.dart';

/// ExoPlayer 内核播放视图：视频 surface + 手势层 + 共享控制层
/// （KernelControlLayer，docs/player/CONTROL-BAR-UNIFY-DESIGN.md §3.2——
/// 控制栏实现已收敛进共享层，本视图不再自带按钮/进度条/顶栏）。
///
/// 手势规格：单击显隐控制层（基类 controls，3s/30s 自动隐藏）、
/// 双击三区（左退/中暂停/右进）、全屏沉浸（横屏 + immersiveSticky）。
class ExoVideoView extends StatefulWidget {
  /// 字段经 [KernelViewConfig] 单一参数面展开（初始化列表），视图内部
  /// 引用零改动；加控制项只改 config 与本类字段（AUDIT §D4/H6）
  ExoVideoView({
    super.key,
    required this.kernel,
    required KernelViewConfig config,
    String? kernelLabel,
  }) : title = config.title,
       kernelLabel = kernelLabel ?? config.kernelLabel,
       // 全屏实例：config.onExitFullscreen 非空即本视图在
       // KernelFullscreenPage 里，fullScreen 驱动全屏钮走退出（不传会再叠
       // 一层全屏路由）、uiScope 切 exo_fs、竖屏滑动切集手势生效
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

  final ExoKernel kernel;
  final String title;

  /// 全屏模式（横屏沉浸页内为 true）
  final bool fullScreen;

  /// 播放场景（D10，控制层渲染裁剪；detail=vod、live=live）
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

  /// 跳过片头/片尾（秒），进度条两端画暗金区段
  final int headSkip;
  final int tailSkip;

  /// 「更多」菜单：跳过片头/片尾设置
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

  /// 倍速变更收口（宿主层倍速记忆）
  final ValueChanged<double>? onSpeedChanged;

  /// 移动端画中画（Android PiP）
  final VoidCallback? onEnterPip;

  /// 弹幕层（挂视频 Stack 顶层）
  final Widget? danmuWidget;

  /// 弹幕层实时取值 getter（2.1.26）：透传给全屏页，见 KernelViewConfig
  final Widget? Function()? danmuWidgetBuilder;

  /// 外挂字幕自绘层状态（null 不挂 Overlay）
  final ExternalSubController? externalSub;

  /// 循环模式按钮：图标 getter 实时取宿主当前模式（如 repeat/repeat_one）
  final IconData? Function()? repeatIcon;

  /// 播放模式名 getter（按钮文字随模式变；null 回落「循环」）
  final String? Function()? repeatLabel;
  final VoidCallback? onCycleRepeat;

  /// 竖屏全屏抖音式上下滑切集（up=上滑），null 不启用手势
  final ValueChanged<bool>? onSwipeEpisode;

  /// 纯音频源（无视频画面）时的播放器封面（详情页海报）
  final String? coverUrl;

  /// 播放器面板入口组（三点总面板）
  final PlayerSheetCallbacks? sheets;

  /// 控制栏「解析」按钮：true 且 onParserTap 非空才显示
  final bool showParserButton;
  final VoidCallback? onParserTap;

  /// 内核直选回调（P3 起宿主注入；入口=底栏下拉菜单）
  final ValueChanged<KernelId>? onKernelPick;

  /// 全屏模式退出回调（KernelFullscreenPage 注入）：非空 = 本视图是全屏
  /// 沉浸页实例，全屏钮走它（pop + 当前内核标志复位）而非再进全屏
  final VoidCallback? onExitFullscreen;

  /// 宿主当前内核观察源：KernelFullscreenPage 原位换内核依赖（仅全屏消费）
  final Rx<PlayerKernel?>? kernelHolder;

  /// 是否向内核注册全屏入口/退出回调（onEnterFullScreenRequest 等）。
  /// PiP 覆盖页实例传 false：内核是单例，多实例共存时注册表归内嵌/
  /// 全屏页实例所有，PiP 实例注册会顶掉宿主注册、dispose 清 null 后
  /// 导致 DebugAutomation fs 等入口失效
  final bool registerEntries;

  /// 刷剧 chrome（非空 = 本实例挂自定义 chrome，不挂标准控制层）：
  /// 仅 KernelFullscreenPage 构造的全屏页实例会带上；内嵌实例恒 null
  final Widget? customChrome;

  /// 刷剧 chrome 构造器（宿主注入）：仅内嵌实例持有，进刷剧全屏时传给
  /// KernelFullscreenPage；默认 null = 标准全屏零回归
  final Widget Function(BuildContext, PlayerKernel)? customChromeBuilder;

  @override
  State<ExoVideoView> createState() => _ExoVideoViewState();
}

class _ExoVideoViewState extends State<ExoVideoView> {
  late final ExoKernel ctr = widget.kernel;

  bool _fullscreenRouteOpen = false;

  /// 刷剧进屏闭包（方法 tearoff 保证 dispose 的 identical 守卫可比）
  void _enterBinge() => _enterFullScreen(binge: true);

  @override
  void initState() {
    super.initState();
    if (widget.onExitFullscreen != null) {
      // 全屏沉浸页实例：退出请求（全屏钮/内核级 exit）走 pop + 当前内核
      // 标志复位（KernelFullscreenPage._exitFullScreen），不得再注册进屏
      ctr.onExitFullScreenRequest = widget.onExitFullscreen;
    } else if (widget.registerEntries) {
      // 内嵌实例：DebugAutomation 的 fs action 走真实全屏路由（视图私有
      // 方法注入）。内核为单例，全屏页实例不覆盖，避免路由重复 push
      ctr.onEnterFullScreenRequest = _enterFullScreen;
      // 刷剧入口（docs/ui/BINGE-WATCH-DESIGN.md §3.2）：与全屏入口同族，
      // 复用同一条进屏续体，只在 push 时多带 chrome 构造器
      ctr.onEnterBingeRequest = _enterBinge;
    }
  }

  @override
  void dispose() {
    // 分支清理（对齐 MPV）：内核是单例，内嵌/全屏两实例共用同一内核对象，
    // 全屏实例 dispose 不得清掉内嵌实例刚注册的进屏入口
    if (widget.onExitFullscreen == null) {
      // identical 守卫：注册被 PiP 等后注册实例顶掉时不得误清他人注册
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

  // ============ 全屏 ============

  Future<void> _enterFullScreen({bool binge = false}) async {
    if (_fullscreenRouteOpen) return;
    setState(() => _fullscreenRouteOpen = true);
    // 基类契约对齐 MPV：全屏标志必须准确（消费点：宿主面板按全屏态切换
    // 右侧紧凑形态、HLS 迟到参数的全屏中方向重纠正）。复位不依赖 mounted
    ctr.isFullScreen.value = true;
    // 路由过渡标志落在当前内核：pop 续体执行期间吞宿主页穿透返回
    // （见 PlayerKernel.fsRouteTransition 注释）
    (widget.kernelHolder?.value ?? ctr).fsRouteTransition = true;
    // hideSystemBar/changeOrientation 跨 async gap：先钉住 navigator
    final navigator = Navigator.of(context);
    if (PlatformUtils.isMobile) {
      // 进屏前快照当前方向集，退出时恢复快照（resetScreenRotation 按
      // horizontalScreen 重算会在平板上解成 fullMode，退全屏即被系统
      // 自动旋转钉成横屏）
      snapshotOrientationForFs();
      // 必须走 hideSystemBar（守卫+immersiveSticky）：裸调 edgeToEdge 系的
      // SystemChrome 方法不更新守卫，退出时 showSystemBar 会被守卫短路。
      // **刷剧模式例外**（2026-10-18 用户要求，对标红果）：系统状态栏常显，
      // 只隐藏它会让顶部时间/电量消失；此时走 showSystemBar 保证栏可见
      if (binge) {
        await showSystemBar();
      } else {
        await hideSystemBar();
      }
      // 方向走基类 changeOrientation：竖屏视频（短剧）保持竖屏全屏，
      // 横屏视频锁横屏（FullScreenMode.auto 分支）。
      // **刷剧模式恒竖屏**（2026-10-18 用户实截）：横屏内容也竖屏居中
      // letterbox 播放，想全屏由 chrome 的「全屏观看」另走标准全屏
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
          // 刷剧 chrome：仅显式 binge 进入且宿主给了构造器时才透传，
          // 其余情况恒 null = 标准全屏（useCustomChrome 纯判定，单测锚定）
          customChromeBuilder:
              useCustomChrome(binge, widget.customChromeBuilder != null)
              ? widget.customChromeBuilder
              : null,
        ),
      ),
    );
    // 全屏标志复位不依赖 mounted（切集时内嵌视图可能已被 Obx 摘除）。
    // 复位目标是「当前内核」：全屏中切过内核的话旧实例已死，标志必须
    // 落在 rxKernel 现值上，否则内嵌控制层滞留全屏形态
    final current = widget.kernelHolder?.value ?? ctr;
    current.isFullScreen.value = false;
    // 过渡标志复位同样不依赖 mounted（同上方原则）
    current.fsRouteTransition = false;
    // 恢复系统栏与方向：切集/单集循环重播时 resolving=true 会把内嵌
    // ExoVideoView 从 _playerArea 的 Obx 中摘除（mounted=false），若先判
    // mounted 则恢复被跳过 → 退出全屏后系统栏永久隐藏（状态栏区域全黑，
    // 上下滑刷几个再退出必现实测）。恢复必须不依赖本 State 存活。
    if (PlatformUtils.isMobile) {
      // 恢复进屏前方向快照（restoreOrientationAfterFs 全局生效，与内核
      // 实例无关；无快照兜底锁竖屏）
      await restoreOrientationAfterFs();
      // 必须走 showSystemBar（带 overlays 恢复）：裸调
      // setEnabledSystemUIMode(edgeToEdge) 只改模式不重新显示被
      // immersiveSticky 隐藏的系统栏。刷剧模式走无守卫版：进屏时没隐藏
      // 系统栏，showSystemBar 会被 already-shown 短路，而刷剧页把状态栏
      // 图标改成了浅色（黑底可读）——回详情页必须按主题纠正回来，
      // 否则浅色图标落在亮色详情页上看不见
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

  /// 退全屏续体完成（一次性回调）：「全屏观看」等需要「退完再进」的场景
  /// 依赖它确定时机——此前只能靠猜延时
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
        // Obx 订阅 vcEpoch：换集是销毁重建 controller 实例，全屏页这类
        // 无流驱动的视图也必须换绑新 controller，否则换集后黑屏冻结
        : Obx(() {
            ctr.vcEpoch.value;
            final vc = ctr.videoPlayerController;
            if (vc == null) return const SizedBox.expand();
            // 画面比例（FongMi 同款，docs/player/VIDEO-SCALE-DESIGN.md）：
            // 三内核共享 helper 消费 videoFit，MPV 同构语义
            return buildScaledVideoBox(
              key: ValueKey(vc.dataSource),
              fit: ctr.videoFit.value,
              videoAspect: ctr.videoAspect ?? 16 / 9,
              // 全屏画面旋转（quarterTurns；退出全屏由内核 ever 自动复位）
              quarterTurns: ctr.videoRotation.value,
              // 原始档需要真实分辨率（转逻辑像素，mpv SimpleVideo 同口径）
              videoPixelSize: () {
                final s = vc.value.size;
                if (s.width <= 0 || s.height <= 0) return null;
                final dpr = MediaQuery.devicePixelRatioOf(context);
                return Size(s.width / dpr, s.height / dpr);
              }(),
              child: VideoPlayer(vc),
            );
          });

    // UiActions 语义 id 已统一收敛进共享控制层（uiScope：exo/exo_fs）

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // 视频区（非定位子节点，撑起 Stack 尺寸）：共享触摸手势层
          // （三分区竖滑亮度/音量 + 横滑 seek + 竖屏全屏中 1/3 区切集 +
          // 双击 1/4 分区 + 长按倍速 + 中央提示胶囊，
          // docs/player/TOUCH-GESTURE-DESIGN.md §3/§4）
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
                // 纯音频源（无视频画面）：详情海报铺满播放区盖住黑 texture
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
          // 纯 Dart 状态驱动，内核零改动。电视不传 externalSub 零开销
          if (widget.externalSub case final externalSub?)
            SubtitleOverlay(sub: externalSub, kernel: ctr),
          // 弹幕层（开关跟随内核 enableShowDanmaku）。必须 Positioned.fill
          // 给有界高度：裸 Positioned(top/left/right) 高度无界，canvas_danmaku
          // _calcTracks 对 Infinity 做 ~/ 直接崩（红屏 Infinity or NaN toInt）。
          // 挂载三态（单一活层）：内嵌实例（fullScreen=false）在非全屏时挂、
          // 全屏中卸；全屏页实例（fullScreen=true，onExitFullscreen 已注入）
          // 恒挂。两层同挂共用 DanmakuViewController._canvas（attach 后写
          // 覆盖），全屏内开关弹幕两层同卸同挂、attach 顺序不定，canvas 落到
          // 被盖住的内嵌层 → 全屏不飘弹幕（退小窗重进才恢复，实锤）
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
          // 缓冲指示（26px 圈）。重绘隔离（PERF B0-1）：转圈 60fps 止步于此。
          // 刷剧模式（customChrome 非空）延迟 400ms 显示：上下滑切集时
          // setDataSource→首帧之间 isBuffering 会短暂为真，立即显示就是
          // 「每切一集闪一下圈」；真实缓冲仍照常出圈。标准路径 delay=null
          // 完全透传，逐帧不变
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
          // 共享控制层（顶栏/OSD/进度条/底栏/锁定，docs/player/CONTROL-BAR-UNIFY-DESIGN.md）
          // 单一活层（2026-10-07 焦点竞态根修，同弹幕层范式）：内嵌实例在
          // 全屏中不挂——内嵌+全屏两层共享内核 showControls Rx，唤出时各自
          // requestFocus 首按钮，回调顺序随重建时序漂移，焦点落到被全屏页
          // 盖住的内嵌控制栏 → 遥控全打空（内核面板弹不出实锤）。桌面全屏
          // 同样走路由页（2026-10-10 MPV 修复对齐），内嵌层同规则隐藏
          Obx(
            () {
              // 先无条件读 Rx 再判条件：&& 短路会让全屏实例分支零依赖 →
              // improper use 红屏（收藏页 AppBar 同款实锤）
              final fs = ctr.isFullScreen.value;
              final hideEmbedded = !widget.fullScreen && fs;
              if (hideEmbedded) return const SizedBox.shrink();
              // 刷剧 chrome 与标准控制层二选一（单一活层）：customChrome
              // 非空时整层不挂载（不是 Visibility 隐藏），杜绝双控制层
              final custom = widget.customChrome;
              if (custom != null) return custom;
              return KernelControlLayer(
                      kernel: ctr,
                      uiScope: widget.fullScreen ? 'exo_fs' : 'exo',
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
