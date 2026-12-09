import 'dart:math' as math;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/shared/file_browser_content.dart';
import 'package:ds_player/common/widgets/paged.dart';
import 'package:ds_player/common/widgets/scroll_top_button.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/widgets/vod_grid.dart';
import 'package:ds_player/utils/tv_keys.dart';
import 'package:flutter/services.dart' show KeyDownEvent;
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 分页网格滚动区的组合组件（AUDIT §G1/G2/M11/K1）：home/vod/folder/
/// self_search 四页逐字重复的「RefreshIndicator + LoadMoreGate +
/// CustomScrollView + 骨架/空态 + VodGridSliver + LoadMoreFooter +
/// ScrollTopButton + 回顶 worker」样板收敛于此，页内只剩头部/专属 sliver。
///
/// 组件自管 ScrollController/LoadMoreGate/回顶监听的生命周期（原各页
/// dispose 三件套漏一处即泄漏）；切分类/筛选的回顶经
/// [PagedController.scrollResetSignal] 自动接线。
class PagedVodScrollView extends StatefulWidget {
  const PagedVodScrollView({
    super.key,
    required this.controller,
    this.onTap,
    this.extraSlivers,
    this.emptyText,
    this.emptyIcon = Icons.inbox_outlined,
    this.emptyFillRemaining = false,
    this.emptyAction,
    this.loadingPlaceholder,
    this.firstCardFocusNode,
    this.browserMode = false,
    this.browseState,
    this.browserOnMenu,
    this.onFocusCard,
    this.autoWideCards = false,
  });

  final PagedController<T4Vod> controller;

  /// 网格条目点击
  final ValueChanged<T4Vod>? onTap;

  /// 焦点海报回调（详情预取：焦点落到卡片上时触发；null = 不预取）
  final ValueChanged<T4Vod>? onFocusCard;

  /// 首卡焦点节点（TV/横屏专用：切分类/筛选/首次进页焦点落网格首卡而非
  /// 筛选左栏首 chip——OK 误改筛选且到网格绕 10+ 键，2026-09-25 评估拍板）。
  /// null = 不参与（竖屏/首页不传）
  final FocusNode? firstCardFocusNode;

  /// 网格之前的专属 sliver（如首页「正在热播」横滑行），随宿主 build 重建
  final List<Widget> Function(BuildContext context)? extraSlivers;

  /// 空态文案（非 null 且列表空且非加载中时显示 [EmptyState]）；
  /// 不传保持原行为（空网格 + footer）
  final String? emptyText;

  final IconData emptyIcon;

  /// 空态占满视口剩余空间（folder 目录空态形态）
  final bool emptyFillRemaining;

  /// 空态下方的动作按钮（2.1.19：首页空源「刷新」）；null = 只有文案
  final Widget? emptyAction;

  /// 首屏加载占位（null = 默认骨架屏）；条件切换即销毁
  final Widget? loadingPlaceholder;

  /// 文件浏览器式源呈现（docs/ui/FOLDER-UI-REDESIGN.md）：true 时骨架/
  /// 内容 sliver 换文件行形态（路径层+工具层由页面侧 FileBrowserScaffold
  /// 提供），其余（刷新/翻页/回顶/焦点接线）不变
  final bool browserMode;
  final FileBrowseState? browseState;

  /// 行上菜单键（TV：弹「视图与排序」面板）
  final VoidCallback? browserOnMenu;

  /// 横图卡片自动排版透传 VodGridSliver（分类页开；首页/文件夹/搜索不动）
  final bool autoWideCards;

  @override
  State<PagedVodScrollView> createState() => _PagedVodScrollViewState();
}

class _PagedVodScrollViewState extends State<PagedVodScrollView> {
  PagedController<T4Vod> get controller => widget.controller;

  final ScrollController _scrollController = ScrollController();
  late final LoadMoreGate _loadMoreGate = LoadMoreGate(
    controller.loadMore,
    endHint: ScrollEndHint(() => !controller.hasNext),
  );

  /// 网格边缘滚动翻页的事件节点（TV，2026-10-07 用户实锤）：不持焦
  /// （canRequestFocus=false）只接子树冒泡的 ↑↓——焦点走到可视网格末行时
  /// SDK 遍历在缓存外找不到候选（末页数据未加载/列表到底），焦点原地
  /// 不动 → 滚动哨兵也不触发 → 翻页死锁。这里在放行 SDK 前先滚一屏并把
  /// 触底 loadmore 兜底触发，下一按自然走新露出的行
  final FocusNode _scrollKeyNode = FocusNode(canRequestFocus: false);

  /// 切分类/筛选成功后回顶（controller 信号 → 组件执行滚动，分层不破）。
  /// worker 必须 initState 注册——late final/字段初始化器是惰性求值，
  /// 无人读取则 ever 永不注册（首页冷启动同款实锤，勿改回）
  Worker? _scrollResetWorker;
  bool _pendingGridFocus = false;
  Worker? _gridFocusArmWorker;
  Worker? _gridFocusWorker;

  /// 网格内 ↑↓ 自算遍历 + 边缘滚动翻页（TV，2026-10-07 阅读助手源实锤）：
  /// - **↓↑ 困在滚动区**：SDK 几何遍历会把左下方/上方的筛选栏、分类 chips
  ///   当成候选（末行短行时必现）——焦点被吸出网格后翻页永远无法触发；
  /// - 域内正下方/正上方无候选（数据末行）时滚一屏并兜底 loadmore，
  ///   postFrame 重试移焦到新露出的行；hasNext=false 且真到底 → 原地不动。
  /// - ←→ 不拦：保持与筛选左栏/分类行几何互通。
  KeyEventResult _onScrollKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final down = TvKeys.isDown(key);
    final up = TvKeys.isUp(key);
    if (!down && !up) return KeyEventResult.ignored;
    if (!_scrollController.hasClients) return KeyEventResult.ignored;
    final cur = FocusManager.instance.primaryFocus;
    if (cur == null || cur.context == null) return KeyEventResult.ignored;
    // 焦点不在滚动区子树（分类 chips/头部控件）时不接管，放行 SDK
    if (!cur.ancestors.contains(_scrollKeyNode)) return KeyEventResult.ignored;
    final target = _findVerticalNeighbor(cur, down: down);
    if (target != null) {
      target.requestFocus();
      return KeyEventResult.handled;
    }
    // 域内无下一候选：还能滚/能翻页 → 滚一屏 + postFrame 重试移焦；
    // 真到顶/底（无下一页）→ 放行 SDK 几何遍历（↑ 顶出域到分类行）
    final pos = _scrollController.position;
    final canScroll = down
        ? pos.pixels < pos.maxScrollExtent - 4
        : pos.pixels > 4;
    if (canScroll || (down && controller.hasNext)) {
      final box = context.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        _scrollByViewport(
          pos,
          down ? box.size.height * 0.85 : -box.size.height * 0.85,
        );
        // 翻页兜底必须在滚动之外：内容不满一屏（maxScrollExtent=0，男生
        // 分类首屏实锤）或已在底时 _scrollByViewport 会短路 return，放在
        // 里面永远轮不到——↓ 无下一候选 + hasNext 就直接翻页
        if (down && controller.hasNext && controller.loadMoreState.value == 0) {
          controller.loadMore();
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final now = FocusManager.instance.primaryFocus;
          if (!mounted || now == null) return;
          _findVerticalNeighbor(now, down: down)?.requestFocus();
        });
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 滚动区子树内找 from 正下/正上方最近的可焦节点：列对齐（x 重叠带）
  /// 优先，无对齐项取「dy + 横向偏离」加权的最近者
  FocusNode? _findVerticalNeighbor(FocusNode from, {required bool down}) {
    FocusNode? best;
    double bestScore = double.infinity;
    final r = from.rect;
    for (final n in _scrollKeyNode.descendants) {
      if (n == from || !n.canRequestFocus || n.context == null) continue;
      final ro = n.context!.findRenderObject();
      if (ro is! RenderBox || !ro.hasSize) continue;
      final nr = n.rect;
      if (down ? nr.top < r.bottom - 4 : nr.bottom > r.top + 4) continue;
      final dy = down ? nr.top - r.bottom : r.top - nr.bottom;
      if (dy < -4) continue;
      final aligned = nr.left < r.right - 4 && nr.right > r.left + 4; // x 重叠带
      final score = aligned
          ? dy
          : dy + 800 + (nr.center.dx - r.center.dx).abs();
      if (score < bestScore) {
        bestScore = score;
        best = n;
      }
    }
    return best;
  }

  void _scrollByViewport(ScrollPosition pos, double delta) {
    final target = (pos.pixels + delta).clamp(0.0, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() < 1) return;
    pos.animateTo(
      target,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
    // animateTo 的 ScrollNotification 会驱动 LoadMoreGate 哨兵，但目标
    // 未必到触底阈值——到底部附近时直接兜底翻页（loadMore 自带防重）
    if (delta > 0 &&
        controller.hasNext &&
        controller.loadMoreState.value == 0 &&
        target >= pos.maxScrollExtent - 100) {
      controller.loadMore();
    }
  }

  @override
  void initState() {
    super.initState();
    _scrollResetWorker = ever<int>(
      controller.scrollResetSignal,
      (_) {
        if (_scrollController.hasClients) {
          _scrollController.animateTo(
            0,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOut,
          );
        }
      },
    );
    // 首卡抢焦：切分类/筛选信号置位 → list 到达消费一次 postFrame 抢焦。
    // 加载更多（list 追加）不置位不抢，浏览中焦点不跳顶
    _gridFocusArmWorker = ever<int>(
      controller.scrollResetSignal,
      (_) {
        if (widget.firstCardFocusNode != null) _pendingGridFocus = true;
      },
    );
    _gridFocusWorker = ever(controller.list, (_) {
      if (!_pendingGridFocus) return;
      _consumeGridFocus();
    });
    // 首次进页同样落首卡（切分类信号只在切换时发）
    if (widget.firstCardFocusNode != null) {
      _pendingGridFocus = true;
      // list 已就绪（controller 是常驻单例、数据先于本 State 填充）时
      // ever(list) 不会再触发——postFrame 补一次消费，否则置位悬空、
      // 首进 tab 首卡不抢焦（2026-10-07 阅读助手真机实锤）
      WidgetsBinding.instance.addPostFrameCallback((_) => _consumeGridFocus());
    }
  }

  /// 消费首卡抢焦置位（node 未挂树/骨架期不消费，等下一次 list 通知再试）
  void _consumeGridFocus() {
    final n = widget.firstCardFocusNode;
    if (!mounted || n == null || !n.canRequestFocus) return;
    _pendingGridFocus = false;
    n.requestFocus();
  }

  @override
  void dispose() {
    _gridFocusArmWorker?.dispose();
    _gridFocusWorker?.dispose();
    _scrollResetWorker?.dispose();
    _loadMoreGate.dispose();
    _scrollKeyNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        RefreshIndicator(
          onRefresh: controller.reload,
          child: NotificationListener<ScrollNotification>(
            onNotification: _loadMoreGate.onNotification,
            child: Focus(
              focusNode: _scrollKeyNode,
              onKeyEvent: _onScrollKey,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  return CustomScrollView(
                    controller: _scrollController,
                    physics: const AlwaysScrollableScrollPhysics(),
                    scrollCacheExtent: vodCacheExtent(
                      MediaQuery.sizeOf(context).width,
                    ),
                    slivers: [
                      ...?widget.extraSlivers?.call(context),
                      // 首屏/换源（无旧内容可留）→ 骨架屏；切分类/筛选 → 保留旧
                      // 列表，数据回来 list.value 更新自然刷新，不再整页空白
                      Obx(() {
                        if (controller.list.isEmpty &&
                            controller.loading.value) {
                          // 宿主自定义首屏占位（首页/点播页动图）优先（浏览器
                          // 模式除外——文件行骨架是路径层 UI 的组成部分）：
                          // 高度=滚动区精确高（外层 LayoutBuilder 的 Expanded
                          // 高）相对居中。勿改回 SliverFillRemaining——TV/横屏
                          // 布局下 Null check 崩溃整帧废弃（2026-09-29 盒子实锤）
                          final ph = widget.loadingPlaceholder;
                          if (ph != null && !widget.browserMode) {
                            return SliverToBoxAdapter(
                              child: SizedBox(
                                height: math.max(160.0, constraints.maxHeight),
                                child: Center(child: ph),
                              ),
                            );
                          }
                          return SliverToBoxAdapter(
                            child: widget.browserMode
                                ? const SizedBox(
                                    height: 600,
                                    child: FileBrowserSkeleton(),
                                  )
                                : VodSkeletonGrid.fromWidth(
                                    constraints.maxWidth,
                                  ),
                          );
                        }
                        if (widget.emptyText != null &&
                            controller.list.isEmpty) {
                          return widget.emptyFillRemaining
                              ? SliverFillRemaining(
                                  child: EmptyState(
                                    widget.emptyText!,
                                    icon: widget.emptyIcon,
                                    action: widget.emptyAction,
                                  ),
                                )
                              : SliverToBoxAdapter(
                                  child: Padding(
                                    padding: const EdgeInsets.all(40),
                                    child: EmptyState(
                                      widget.emptyText!,
                                      icon: widget.emptyIcon,
                                      action: widget.emptyAction,
                                    ),
                                  ),
                                );
                        }
                        if (widget.browserMode && widget.browseState != null) {
                          return FileBrowserSliver(
                            items: controller.list,
                            state: widget.browseState!,
                            onTap: widget.onTap ?? (_) {},
                            firstCardFocusNode: widget.firstCardFocusNode,
                            onMenu: widget.browserOnMenu,
                          );
                        }
                        return VodGridSliver(
                          firstCardFocusNode: widget.firstCardFocusNode,
                          items: controller.list,
                          onTap: widget.onTap ?? (_) {},
                          onFocusCard: widget.onFocusCard,
                          autoWideCards: widget.autoWideCards,
                        );
                      }),
                      Obx(
                        () => LoadMoreFooter(
                          state: controller.loadMoreState.value,
                          hasNext: controller.hasNext,
                          showEndHint:
                              !controller.loading.value &&
                              controller.list.isNotEmpty,
                          onRetry: controller.retryLoadMore,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
        Positioned(
          right: 12,
          bottom: 12,
          child: ScrollTopButton(controller: _scrollController),
        ),
      ],
    );
  }
}
