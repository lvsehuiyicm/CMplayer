import 'dart:math' as math;

import 'package:ds_player/common/density.dart';
import 'package:ds_player/plugin/player_kernel/models/data_status.dart';
import 'package:ds_player/plugin/player_kernel/models/play_status.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_progress_bar.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_top_bar.dart'
    show toggleDanmakuOf;
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 刷剧模式的页面级 chrome（docs/ui/BINGE-WATCH-DESIGN.md §四）：
/// 顶栏（返回/集数/倍速/更多）+ 右侧动作列（收藏/弹幕/分享/更多）
/// + 底部信息区（片名/副行/进度条/选集胶囊）+ 暂停态 + 长按倍速 OSD。
///
/// 只做布局与回调，不 import 宿主 `pages/*`：数据/动作全部经构造参数注入；
/// 显隐直接读 `kernel.showControls`（与标准控制层同源，单击/自动隐藏语义
/// 零改动）。本层与 `KernelControlLayer` 二选一（customChrome 非空时标准
/// 层整层不挂载），所以这里必须自带标准层原有的暂停指示与长按 OSD。
///
/// 响应式纪律：`kernelHolder` / 各 getter 都取**当前值**——全屏中原位换内核
/// 或切集后 chrome 不重建，快照会停在旧数据（同「MPV 字幕永不渲染」型坑）；
/// 所有读 Rx 的 getter 必须在 Obx 同步段调用，不得在回调期读。
class BingeChromeLayer extends StatefulWidget {
  const BingeChromeLayer({
    super.key,
    required this.kernel,
    required this.kernelHolder,
    required this.title,
    required this.movieTitle,
    required this.subtitle,
    required this.episodesLabel,
    required this.onBack,
    required this.onSpeedTap,
    required this.onMoreTap,
    required this.onFavTap,
    required this.isFavorite,
    required this.danmakuState,
    this.onDanmakuListTap,
    required this.onShareTap,
    required this.onEpisodesTap,
    required this.onPrev,
    required this.onNext,
    required this.onFullscreenTap,
    required this.headSkip,
    required this.tailSkip,
    this.autoExitReason,
  });

  /// 进屏时的内核（kernelHolder 为空时的静态兜底）
  final PlayerKernel kernel;

  /// 宿主当前内核观察源：换内核后 chrome 不重建，取值一律走它
  final Rx<PlayerKernel?>? kernelHolder;

  /// 顶栏集数标题 getter（宿主按 §4.7 规则算好；切集即时刷新）
  final String Function() title;

  /// 底部片名 getter
  final String Function() movieTitle;

  /// 底部副行 getter（第N集 · 全M集 · 已完结 · 线路）
  final String Function() subtitle;

  /// 选集胶囊文案 getter（选集 · 已完结 · 全N集）
  final String Function() episodesLabel;

  /// 退出（= KernelFullscreenPage._exitFullScreen，含防抖/锁定语义）
  final VoidCallback onBack;
  final VoidCallback onSpeedTap;
  final VoidCallback onMoreTap;
  final VoidCallback onFavTap;

  /// 收藏态 getter（防快照：详情页收藏按钮与 chrome 双向一致）
  final bool Function() isFavorite;

  /// 弹幕三态 getter：null=当前源无弹幕（2.1.24 起仍显示，点它打开弹幕
  /// 列表手动搜索；onDanmakuListTap 为空时才隐藏）、true=开、false=关
  final bool? Function() danmakuState;

  /// 无弹幕源时弹幕钮的打开列表回调（2.1.24 常驻）；null = 无数据时隐藏
  final VoidCallback? onDanmakuListTap;

  final VoidCallback onShareTap;
  final VoidCallback onEpisodesTap;
  final VoidCallback onPrev;
  final VoidCallback onNext;

  /// 「全屏观看」（横屏视频专用，红果实截）：退刷剧 → 标准全屏（横屏 +
  /// 标准控制栏）。竖屏视频不显示该入口（本身已满宽）
  final VoidCallback onFullscreenTap;

  final int headSkip;
  final int tailSkip;

  /// 自动退出判据（T4 边界降级）：非 null = 立即回详情并 toast 该文案
  final String? Function()? autoExitReason;

  @override
  State<BingeChromeLayer> createState() => _BingeChromeLayerState();
}

class _BingeChromeLayerState extends State<BingeChromeLayer> {
  /// 播放器层既有强调色（顶栏弹幕开态同款；勿换 AppColors.primary——
  /// 播放器层与页面层是两套语言，docs/ui/BINGE-WATCH-DESIGN.md §4.8）
  static const _accent = Color(0xFF1677FF);
  static const _btnBg = Color(0x61000000); // 38%
  static const _pillBg = Color(0x6B000000); // 42%

  /// 自动退出只触发一次（Obx 每帧重建都会重新求值判据）
  bool _autoExiting = false;

  /// 内核切换监听（pinControls 需随新内核重新置位）
  Worker? _pinWorker;

  PlayerKernel get _kernel => widget.kernelHolder?.value ?? widget.kernel;

  @override
  void initState() {
    super.initState();
    // 控制栏常显（红果式）：刷剧 chrome 挂载期置位，卸载即复位。
    // 分两步写，缺一不可：
    // ① pinControls 是普通 bool，同步置位安全（只是让 hideTaskControls
    //    不再排自动隐藏定时器）；
    // ② showControls 是 Rx，**必须等首帧结束再写**——initState 在父级
    //    build 期执行（element mount 就在 inflate 过程中），同步写会让
    //    正在构建的 Obx 被标脏 → 整屏红屏（2026-10-18 真机实锤：预览
    //    视频还在加载时点「刷剧」按钮必现 2s 内红屏）
    _kernel.pinControls = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _kernel.controls = true;
    });
    _pinWorker = ever<PlayerKernel?>(
      widget.kernelHolder ?? Rx<PlayerKernel?>(widget.kernel),
      (k) {
        // 全屏中原位换内核：新内核实例是新建的，pinControls 必须重新置位。
        // 同样拆两步：普通字段同步、Rx 写排到帧后（换面时正处在 build 期）
        if (k == null) return;
        k.pinControls = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          k.controls = true;
        });
      },
    );
    UiActions.bindScope('binge', {
      'binge.back': widget.onBack,
      'binge.title': () => SmartDialog.showToast(widget.title()),
      'binge.speed': widget.onSpeedTap,
      'binge.fav': widget.onFavTap,
      'binge.danmaku': () => toggleDanmakuOf(_kernel),
      'binge.share': widget.onShareTap,
      'binge.more': widget.onMoreTap,
      'binge.episodes': widget.onEpisodesTap,
      // 全屏观看（仅横屏视频显示；自动化恒注册，竖屏点它无入口）
      'binge.fullscreen': widget.onFullscreenTap,
      // 收起控制栏（红果式清屏钮）
      'binge.hide_chrome': () => _kernel.controls = false,
      // 进度条是拖拽控件，自动化无坐标语义：注册为「快进 30s」冒烟动作，
      // 验证进度链路（seek → position Rx → 进度条重绘）活着
      'binge.progress': () => _kernel.onForward(const Duration(seconds: 30)),
      'binge.prev': widget.onPrev,
      'binge.next': widget.onNext,
    });
  }

  @override
  void dispose() {
    // 卸载刷剧 chrome（退出刷剧/页面销毁）：复位常显标志，标准形态的
    // 自动隐藏语义回归。内核是单例，换过内核时逐个都清
    _pinWorker?.dispose();
    _pinWorker = null;
    _kernel.pinControls = false;
    UiActions.unbindOwner('binge');
    super.dispose();
  }

  /// 边界自动退出（T4）：阅读形态 / 音乐接管 / 投屏接管发生时 chrome
  /// 不再成立——回详情页并说明原因。post-frame 调度，不在 build 期 pop
  void _scheduleAutoExit(String reason) {
    if (_autoExiting) return;
    _autoExiting = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      SmartDialog.showToast(reason);
      widget.onBack();
    });
  }

  @override
  Widget build(BuildContext context) {
    final k = _kernel;
    return LayoutBuilder(
      builder: (context, cons) => Obx(() {
        // 无条件读 Rx（showControls 驱动整层显隐，短路会让 Obx 零依赖红屏）
        final visible = k.showControls.value && !k.controlsLock.value;
        final reason = widget.autoExitReason?.call();
        if (reason != null) _scheduleAutoExit(reason);
        return AnnotatedRegion<SystemUiOverlayStyle>(
          // 刷剧页恒黑底（视频 letterbox 黑边 + 黑渐变）：系统状态栏保持
          // 常显（对标红果，2026-10-18 用户要求），图标必须是浅色——
          // 壳子默认按主题给深色图标，落在黑底上看不见。全屏页是独立
          // 路由且每帧 paint，本声明在刷剧期内持续生效；退出时由进屏
          // 续体 recoverSystemBarsToShellDefault 按主题纠正回来
          value: const SystemUiOverlayStyle(
            statusBarColor: Color(0x00000000),
            statusBarIconBrightness: Brightness.light,
            statusBarBrightness: Brightness.dark,
            // 导航栏不动：刷剧页仍走系统手势条，颜色留给壳子默认
          ),
          child: Stack(
            children: [
            // chrome 主体（顶栏/动作列/底部信息）：160ms 淡入淡出
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !visible,
                child: ExcludeFocus(
                  excluding: !visible,
                  child: AnimatedOpacity(
                    opacity: visible ? 1 : 0,
                    duration: const Duration(milliseconds: 160),
                    child: _chrome(context, cons, k),
                  ),
                ),
              ),
            ),
            // 暂停指示（§4.5）：标准层「仅 TV」的规则在刷剧皮肤里放宽——
            // 沉浸页没有底栏暂停钮，触摸形态也需要中央播放态。
            // 必须排除加载态：换集时 setDataSource 会把 playerStatus 置
            // paused 且 dataStatus=loading，若不排除，切集瞬间黑屏上会
            // 冒出一个大播放钮（真机录屏实锤，红果那种连刷不应出现）
            Positioned.fill(
              child: Obx(() {
                final loading = k.dataStatus.value == DataStatus.loading;
                final paused =
                    k.playerStatus.value == PlayerStatus.paused &&
                        !loading;
                final controlsVisible = k.showControls.value &&
                    !k.controlsLock.value;
                if (!paused || controlsVisible) {
                  return const SizedBox.shrink();
                }
                return Center(
                  child: GestureDetector(
                    onTap: k.replayOrToggle,
                    child: Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        color: const Color(0x5C000000),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.32),
                        ),
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 38,
                      ),
                    ),
                  ),
                );
              }),
            ),
            // 长按 3x OSD（标准层同款规格；文案取实时播放倍速）
            Positioned.fill(
              child: Obx(() {
                final boosting = k.longPressStatus.value;
                // playbackSpeed 必须无条件读：加压态 basePlaybackSpeed 走
                // 非 Rx 快照，零依赖会让本 Obx 红屏（同款实锤范式）
                final live = k.playbackSpeed;
                if (!boosting) return const SizedBox.shrink();
                return IgnorePointer(
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        // 背景降到 55%（原 72%）：长按倍速是瞬时提示，
                        // 不该大面积压住画面（2026-10-18 用户要求）
                        color: const Color(0x8C16161A),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.12),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.fast_forward,
                            color: Colors.white,
                            size: 28,
                          ),
                          const SizedBox(width: 12),
                          Text(
                            '${live}X 倍速播放',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ),
          ],
          ),
        );
      }),
    );
  }

  Widget _chrome(
    BuildContext context,
    BoxConstraints cons,
    PlayerKernel k,
  ) {
    final topInset = MediaQuery.paddingOf(context).top;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Stack(
      children: [
        // 顶部渐变：0 → 26%，黑 62% → 透明
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: cons.maxHeight * 0.26,
          child: const IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x9E000000), Colors.transparent],
                ),
              ),
            ),
          ),
        ),
        // 底部渐变：下 48% 区域，透明 → 黑 78%
        Positioned(
          bottom: 0,
          left: 0,
          right: 0,
          height: cons.maxHeight * 0.48,
          child: const IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Color(0xC7000000)],
                ),
              ),
            ),
          ),
        ),
        // 「⛶ 全屏观看」：紧跟视频画面下缘居中（红果实截位置，2026-10-18
        // 两次修正——此前误放在底部控制区，实际属于画面下方的留白处）。
        // 仅横屏视频（!isVertical）显示；竖屏内容本身已满宽，无需入口。
        // videoAspect 是普通 getter（非 Rx），故用 ValueListenableBuilder
        // 之外的兜底方式：比例未知按 16:9，且该行本身仅在横屏视频下出现，
        // 比例在首次出画后即稳定，不需要响应式跟随
        Positioned(
          top: _videoBottomOf(cons, k.videoAspect) + 10,
          left: 0,
          right: 0,
          child: Obx(() {
            if (k.isVertical.value) return const SizedBox.shrink();
            return Center(child: _fullscreenWatchEntry());
          }),
        ),
        // 顶栏：返回 / 集数 / 倍速 / 更多
        Positioned(
          top: topInset,
          left: Ds.sp5,
          right: Ds.sp5,
          child: SizedBox(
            height: 44,
            child: Row(
              children: [
                _tapBox(Icons.arrow_back_ios_new, widget.onBack),
                Ds.gapH4,
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => SmartDialog.showToast(widget.title()),
                    child: Text(
                      widget.title(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: Ds.fsHead,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
                Ds.gapH8,
                _speedPill(k),
                Ds.gapH8,
                _tapBox(Icons.more_vert, widget.onMoreTap),
              ],
            ),
          ),
        ),
        // 右侧动作列 + 底部信息区
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(right: Ds.sp5),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: _actionColumn(k),
                ),
              ),
              Ds.gapV8,
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Ds.sp6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.movieTitle(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: Ds.fsHead,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: Ds.sp1),
                    Text(
                      widget.subtitle(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: Ds.fsCaption,
                        color: Color(0xB8FFFFFF),
                      ),
                    ),
                  ],
                ),
              ),
              // 进度条：复用共享控件（含时间/片头片尾区段），只调外边距
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Ds.sp3),
                child: KernelProgressBar(
                  kernel: k,
                  headSkip: widget.headSkip,
                  tailSkip: widget.tailSkip,
                ),
              ),
              const SizedBox(height: Ds.sp2),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Ds.sp6),
                // 选集胶囊 + 收起控制栏钮（红果式：控制栏常显，收起是显式
                // 动作而不是等自动隐藏）
                child: Row(
                  children: [
                    Expanded(child: _episodesCapsule()),
                    const SizedBox(width: Ds.sp4),
                    _hideChromeButton(k),
                  ],
                ),
              ),
              SizedBox(height: bottomInset + Ds.sp5),
            ],
          ),
        ),
      ],
    );
  }

  /// 「全屏观看」入口（红果实截）：图标是**手机旋转/横竖屏切换**语义
  /// （`Icons.screen_rotation`，一个倾斜手机 + 旋转箭头），不是扩角括号、
  /// 也不是方框箭头；文字 12 号 白 62%（2026-10-18 用户两次实截纠正）
  Widget _fullscreenWatchEntry() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onFullscreenTap,
      child: const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.screen_rotation,
              size: 16,
              color: Color(0x9EFFFFFF),
            ),
            SizedBox(width: 6),
            Text(
              '全屏观看',
              style: TextStyle(fontSize: Ds.fsBody, color: Color(0x9EFFFFFF)),
            ),
          ],
        ),
      ),
    );
  }

  /// 视频画面底边 Y 坐标（竖屏容器里横屏视频是居中 letterbox）：
  /// 画面高 = min(可用宽 / 比例, 可用高)，据此算下缘，让「全屏观看」
  /// 紧贴画面下缘而不是浮在控制区。比例未知时按 16:9 兜底
  double _videoBottomOf(BoxConstraints cons, double? aspect) {
    final a = (aspect != null && aspect.isFinite && aspect > 0)
        ? aspect
        : 16 / 9;
    final w = cons.maxWidth;
    final h = cons.maxHeight;
    final videoH = math.min(w / a, h);
    return (h + videoH) / 2;
  }

  /// 顶栏 36×36 触摸壳（无 ink：播放器层黑底无需水波纹）
  Widget _tapBox(IconData icon, VoidCallback onTap) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox(
        width: 36,
        height: 36,
        child: Icon(icon, size: 22, color: Colors.white),
      ),
    );
  }

  /// 倍速入口：红果同款形态（2026-10-18 用户实截）——**裸图标 + 文字**，
  /// 无胶囊底色；图标用 `Icons.update`（环形箭头 + 时钟指针，即图里
  /// 倍速数值前那枚），文字小写 x。显示用户设定值（basePlaybackSpeed），
  /// 长按临时 3x 不污染
  Widget _speedPill(PlayerKernel k) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onSpeedTap,
      child: Padding(
        // 无底色块后靠 padding 撑出可点面积（顶栏行高 44，上下各 8）
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        child: Obx(() {
          // 无条件读 Rx 注册依赖（加压期 basePlaybackSpeed 不读 Rx，
          // 零依赖会让本 Obx 红屏）；now 仅作异常兜底（base 不应为 0）
          final now = k.playbackSpeed;
          final base = k.basePlaybackSpeed;
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.update, size: 18, color: Colors.white),
              const SizedBox(width: 5),
              Text(
                '${base == 0 ? now : base}x',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ],
          );
        }),
      ),
    );
  }

  Widget _actionColumn(PlayerKernel k) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Obx(
          () => _actionButton(
            widget.isFavorite() ? Icons.favorite : Icons.favorite_border,
            widget.onFavTap,
          ),
        ),
        Ds.gapV6,
        Obx(() {
          final state = widget.danmakuState();
          // 2.1.24 常驻：无弹幕源（null）也显示白字图标，点它打开弹幕
          // 列表手动搜索；有数据时照旧开/关切换
          if (state == null) {
            final openList = widget.onDanmakuListTap;
            if (openList == null) return const SizedBox.shrink();
            return _actionButton(Icons.subtitles, openList, on: false);
          }
          return _actionButton(
            Icons.subtitles,
            () => toggleDanmakuOf(k),
            on: state,
          );
        }),
        Ds.gapV6,
        _actionButton(Icons.share, widget.onShareTap),
        Ds.gapV6,
        _actionButton(Icons.more_horiz, widget.onMoreTap),
        // 不再有「上一集/下一集」小钮（2026-10-18 用户拍板删除）：
        // 切集已有中区上滑 + 选集胶囊两条路，动作列只留真实动作；
        // 且 isVertical 在部分竖屏源会被误判为 false，横屏兜底钮反而
        // 在竖屏短剧上多冒出两个无意义按钮
      ],
    );
  }

  Widget _actionButton(IconData icon, VoidCallback onTap, {bool? on}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: _btnBg,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Icon(
          icon,
          size: 22,
          color: on == true ? _accent : Colors.white,
        ),
      ),
    );
  }

  /// 选集胶囊：全宽 × 34 / 胶囊圆角 / 黑 42% + 白 12% 描边；
  /// 刷剧已满屏，不设全屏钮（要标准控制栏就退出刷剧回详情）
  Widget _episodesCapsule() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onEpisodesTap,
      child: Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: _pillBg,
          borderRadius: BorderRadius.circular(Ds.rCapsule),
          border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                widget.episodesLabel(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: Colors.white),
              ),
            ),
            const Icon(
              Icons.keyboard_arrow_up,
              size: 18,
              color: Colors.white,
            ),
          ],
        ),
      ),
    );
  }

  /// 收起控制栏（红果式「清屏」钮，2026-10-18 用户要求）：控制栏在刷剧
  /// 模式常显、不自动隐藏，隐藏只由本钮触发。点后 chrome 淡出，画面全屏
  /// 可专注观看；再点画面任意处唤回（pinControls 下 tap 只唤出不隐藏）
  Widget _hideChromeButton(PlayerKernel k) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => k.controls = false,
      child: Container(
        width: 44,
        height: 34,
        decoration: BoxDecoration(
          color: _btnBg,
          borderRadius: BorderRadius.circular(Ds.r3),
        ),
        child: const Icon(
          Icons.visibility_off_outlined,
          size: 18,
          color: Colors.white,
        ),
      ),
    );
  }
}
