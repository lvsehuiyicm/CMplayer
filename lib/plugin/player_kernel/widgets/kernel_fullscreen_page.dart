import 'package:ds_player/models/t4/t4.dart' show T4Quality;
import 'package:ds_player/plugin/player_kernel/player_sheet_callbacks.dart'
    show PlayerSheetCallbacks;
import 'package:ds_player/plugin/player_kernel/kernel_view.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/plugin/player_kernel/kernel_view_config.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/player_scene.dart';
import 'package:ds_player/services/subtitle/external_sub_controller.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 全屏沉浸页（两内核共用，支持「原位换内核」）：
///
/// - 进屏时复用同一内核实例渲染（播放无缝续接）；
/// - [kernelHolder]（宿主 `rxKernel`）非空时，控制栏切换内核 → 宿主
///   `player = 新内核` → 本页经 Obx **原位重建播放视图**：不 pop 路由、
///   不动方向、不动系统栏，仅一次换面黑帧（docs/player/CONTROL-BAR-UNIFY-DESIGN.md
///   §4.2 D1 状态无缝档）。旧实现「pop→换→重 push」会横屏→竖屏→横屏闪现；
/// - 退出统一走 [_exitFullScreen]（纯 pop）：标志/方向/系统栏复位由发起
///   push 的内嵌视图续体在 pop 完成后按 kernelHolder 现值执行。
class KernelFullscreenPage extends StatelessWidget {
  const KernelFullscreenPage({
    super.key,
    required this.initialKernel,
    this.kernelHolder,
    required this.onExit,
    required this.title,
    this.scene = PlayerScene.vod,
    this.onPrevEpisode,
    this.onNextEpisode,
    /// 集数标签 getter（2.1.24 中央控制）：透传给全屏视图的
    /// KernelViewConfig；getter 直达宿主 Rx，切集不钉死在进屏时刻
    this.episodeLabel,
    this.episodeIndex,
    this.episodeTotal,
    /// 首/末集判定 getter（2.1.24 中央三联钮置灰）
    this.hasPrevEpisode,
    this.hasNextEpisode,
    this.onShowEpisodes,
    this.qualities,
    this.qualityIndex,
    this.onQualityChanged,
    this.headSkip = 0,
    this.tailSkip = 0,
    this.onEditSkip,
    this.onRecordIntroSkip,
    this.onRecordOutroSkip,
    this.onClearIntroSkip,
    this.onClearOutroSkip,
    this.headSkipRx,
    this.tailSkipRx,
    this.onSpeedChanged,
    this.onEnterPip,
    this.danmuWidget,
    /// 弹幕层实时取值 getter（2.1.26）：_buildView 在 Obx 里调它取现值，
    /// 见 KernelViewConfig 同名字段注释；null = 老宿主静态快照
    this.danmuWidgetBuilder,
    this.externalSub,
    this.repeatIcon,
    this.repeatLabel,
    this.onCycleRepeat,
    this.onSwipeEpisode,
    this.coverUrl,
    this.sheets,
    this.showParserButton = false,
    this.onParserTap,
    this.onKernelPick,
    /// 刷剧 chrome 构造器（宿主经内嵌视图透传，docs/ui/BINGE-WATCH-DESIGN.md
    /// §8.2）：非 null 时本页给视图挂自定义 chrome 替换标准控制层；默认
    /// null = 标准全屏，逐字节不变
    this.customChromeBuilder,
  });

  /// 进屏时的内核（kernelHolder 为空时的静态兜底）
  final PlayerKernel initialKernel;

  /// 宿主当前内核观察源（DetailController.rxKernel / LiveController.rxPlayer）：
  /// 切换内核后本页随其原位重建；null = 不追踪（旧宿主兜底）
  final Rx<PlayerKernel?>? kernelHolder;

  /// 关闭全屏路由（纯 pop，由全屏页调用方提供 navigator.pop）
  final VoidCallback onExit;

  final String title;
  final PlayerScene scene;
  final VoidCallback? onPrevEpisode;
  final VoidCallback? onNextEpisode;

  /// 集数标签 getter（2.1.24 中央控制）：「第12集」或 null
  final String? Function()? episodeLabel;

  /// 当前集下标 getter（0 起）与当前线路总集数 getter（集数进度条用）
  final int? Function()? episodeIndex;
  final int? Function()? episodeTotal;

  /// 首/末集判定 getter（中央三联钮置灰）
  final bool Function()? hasPrevEpisode;
  final bool Function()? hasNextEpisode;

  final VoidCallback? onShowEpisodes;
  final List<T4Quality>? qualities;
  final int? Function()? qualityIndex;
  final ValueChanged<int>? onQualityChanged;
  final int headSkip;
  final int tailSkip;
  final VoidCallback? onEditSkip;

  /// 全屏「片头」「片尾」按钮回调（透传给全屏视图的 KernelViewConfig）
  final VoidCallback? onRecordIntroSkip;
  final VoidCallback? onRecordOutroSkip;

  /// 全屏「片头」「片尾」按钮长按回调（透传给全屏视图的 KernelViewConfig）
  final VoidCallback? onClearIntroSkip;
  final VoidCallback? onClearOutroSkip;

  /// 全屏「片头」「片尾」按钮标签的实时值（透传给全屏视图的 KernelViewConfig）
  final RxInt? headSkipRx;
  final RxInt? tailSkipRx;
  final ValueChanged<double>? onSpeedChanged;
  final VoidCallback? onEnterPip;
  final Widget? danmuWidget;

  /// 弹幕层实时取值 getter（2.1.26，见构造器注释）
  final Widget? Function()? danmuWidgetBuilder;

  /// 外挂字幕自绘层状态（全屏中 Overlay 同挂；null 不挂）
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
  final Widget Function(BuildContext, PlayerKernel)? customChromeBuilder;

  // ===== 返回防抖（缺陷 C）=====
  // 全屏态连按两次返回：第二次发生在 pop 续体（恢复方向/系统栏）完成前，
  // 会穿透 pop 掉宿主页且无人再复位。pop 动画中全屏路由仍居栈顶，但系统
  // 返回会直接 pop 下一个 route——故必须 canPop:false 接管系统返回手动
  // 放行，300ms 窗口内的第二次请求吞掉。static：页面随换内核原位重建，
  // 防抖窗跨实例共享
  static DateTime _lastExitAt = DateTime.fromMicrosecondsSinceEpoch(0);
  static const _exitDebounce = Duration(milliseconds: 300);

  /// 当前内核（kernelHolder 现值优先，静态兜底 initialKernel）
  PlayerKernel? get _kernel => kernelHolder?.value ?? initialKernel;

  void _exitFullScreen() {
    // 防抖：控制层退出钮连点/系统返回连按只放行第一次
    final now = DateTime.now();
    if (now.difference(_lastExitAt) < _exitDebounce) return;
    _lastExitAt = now;
    // 锁定态兜底解除：锁定语义只在全屏内有意义（锁定钮全屏独占渲染），
    // 退全屏若残留锁定，预览模式无解锁入口 → 控制栏永远唤不出的死锁
    // （2026-10-09 真机实锤）
    _kernel?.onLockControl(false);
    // 只做 pop。全屏标志/方向/系统栏的复位由发起 push 的内嵌视图续体
    // 在 pop 完成后执行（其已按 kernelHolder 现值复位「当前内核」）；
    // 此处若立即复位标志，pop 渐隐 200ms 内控制层会跳变内嵌形态
    onExit();
  }

  Widget _buildView(BuildContext context, PlayerKernel kernel) {
    // 弹幕层实时取值（2.1.26）：builder 非空时在 Obx 里调它取现值——
    // 进屏时匹配未完成是 null，匹配完成宿主 danmakuHasItems 翻转即重建
    // 配置，弹幕层挂载、顶栏开关同步由灰变亮；builder 为空的老宿主
    // 走静态快照，逐字节不变
    Widget view(Widget? danmu) => KeyedSubtree(
      // 内核实例作 key：换面时旧视图 State 整体重建，杜绝旧 State 残留
      key: ValueKey(kernel),
      child: buildKernelView(
        kernel,
        KernelViewConfig(
          title: title,
        scene: scene,
        onExitFullscreen: _exitFullScreen,
        onPrevEpisode: onPrevEpisode,
        onNextEpisode: onNextEpisode,
        episodeLabel: episodeLabel,
        episodeIndex: episodeIndex,
        episodeTotal: episodeTotal,
        hasPrevEpisode: hasPrevEpisode,
        hasNextEpisode: hasNextEpisode,
        onShowEpisodes: onShowEpisodes,
        qualities: qualities,
        qualityIndex: qualityIndex,
        onQualityChanged: onQualityChanged,
        headSkip: headSkip,
        tailSkip: tailSkip,
        onEditSkip: onEditSkip,
        onRecordIntroSkip: onRecordIntroSkip,
        onRecordOutroSkip: onRecordOutroSkip,
        onClearIntroSkip: onClearIntroSkip,
        onClearOutroSkip: onClearOutroSkip,
        headSkipRx: headSkipRx,
        tailSkipRx: tailSkipRx,
        onSpeedChanged: onSpeedChanged,
        onEnterPip: onEnterPip,
        danmuWidget: danmu,
        externalSub: externalSub,
        repeatIcon: repeatIcon,
        repeatLabel: repeatLabel,
        onCycleRepeat: onCycleRepeat,
        onSwipeEpisode: onSwipeEpisode,
        coverUrl: coverUrl,
        sheets: sheets,
        showParserButton: showParserButton,
        onParserTap: onParserTap,
        onKernelPick: onKernelPick,
        // 刷剧 chrome 在此（内核换面重建路径）构造：宿主 builder 拿到的
        // kernel 参数即当前内核，chrome 内部仍走 kernelHolder 读实时值
        customChrome: customChromeBuilder?.call(context, kernel),
        ),
      ),
    );
    final builder = danmuWidgetBuilder;
    if (builder == null) return view(danmuWidget);
    return Obx(() => view(builder()));
  }

  @override
  Widget build(BuildContext context) {
    final body = kernelHolder == null
        // 未注入观察源的宿主：静态全屏页（旧行为）
        ? _buildView(context, initialKernel)
        : Obx(() {
            final k = kernelHolder!.value;
            return k == null
                ? const SizedBox.shrink()
                : _buildView(context, k);
          });
    return PopScope(
      // 接管系统返回：didPop=false 时（含 300ms 防抖窗内的第二次请求）
      // 走 _exitFullScreen 手动放行或吞掉，杜绝连按穿透 pop 宿主页
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // 锁定态：BACK=解锁、不退全屏——与 player_kernel
        // .onPopInvokedWithResult 的既有语义对齐（本页 PopScope 曾绕过
        // 它直通 _exitFullScreen，锁定形同虚设，真机实锤）
        final k = _kernel;
        if (k != null && k.controlsLock.value) {
          k.onLockControl(false);
          return;
        }
        _exitFullScreen();
      },
      child: Scaffold(backgroundColor: Colors.black, body: body),
    );
  }
}
