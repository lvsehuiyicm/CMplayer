import 'package:ds_player/utils/breakpoints.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/common/density.dart';
import 'package:ds_player/models/common/custom_tab.dart';
import 'package:ds_player/models/common/filter_display.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/shared/category_chips_bar.dart';
import 'package:ds_player/pages/shared/category_swipe.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/pages/shared/filter_bar.dart';
import 'package:ds_player/pages/shared/filter_panel.dart';
import 'package:ds_player/pages/shared/site_picker_sheet.dart';
import 'package:ds_player/common/widgets/source_icon.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/pages/shared/file_browser_content.dart';
import 'package:ds_player/pages/shared/vod_entry.dart';
import 'package:ds_player/pages/action/self_search_page.dart';
import 'package:ds_player/pages/action/global_action_sheet.dart';
import 'package:ds_player/common/widgets/vod_card.dart';
import 'package:ds_player/common/widgets/paged_vod_scroll_view.dart';
import 'package:ds_player/common/widgets/vod_card_layout_controller.dart';
import 'package:ds_player/pages/shared/vod_layout_sheet.dart';
import 'package:ds_player/pages/vod/vod_controller.dart';
import 'package:ds_player/pages/web/web_pane.dart';
import 'package:ds_player/pages/vod/widgets/push_sheet.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 点播页（放映手册版）：顶栏源下拉 + 桌面侧栏筛选/移动 sheet + 骨架屏 + 回顶钮。
/// [scope] 非空 = 特化标签页镜像（换源/收藏/历史收敛在过滤域内，
/// docs/ui/CUSTOM-NAV-TAB-DESIGN.md §三）；null = 现状全局行为零变化。
class VodPage extends StatefulWidget {
  const VodPage({super.key, this.scope});

  /// 特化 tab 作用域配置
  final CustomTabConfig? scope;

  @override
  State<VodPage> createState() => _VodPageState();
}

class _VodPageState extends State<VodPage> {
  /// 特化实例带 tag 注册（tab 删除/停用时 Get.delete(tag:)，红线 R4）；
  /// null scope 走默认注册（全局单例，现状）
  late final VodController controller = Get.put(
    VodController(scope: widget.scope),
    tag: widget.scope == null ? null : 'custom-tab:${widget.scope!.id}',
  );

  /// 页内 UiActions/chips 键控域：特化 tab 加后缀防与全局 vod 实例冲突
  /// （id 冲突先注册者优先，复用会被全局实例吞掉）
  String get _scopeId =>
      widget.scope == null ? 'vod' : 'vod.custom.${widget.scope!.id}';

  /// 网格首卡焦点节点（基座消费：切分类/进页抢焦，生命周期归本页）
  final FocusNode _vodGridFirstNode = FocusNode(debugLabel: 'vodGridFirst');

  /// 文件浏览器式源共享态（docs/ui/FOLDER-UI-REDESIGN.md §4.2：
  /// 排序会话级，视图持久化在 Pref；源间共享一个偏好键）
  final FileBrowseState _browse = FileBrowseState();

  @override
  void initState() {
    super.initState();
    // 筛选显示方式切换 → 整页重建（筛选行显隐 + 顶栏按钮/漏斗互斥同帧
    // 对齐）。常驻缓存页不随 Pref 变化重建，必须显式订阅（2026-10-16
    // 真机实锤：切回弹层后筛选行残留，切 tab 才消失）
    filterDisplayNotifier.addListener(_onFilterDisplayChanged);
    // 推送入口语义 id（DebugAutomation `tap vod.push`；特化 tab 域加后缀
    // 不与全局 vod 实例抢 id，全局形态 id 逐字节不变）
    UiActions.bindScope(_scopeId, {
      '$_scopeId.push': () => showPushSheet(context),
      '$_scopeId.actions': () => showGlobalActions(context),
      '$_scopeId.retry': controller.reload,
      '$_scopeId.pick_site': _pickSite,
      '$_scopeId.fav': _openFavorite,
      '$_scopeId.history': _openHistory,
      // 方案 2 重置筛选（分类行重置钮；有已选时可见）
      '$_scopeId.reset_filter': _resetFilters,
      // 左右滑切分类的语义入口（真机自动化禁坐标盲点，与手势同一条链）
      '$_scopeId.swipe_next': () => _swipeCategory(true),
      '$_scopeId.swipe_prev': () => _swipeCategory(false),
    });
  }

  void _onFilterDisplayChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _vodGridFirstNode.dispose();
    filterDisplayNotifier.removeListener(_onFilterDisplayChanged);
    UiActions.unbindOwner('${_scopeId}_cats');
    UiActions.unbindOwner('${_scopeId}_filter');
    UiActions.unbindOwner(_scopeId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 背景图启用时页底透明透出壳子背景层（AppBackground）
      backgroundColor: AppBackground.scaffoldColor,
      body: SafeArea(
        bottom: false,
        child: Obx(() {
          // 错误态保留头部（源名称可点换源）与分类栏，只把列表区替换为
          // 错误卡——整页替换会让 py 引擎等错误盖住源头，无法换源脱困
          final error = controller.error.value;
          if (error.isNotEmpty) {
            return Column(
              children: [
                _sourceHeader(context),
                _categoryTabs(context),
                Expanded(child: ErrorRetry(error, onRetry: controller.reload)),
              ],
            );
          }
          // 同步段读值注册依赖（与 home_page 同款坑）：LayoutBuilder 的
          // builder 在布局阶段执行，在其中读 Rx 不注册——首帧筛选空
          // （home 未回来）读到 false 后，筛选填充也不再重建，TV/横屏
          // 筛选左栏永不出现（2026-10-07 阅读助手源真机实锤）
          final hasFilters = controller.filters.isNotEmpty;
          // Web 源判定（Obx 同步段读 currentSite）：命中时内容区整体
          // 让位 WebPane（Web 源设计 §五；与首页源独立——homeSite/vod 独立语义）
          final vodSite = controller.currentSite;
          final webVod = vodSite?.isWeb ?? false;
          return LayoutBuilder(
            builder: (context, constraints) {
              // 筛选常驻左栏（原型 02 .filt）：TV/横屏不做 bottom sheet——
              // 遥控器在弹层里选 chip 效率低；桌面宽屏沿用 220 档
              final showSidebar =
                  (constraints.maxWidth >= Bp.desktop || isLandscapeUiForm) &&
                  hasFilters;
              final content = webVod
                  ? WebPane(
                      // siteKey 键控：切源自动销毁重建（实例策略 §5.1）
                      key: ValueKey(vodSite!.key),
                      site: vodSite,
                      scope: 'vod',
                      // 特化 tab 语境透传：WebPane 内换源收敛在过滤域内
                      tabCfg: widget.scope,
                      // 默认全屏判定要它（首页/点播双 pane 常驻，只有可见
                      // 那个能自动进全屏，2026-10-19）
                      hostNavId: widget.scope == null
                          ? 'nav.vod'
                          : 'nav.custom.${widget.scope!.id}',
                    )
                  : _content(context, constraints);
              if (!showSidebar) return content;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: isLandscapeUiForm ? 168 : 220,
                    child: FilterPanel(
                      groups: controller.filters,
                      selection: controller.filterSelection,
                      onSelect: controller.setFilter,
                      onReset: controller.resetFilters,
                      isSidebar: true,
                    ),
                  ),
                  const VerticalDivider(width: 1, thickness: 1),
                  Expanded(child: content),
                ],
              );
            },
          );
        }),
      ),
    );
  }

  /// 内容列：固定头（源信息 + 分类 chips，透明透出背景层）+ 独立滚动区
  /// （进度条/网格/加载更多）+ 回顶钮。
  /// 头部在滚动视口之外——列表天然不会滚到头后面（穿透与不透背景的
  /// 两难由此消除：头可以完全透明，列表只在自己区域内滚）。
  /// loading 的响应域只在网格位：切分类时头部常驻不闪。
  Widget _content(BuildContext context, BoxConstraints constraints) {
    return Column(
      children: [
        _sourceHeader(context),
        _categoryTabs(context),
        // 常驻筛选行块（方案 2）：分类行正下方「每组一行」
        _filterBar(constraints),
        // 切换中细进度条：贴分类栏下方，仅切分类/筛选/刷新期间显示
        Obx(() {
          final switching = controller.loading.value;
          return SizedBox(
            height: 2,
            child: switching
                ? const LinearProgressIndicator(minHeight: 2)
                : null,
          );
        }),
        Expanded(
          // 左右滑切分类（2026-10-18 用户需求）：分类栏在顶部，手腕懒得抬，
          // 内容区中下部补一条拇指横滑通道——手指左滑 = 下一个分类。
          // 与手点 chip 同链（switchTab），到头不循环
          child: CategorySwipeDetector(
            onSwipe: _swipeCategory,
            // 文件浏览器式源（列表含 folder 条目，docs/ui/FOLDER-UI-REDESIGN.md
            // §三）：路径层+工具层+文件行形态；海报源零回归走原路径
            child: Obx(() {
              // 站点级记忆兜住纯文件目录（某分类出过 folder 条目即全源浏览器化）
              FileBrowserSites.markIfAny(siteKey, controller.list);
              final browser =
                  FileBrowserSites.contains(siteKey) ||
                  controller.list.any((v) => v.isFolder);
              final paged = PagedVodScrollView(
                controller: controller,
                onTap: _openVod,
                // TV/横屏切分类/进页焦点落首行/首卡（评估拍板，竖屏 null 不参与）
                firstCardFocusNode:
                    isLandscapeUiForm ? _vodGridFirstNode : null,
                browserMode: browser,
                browseState: _browse,
                browserOnMenu: () => showBrowseSortViewSheet(context, _browse),
                // 横图卡片自动排版（配置中心这类横图列表一排两个、图完整）
                autoWideCards: true,
                emptyText: browser ? '此目录为空' : null,
                emptyIcon: browser
                    ? Icons.folder_open_outlined
                    : Icons.inbox_outlined,
              );
              if (!browser) return paged;
              return FileBrowserScaffold(
                state: _browse,
                crumbs: [_currentCrumb()],
                statsText: _browserStats,
                child: paged,
              );
            }),
          ),
        ),
      ],
    );
  }

  /// 左右滑切分类（内容区手势，2026-10-18）：与手点 chip 同一条切换链
  /// （switchTab），到头不循环；滑完把选中 chip 滚进视野
  void _swipeCategory(bool next) {
    final hasRec = !controller.recommendHidden.value;
    final tabs = [
      if (hasRec) const T4Category(typeId: '', name: '推荐'),
      ...controller.classes,
    ];
    final target = categorySwipeTargetIndex(
      currentIndex: controller.chipIndex,
      count: tabs.length,
      next: next,
    );
    if (target == null) return;
    controller.switchTab(controller.tabIndexFromChip(target));
    // 下一帧再定位：chips 行随 tabIndex 重建，本帧目标 chip 可能还没
    // 布局出来（GlobalObjectKey 的 currentContext 为空则静默不滚动）
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => CategoryChipsBar.ensureChipVisible(_scopeId, target),
    );
  }

  /// 当前源 key（浏览器站点级记忆用；空 = 无源）
  String get siteKey => controller.currentSite?.key ?? '';

  /// 根目录层的单段路径（当前分类名；根层无层级可回退，无面包屑无 ↑）
  FileCrumb _currentCrumb() {
    final name = controller.tabIndex.value == 0
        ? '推荐'
        : controller.classes[controller.tabIndex.value - 1].name;
    return FileCrumb(name);
  }

  /// 统计文案（在 Obx 内调用，读 RxList 即响应）
  String _browserStats() {
    final items = controller.list.where(browserVisible).toList();
    final nFolder = items.where((v) => v.isFolder).length;
    return nFolder > 0
        ? '${items.length} 项 · $nFolder 个文件夹'
        : '${items.length} 项';
  }

  /// 网格条目点击：mergeList 源合并上下文（docs/t4/MERGE-LIST-DESIGN.md）——
  /// 点播页点条目一律透传 tid（'' = 推荐流合并，分类 tid = 对应分类合并），
  /// categoryName 作线路名后缀
  void _openVod(T4Vod vod) {
    final site = controller.currentSite;
    if (site == null) return;
    final tid = controller.currentTid.value;
    final catName = controller.tabIndex.value == 0
        ? '推荐'
        : controller.classes[controller.tabIndex.value - 1].name;
    openVod(
      context,
      site,
      vod,
      categoryTid: tid,
      categoryName: catName,
      // 特化 tab 点卡片携带 tabId：详情换源收敛过滤域（null = 全局现状）
      tabId: widget.scope?.id,
      onAction: (signal) {
        if (signal.refresh) controller.reload();
        final ss = signal.selfSearch;
        if (ss != null) {
          Get.toNamed(
            Routes.actionSearch,
            arguments: SelfSearchPageArgs(
              site: site,
              keyword: ss.keyword,
              tid: ss.tid,
            ),
          );
        }
      },
    );
  }

  /// 源信息头：源名（点击切换站源）+ 内容计数 + 右侧功能按钮行
  Widget _sourceHeader(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 0, 2),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // DsFocusBox：源名入口裸 InkWell 焦点态补焦点色描边
                DsFocusBox(
                  onActivate: _pickSite,
                  borderRadius: 4,
                  child: InkWell(
                    onTap: _pickSite,
                    // 长按 = 刷新当前列表（原刷新按钮入口移除后收敛至此）
                    onLongPress: controller.reload,
                    borderRadius: BorderRadius.circular(4),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          // 局部 Obx：换源后源名与图标立即刷新（loading 响应域
                          // 收窄后本方法不再随换源重建，必须自己订阅）
                          Obx(() {
                            final site = controller.currentSite;
                            if (site == null) return const SizedBox.shrink();
                            return Padding(
                              padding: const EdgeInsets.only(right: 5),
                              child: SourceIcon(site, size: 22, radius: 6),
                            );
                          }),
                          Flexible(
                            child: Obx(() {
                              final site = controller.currentSite;
                              return Text(
                                site?.name ?? '选择源',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                  height: 1.15,
                                  color: AppColors.text1,
                                ),
                              );
                            }),
                          ),
                          const SizedBox(width: 2),
                          Icon(
                            Icons.keyboard_arrow_down,
                            size: 14,
                            color: AppColors.text3,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 2),
                // 计数/加载文案：局部 Obx（只影响一行小字，不产生结构跳动）
                Obx(
                  () => Text(
                    controller.loading.value
                        ? '正在加载…'
                        : '${controller.list.length} 部内容 · 点击站源名切换站源',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 10, color: AppColors.text3),
                  ),
                ),
              ],
            ),
          ),
          _headerActions(context),
        ],
      ),
    );
  }

  /// 双击防抖（审计 D）：头部三入口共用，100ms 内重复点击不重复跳转，防双开页面
  static DateTime _lastNavTap = DateTime.fromMillisecondsSinceEpoch(0);

  void _navDebored(VoidCallback go) {
    final now = DateTime.now();
    if (now.difference(_lastNavTap) < const Duration(milliseconds: 100)) return;
    _lastNavTap = now;
    go();
  }

  Widget _headerActions(BuildContext context) {
    return Obx(() {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // TV/横屏筛选列常驻左栏，「筛选」按钮不再需要（弹层也已停用）；
          // 方案 2（常驻筛选行）下组行常驻可见，按钮同样退场（入口互斥）
          if (controller.filters.isNotEmpty &&
              !isLandscapeUiForm &&
              filterDisplayNotifier.value == FilterDisplay.sheet)
            _headerBtn(
              Icons.filter_alt,
              '筛选',
              () => showFilterSheet(
                context,
                groups: controller.filters,
                selection: controller.filterSelection,
                onSelect: controller.setFilter,
                onReset: controller.resetFilters,
              ),
            ),
          _headerBtn(
            Icons.grid_view_outlined,
            '布局',
            _pickCardLayout,
          ),
          _headerBtn(
            Icons.search,
            '搜索',
            () => _navDebored(() => Get.toNamed(Routes.search)),
          ),
          // 全局动作入口（内置动作 + 各源 more.actions 聚合）
          _headerBtn(
            Icons.bolt_outlined,
            '动作',
            () => showGlobalActions(context),
          ),
          // 推送入口（docs/ui/VOD-PUSH-ENTRY-DESIGN.md）：仅配置了 push_agent
          // 源时显示。必须先读 sites.length 注册 Obx 依赖——firstWhereOrNull
          // 迭代 RxList 不注册（AGENTS Obx 坑①），装载完成后永不重建
          if (SiteController.to.sites.isNotEmpty &&
              SiteController.to.pushAgent != null)
            _headerBtn(
              Icons.send_outlined,
              '推送',
              () => showPushSheet(context),
            ),
          _headerBtn(
            Icons.favorite_border,
            '收藏',
            () => _navDebored(_openFavorite),
          ),
          _headerBtn(
            Icons.history,
            '历史',
            () => _navDebored(_openHistory),
          ),
        ],
      );
    });
  }

  /// 收藏/历史入口：特化 tab 携带源范围参数（过滤模式，docs/ui/
  /// CUSTOM-NAV-TAB-DESIGN.md §五）；null scope = 现状无参全量
  void _openFavorite() => _openScopedRoute(Routes.favorite);

  void _openHistory() => _openScopedRoute(Routes.history);

  void _openScopedRoute(String route) {
    final scope = widget.scope;
    if (scope == null) {
      Get.toNamed(route);
      return;
    }
    Get.toNamed(
      route,
      arguments: {
        // 基集 = activeSites：禁用源不进收藏/历史过滤域（§五消费点 5）
        'siteKeys': matchSiteKeys(
          SiteController.to.activeSites.toList(),
          scope,
        ),
        'label': scope.label,
      },
    );
  }

  /// 卡片布局切换（共享面板，7 种布局 + 持久化）
  Future<void> _pickCardLayout() async {
    final picked = await showVodLayoutPicker<VodCardLayout>(
      context,
      current: vodCardLayout.layout.value,
    );
    if (picked == null || picked == vodCardLayout.layout.value) return;
    vodCardLayout.set(picked); // Rx 全局控制器：只重建依赖处（home 推荐区同步）
    SmartDialog.showToast('已切换「${picked.label}」布局');
  }

  Widget _headerBtn(IconData icon, String tooltip, VoidCallback onTap) {
    // DsFocusBox：裸 IconButton 无焦点描边（只有 26% 底衬，浅背景不可辨
    // ——2026-09-27 用户实锤），TV 补焦点色描边+光晕+OK 激活
    return DsFocusBox(
      onActivate: onTap,
      borderRadius: 6,
      child: IconButton(
        tooltip: tooltip,
        // 紧凑布局：-4 水平密度 + 28 最小宽 + shrinkWrap，去 M3 默认
        // 48px 触摸扩展——四个入口按钮横向总长明显收窄
        visualDensity: const VisualDensity(horizontal: -4, vertical: -2),
        iconSize: 20,
        color: AppColors.text2,
        constraints: const BoxConstraints(minWidth: 28, minHeight: 32),
        padding: EdgeInsets.zero,
        icon: Icon(icon),
        onPressed: onTap,
      ),
    );
  }

  Future<void> _pickSite() async {
    final scope = widget.scope;
    if (scope == null) {
      final picked = await showSitePicker(context);
      if (picked != null) SmartDialog.showToast('已切换到 ${picked.name}');
      return;
    }
    // 特化 tab：换源收敛在过滤域内且不污染全局 current（首页同款姿势）
    final picked = await showSitePicker(
      context,
      filter: (s) => matchCustomTab(scope, s),
      currentSiteKey: controller.currentSite?.key,
      applyCurrent: false,
      scopeLabel: scope.label,
    );
    if (picked != null) {
      SiteController.to.setScopedSite(scope.id, picked);
      SmartDialog.showToast('已切换到 ${picked.name}');
    }
  }

  Widget _categoryTabs(BuildContext context) {
    return Obx(() {
      // 换源中（home 未返回）：骨架胶囊占位，避免分类行闪空白
      final classes = controller.classes;
      final skeleton = classes.isEmpty && controller.loading.value;
      // 推荐无内容时隐藏「推荐」chip（首页接口空且 category('') 也空）
      final tabs = [
        if (!controller.recommendHidden.value)
          const T4Category(typeId: '', name: '推荐'),
        ...classes,
      ];
      return CategoryChipsBar(
        scope: _scopeId,
        actionsScope: '${_scopeId}_cats',
        tabs: tabs,
        selectedIndex: controller.chipIndex,
        skeleton: skeleton,
        // 横屏筛选列常驻左栏，漏斗（筛选入口）仅在竖屏显示——横屏显示
        // 一个点了没反应的图标只会让人困惑（2026-09-25 用户实锤）；
        // 两方案共用漏斗：方案 1 = 弹层入口，方案 2 = 显示⇄隐藏指示
        // （点击已选分类 chip 切换常驻块）
        funnel: controller.filters.isNotEmpty && !isLandscapeUiForm,
        // 重置筛选入口（方案 2，展开钮前；仅竖屏且有已选时出现——
        // 「全部分类 ⌄」之前的动作槽，docs/ui/VOD-FILTER-MODE2-DESIGN.md §3.6）
        preExpand: (filterDisplayNotifier.value == FilterDisplay.inline &&
                !isLandscapeUiForm &&
                controller.filterSelection.isNotEmpty)
            ? _resetFilterBtn()
            : null,
        onSelect: (i) {
          final tab = controller.tabIndexFromChip(i);
          if (tab == controller.tabIndex.value) {
            // 已选中且有筛选：方案 1 弹面板（漏斗为视觉指示）；
            // 方案 2 再点一下 = 显示⇄隐藏常驻筛选块（用户拍板 2026-10-16，
            // 漏斗图标沿用为入口指示）
            if (controller.filters.isNotEmpty) {
              if (filterDisplayNotifier.value == FilterDisplay.inline) {
                filterCollapsedNotifier.value =
                    !filterCollapsedNotifier.value;
              } else {
                _openFilterPanel();
              }
            }
            return;
          }
          controller.switchTab(tab);
        },
        onExpand: skeleton ? null : _showCategorySheet,
      );
    });
  }

  /// 重置筛选（方案 2 分类行重置钮；docs/ui/VOD-FILTER-MODE2-DESIGN.md §3.6）：
  /// 复用基座 resetFilters（清空 + toast + 回顶 + reload）
  void _resetFilters() => controller.resetFilters();

  /// 重置筛选钮（分类行 preExpand 槽；与「全部分类 ⌄」同尺寸同款）
  Widget _resetFilterBtn() {
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 2),
      child: DsFocusBox(
        onActivate: _resetFilters,
        child: IconButton(
          tooltip: '重置筛选',
          iconSize: Ds.ic2,
          color: AppColors.text2,
          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          padding: EdgeInsets.zero,
          icon: const Icon(Icons.restart_alt),
          onPressed: _resetFilters,
        ),
      ),
    );
  }

  /// 常驻筛选行块（方案 2，docs/ui/VOD-FILTER-MODE2-DESIGN.md §六）：
  /// 仅「竖屏/窄窗 + 用户在设置-外观选了常驻筛选行」时渲染。
  /// 注意 `_content` 在宽屏路径下也作为 Row 子项被构建，宽屏/横屏条件
  /// 必须在此自查（与 showSidebar 同一表达式，勿散写第二种口径）。
  /// 模式读 [filterDisplayNotifier]（页面已监听 it 整页重建）；
  /// ⚠ FilterBar 自带 Obx（GetX 依赖注册窗口只在 Obx builder 同步段）
  /// ——本方法只做普通条件判断，勿用 Obx 包壳（零依赖红屏实锤）。
  Widget _filterBar(BoxConstraints constraints) {
    if (filterDisplayNotifier.value != FilterDisplay.inline) {
      return const SizedBox.shrink();
    }
    if (isLandscapeUiForm || constraints.maxWidth >= Bp.desktop) {
      return const SizedBox.shrink();
    }
    return FilterBar(
      groups: controller.filters,
      selection: controller.filterSelection,
      onSelect: controller.setFilter,
      actionsScope: _scopeId,
    );
  }

  /// 筛选面板（分类 chip 内嵌图标与顶栏「筛选」共用）。
  /// TV/横屏停用弹层：筛选列 168dp 常驻左栏（原型 02），弹层里的 chip
  /// 遥控选择效率低（批次 2 拍板），直接不动；方案 2 下本方法 = 确保
  /// 常驻块显示（显示⇄隐藏切换在调用点由「点已选分类 chip」承担）
  void _openFilterPanel() {
    if (isLandscapeUiForm) return;
    if (filterDisplayNotifier.value == FilterDisplay.inline) {
      filterCollapsedNotifier.value = false;
      return;
    }
    showFilterSheet(
      context,
      groups: controller.filters,
      selection: controller.filterSelection,
      onSelect: controller.setFilter,
      onReset: controller.resetFilters,
    );
  }

  /// 全部分类底部面板：选完关面板并让 chips 行定位到选中项
  Future<void> _showCategorySheet() async {
    // 推荐无内容时隐藏「推荐」项（与 chips 行一致）
    final tabs = [
      if (!controller.recommendHidden.value)
        const T4Category(typeId: '', name: '推荐'),
      ...controller.classes,
    ];
    final picked = await showCategorySheet(
      context,
      tabs: tabs,
      current: controller.chipIndex,
    );
    if (picked == null || !mounted) return;
    final tab = controller.tabIndexFromChip(picked);
    if (tab != controller.tabIndex.value) {
      await controller.switchTab(tab);
    }
    CategoryChipsBar.ensureChipVisible(_scopeId, picked);
  }
}
