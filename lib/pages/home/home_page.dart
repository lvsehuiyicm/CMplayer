import 'package:ds_player/utils/breakpoints.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/models/common/filter_display.dart';
import 'package:collection/collection.dart';
import 'package:ds_player/common/density.dart';
import 'package:ds_player/pages/shared/category_chips_bar.dart';
import 'package:ds_player/pages/shared/category_swipe.dart';
import 'package:ds_player/pages/shared/file_browser_content.dart';
import 'package:ds_player/pages/shared/filter_bar.dart';
import 'package:ds_player/pages/shared/filter_panel.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/common/widgets/section_header.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/source_icon.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/widgets/vod_card.dart';
import 'package:ds_player/common/widgets/paged_vod_scroll_view.dart';
import 'package:ds_player/pages/shared/site_picker_sheet.dart';
import 'package:ds_player/common/widgets/vod_grid.dart';
import 'package:ds_player/common/widgets/vod_card_layout_controller.dart';
import 'package:ds_player/pages/shared/vod_layout_sheet.dart';
import 'package:ds_player/pages/home/home_controller.dart';
import 'package:ds_player/pages/web/web_pane.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/site/detail_prefetcher.dart';
import 'package:ds_player/services/site/detail_source_queue.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';

/// 首页（放映手册板块化，独立首页源）：推荐流（热播/推荐网格）
/// + 站内分类浏览（筛选面板/骨架屏/回顶，交互对齐点播页——切分类只刷网格区）
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final HomeController controller = Get.put(HomeController());
  List<T4Vod> _hotPool = const [];

  /// 文件浏览器式源共享态（docs/ui/FOLDER-UI-REDESIGN.md §4.2，与点播页
  /// 同款：排序会话级，视图持久化在 Pref）
  final FileBrowseState _browse = FileBrowseState();

  /// 推荐列表 → 热播池；worker 必须随 State 销毁（热重载/页面重建后
  /// 残留 worker 会对 disposed State setState 崩溃——实测坑）。
  /// ⚠ 必须在 initState 显式注册：late final 的初始化器在首次「读取」时
  /// 才执行，而 build 里没有引用——-ever 从未注册，热播从此不随
  /// list 填充出现（2026-09-12 首页热播冷启动不显示的实锤根因）
  Worker? _listWorker;

  /// 网格首卡焦点节点（TV/横屏，与点播页同款 2026-09-25 拍板）：不传的话
  /// 壳层「进 tab 焦点落遍历序第一项」会把焦点投给筛选左栏首 chip——
  /// OK 误改筛选且到网格绕 10+ 键（2026-10-07 阅读助手源真机实锤）
  final FocusNode _firstCardFocus = FocusNode(debugLabel: 'homeFirstCard');

  @override
  void initState() {
    super.initState();
    // 筛选显示方式切换 → 整页重建（筛选行显隐 + 漏斗互斥同帧对齐）。
    // 常驻缓存页不随 Pref 变化重建，必须显式订阅（2026-10-16 真机实锤）
    filterDisplayNotifier.addListener(_onFilterDisplayChanged);
    // 首页源模式（浏览器/跟随点播/自定义）切换 → 整页重建（2026-10-20）。
    // 同上：常驻页不随 Pref 变化重建，漏订阅会「切了模式首页纹丝不动」。
    // 授权变更（激活/退授权）同样影响模式有效值，一并监听。
    ProCatalog.homeSourceModeRevision.addListener(_onHomeModeChanged);
    _listWorker = ever<List<T4Vod>>(controller.list, _onListChanged);
    // 真机自动化：首页语义入口（卡片/分类 chip/推荐）
    UiActions.bindScope('home', {
      'home.open_detail': () {
        final v = controller.list.firstOrNull;
        if (v != null) controller.openDetail(v);
      },
      'home.recommend': controller.backToRecommend,
      'home.filter': _openFilterPanel,
      // 方案 2 重置筛选（分类行重置钮；有已选时可见）
      'home.reset_filter': _resetFilters,
      'home.site': _pickHomeSite,
      for (var i = 0; i < 8; i++)
        'home.cat.$i': () {
          if (i < controller.classes.length) {
            controller.selectCategory(controller.classes[i]);
          }
        },
      // 左右滑切分类的语义入口（真机自动化禁坐标盲点，与手势同一条链）
      'home.swipe_next': () => _swipeCategory(true),
      'home.swipe_prev': () => _swipeCategory(false),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('home');
    UiActions.unbindOwner('home_filter');
    filterDisplayNotifier.removeListener(_onFilterDisplayChanged);
    ProCatalog.homeSourceModeRevision.removeListener(_onHomeModeChanged);
    _listWorker?.dispose();
    _firstCardFocus.dispose();
    super.dispose();
  }

  void _onFilterDisplayChanged() {
    if (mounted) setState(() {});
  }

  /// 首页源模式变更：重建本页并重新拉数据
  void _onHomeModeChanged() {
    if (!mounted) return;
    setState(() {});
    controller.reload();
  }

  /// 「正在热播」池：取推荐列表前 12（换一批时本地洗牌）
  void _onListChanged(List<T4Vod> l) {
    setState(() => _hotPool = l.take(12).toList());
  }

  void _shuffleHot() {
    setState(() => _hotPool = (_hotPool.toList()..shuffle(math.Random())));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 背景图启用时页底透明透出壳子背景层（AppBackground）
      backgroundColor: AppBackground.scaffoldColor,
      body: SafeArea(
        bottom: false,
        // 只读 error：错误时整页重试合理；loading 的响应域已下沉到网格
        // sliver 与进度条位（分类栏不再随之重建闪烁，对齐点播页）
        child: Obx(() {
          final error = controller.error.value;
          if (error.isNotEmpty) {
            return ErrorRetry(error, onRetry: controller.reload);
          }
          // 同步段读值注册依赖（LayoutBuilder 的 builder 在布局阶段执行，
          // 在其中读 Rx 不注册——推荐流↔分类浏览的区块显隐会失效）
          final cat = controller.selectedCat.value;
          final hasFilters = controller.filters.isNotEmpty;
          // Web 源判定（Obx 同步段读 homeSite——LayoutBuilder 读 Rx
          // 不注册坑同上）：命中时内容区整体让位 WebPane（Web 源设计 §五）
          final homeSite = SiteController.to.homeSite;
          final webHome = homeSite?.isWeb ?? false;
          // 文件浏览器式源判定（与点播页同口径、同构位置——Obx 内每帧算）：
          // 文件源 home() 推荐列表恒空，推荐态判定全靠站点级记忆（RxSet，
          // 点播页/本页任一处出过 folder 即成立，跨会话持久化）
          final siteKey = homeSite?.key ?? '';
          if (siteKey.isNotEmpty) {
            FileBrowserSites.markIfAny(siteKey, controller.list);
          }
          final browser = siteKey.isNotEmpty &&
              (FileBrowserSites.contains(siteKey) ||
                  controller.list.any((v) => v.isFolder));
          return LayoutBuilder(builder: (context, constraints) {
            final isDesktop = constraints.maxWidth >= Bp.desktop;
            // 横屏与桌面宽屏同样常驻筛选左栏（对齐点播页，批次 2 拍板：
            // 遥控器在弹层里选 chip 效率低）
            final showSidebar =
                (isDesktop || isLandscapeUiForm) && cat != null && hasFilters;
            final content = webHome
                ? WebPane(
                    // siteKey 键控：切源自动销毁重建（实例策略 §5.1）
                    key: ValueKey(homeSite!.key),
                    site: homeSite,
                    scope: 'home',
                    hostNavId: 'nav.home',
                  )
                : _content(context, constraints, cat == null, browser);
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
          });
        }),
      ),
    );
  }

  /// 首页源入口（todo4#2，推荐行/分类行共用防漂移）：源名区可点唤起首页
  /// 换源弹窗（与点播页换源同款组件，只定首页源不动点播当前源）。
  /// Obx 必须在这里（读 homeSite 注册依赖）——调用处外层 Obx 已去掉，
  /// 否则外层零依赖抛异常拖垮整个首页 build（2026-09-20 实锤回归）
  Widget _homeSiteEntry(BuildContext context) {
    return Obx(() {
      final cs = Theme.of(context).colorScheme;
      final site = SiteController.to.homeSite;
      // DsFocusBox：GestureDetector 无任何焦点视觉，TV 补焦点色描边+OK 激活
      return DsFocusBox(
        onActivate: _pickHomeSite,
        borderRadius: 6,
        child: GestureDetector(
          onTap: _pickHomeSite,
          behavior: HitTestBehavior.opaque,
          // 纵向撑到与相邻布局按钮同高（30），扩大点区不改头部行高
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (site == null)
                  Text('未配置源',
                      style: TextStyle(fontSize: 12, color: cs.primary))
                else ...[
                  SourceIcon(site, size: 18, radius: 5),
                  const SizedBox(width: 5),
                  Text(site.name,
                      style: TextStyle(fontSize: 12, color: cs.primary)),
                  // 与点播页源名同款 ▾（keyboard_arrow_down）：两处点开的
                  // 都是同一个 showSitePicker 底部弹层，▸ 会被读成「跳转新页面」
                  Icon(Icons.keyboard_arrow_down, size: 18, color: cs.primary),
                ],
              ],
            ),
          ),
        ),
      );
    });
  }

  /// 接口行标题（Stage 6：原「分类」标题位）：当前选中项名 + 「切换」钮。
  /// Stage 7：选中项三选一——文件夹名 / 接口名 / 「不使用接口」。
  /// 2.2.8：单源激活时（无文件夹、无接口）显示当前首页源的名字，不再
  /// 显示「不使用接口」（xu 2026-12-07：首页里应该显示单源的名字）。
  /// 点切换弹出切换列表，选后整体切换（activateProfile/activateFolder →
  /// _rebuildSites → HomeSiteFeed ever → 首页自动 reload，链路与设置页
  /// _activate 同款，此处不补 reload）。
  /// Obx 自含（外层不包 Obx，与 _homeSiteEntry 同款，2026-09-20 零依赖
  /// 回归同理）；同步段无条件读 activeProfileId + activeFolder + 快照
  /// profiles（Obx 依赖注册定式——activeProfile getter 的谓词在空列表时
  /// 不执行，单用它有零依赖红屏风险）。名限宽（屏宽 35%）：Row 的 Spacer
  /// 不兜底，过长名省略号。
  Widget _interfaceTitle(BuildContext context) {
    return Obx(() {
      final cs = Theme.of(context).colorScheme;
      final site = SiteController.to;
      final activeId = site.activeProfileId.value;
      final folder = site.activeFolder.value;
      final all = site.profiles.toList();
      final name = folder.isNotEmpty
          ? SiteController.folderDisplayName(folder)
          : all.firstWhereOrNull((p) => p.id == activeId)?.name ??
              site.homeSite?.name ??
              '不使用接口';
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * 0.35,
            ),
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12,
                height: 1.2,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 6),
          // 「切换」钮（底色与设置页 _profileTile「当前使用」徽标同款）
          DsFocusBox(
            onActivate: _showProfileSheet,
            borderRadius: 6,
            child: GestureDetector(
              onTap: _showProfileSheet,
              behavior: HitTestBehavior.opaque,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '切换',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.primary,
                      ),
                    ),
                    Icon(
                      Icons.keyboard_arrow_down,
                      size: 14,
                      color: cs.primary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    });
  }

  /// 横屏安全边距（原型 19 安全区：内容左右留 24dp）；竖屏维持 12
  double get _hPad => isLandscapeUiForm ? 24 : 12;

  /// 内容列：固定头（接口行 + 分类 chips，均透明透出背景层）+ 独立滚动区
  /// （热播/网格/加载更多）。头部在滚动视口之外：接口行/分类常驻不穿透，
  /// 且可完全透明透出背景
  Widget _content(
    BuildContext context,
    BoxConstraints constraints,
    bool recommending,
    bool browser,
  ) {
    return Column(
      children: [
        // ▎接口行（Stage 6：原「分类」标题位改成接口切换——当前接口名 +
        // 「切换」钮，点切换弹出接口列表，选后整体切换；分类 chips 在其下行）
        Padding(
          padding: EdgeInsets.fromLTRB(_hPad, 0, _hPad, 0),
          // 布局切换 + 首页源入口整组恒驻此处（todo4#2）；不包 Obx——入口
          // 组件自含（2026-09-20 零依赖回归修复）
          child: SectionHeader(
            titleWidget: _interfaceTitle(context),
            trailingWidget: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 搜索入口（2.1.3）：与点播页同款——进搜索页（默认搜当前接口下
                // 所有可搜源；指定搜索源里可只搜当前源）。图标与布局按钮同款。
                DsFocusBox(
                  onActivate: _openSearch,
                  borderRadius: 6,
                  child: IconButton(
                    tooltip: '搜索',
                    iconSize: 18,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.search),
                    color: Theme.of(context).colorScheme.primary,
                    onPressed: _openSearch,
                  ),
                ),
                const SizedBox(width: 4),
                // 历史入口（2.2.70）：搜索右边，与搜索同大小
                DsFocusBox(
                  onActivate: _openHistory,
                  borderRadius: 6,
                  child: IconButton(
                    tooltip: '历史',
                    iconSize: 18,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.history),
                    color: Theme.of(context).colorScheme.primary,
                    onPressed: _openHistory,
                  ),
                ),
                const SizedBox(width: 4),
                // 卡片布局切换（与点播页同款面板）
                DsFocusBox(
                  onActivate: _pickCardLayout,
                  borderRadius: 6,
                  child: IconButton(
                    tooltip: '布局',
                    iconSize: 18,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.grid_view_outlined),
                    color: Theme.of(context).colorScheme.primary,
                    onPressed: _pickCardLayout,
                  ),
                ),
                const SizedBox(width: 4),
                _homeSiteEntry(context),
              ],
            ),
          ),
        ),
        // 分类 chips：固定常驻（滚动只滚下方内容）；换源/首屏（分类未
        // 就绪）→ 骨架胶囊；选中分类且有筛选时内嵌漏斗（与点播一致）
        Obx(() {
          final cat = controller.selectedCat.value;
          final classes = controller.classes;
          final hasRec = !controller.recommendHidden.value;
          final skeleton = classes.isEmpty && controller.loading.value;
          final tabs = [
            if (hasRec) const T4Category(typeId: '', name: '推荐'),
            ...classes,
          ];
          final selectedIdx = controller.chipIndexOf(cat);
          return CategoryChipsBar(
            scope: 'home',
            tabs: tabs,
            selectedIndex: selectedIdx,
            skeleton: skeleton,
            // 横屏筛选列常驻左栏，漏斗（筛选入口）同点播页仅在竖屏显示；
            // 两方案共用漏斗：方案 1 = 弹层入口，方案 2 = 显示⇄隐藏指示
            funnel: controller.filters.isNotEmpty && !isLandscapeUiForm,
            // 重置筛选入口（方案 2，展开钮前；仅竖屏且有已选时出现）
            preExpand:
                (filterDisplayNotifier.value == FilterDisplay.inline &&
                        !isLandscapeUiForm &&
                        controller.filterSelection.isNotEmpty)
                    ? _resetFilterBtn()
                    : null,
            onSelect: _onChipTap,
            onExpand: skeleton ? null : _showCategorySheet,
          );
        }),
        // 常驻筛选行块（方案 2）：分类行正下方「每组一行」
        _filterBar(constraints),
        // 切换中细进度条：贴分类栏下方，仅切分类/筛选/刷新期间显示
        Obx(() {
          final switching = controller.loading.value;
          return SizedBox(
            height: 2,
            child: switching ? const LinearProgressIndicator(minHeight: 2) : null,
          );
        }),
        // 滚动区：热播横滑行 + 网格 + 加载更多（头部的接口行/分类不随之滚动）
        Expanded(
          // 左右滑切分类（2026-10-18 用户需求）：分类栏在顶部，手腕懒得抬，
          // 内容区中下部补一条拇指横滑通道——手指左滑 = 下一个分类
          child: CategorySwipeDetector(
            onSwipe: _swipeCategory,
            // 文件浏览器式源（docs/ui/FOLDER-UI-REDESIGN.md，与点播页同构）：
            // 路径层+工具层+文件行形态；海报源零回归走原路径。
            // actionIdSuffix '.home'：FileBrowserScaffold 的 owner 固定
            // 'folder'+后缀，首页/点播同为常驻 tab（id 冲突先注册者优先），
            // 后缀隔离两条自动化域
            child: !browser
                ? _pagedBody(recommending, browser)
                : FileBrowserScaffold(
                    state: _browse,
                    crumbs: [FileCrumb(_browserCrumbName)],
                    statsText: _browserStats,
                    actionIdSuffix: '.home',
                    child: _pagedBody(recommending, browser),
                  ),
          ),
        ),
      ],
    );
  }

  /// 分页滚动区（browserMode 随 browser 换文件行/海报卡，参数与点播页同款；
  /// 正在热播横滑行仅推荐流海报形态展示，浏览器式源下隐藏）
  Widget _pagedBody(bool recommending, bool browser) {
    return PagedVodScrollView(
      controller: controller,
      onTap: controller.openDetail,
      onFocusCard: _onFocusCard,
      firstCardFocusNode: _firstCardFocus,
      browserMode: browser,
      browseState: _browse,
      browserOnMenu: () => showBrowseSortViewSheet(context, _browse),
      emptyText: browser ? '此目录为空' : '该源暂无推荐内容',
      emptyIcon:
          browser ? Icons.folder_open_outlined : Icons.inbox_outlined,
      // 空源给刷新入口（2.1.19）：JS 源首页返回空结果时旧行为是空白页，
      // 无重试入口；骨架只在加载中画，加载完空列表才到这里
      emptyAction: browser
          ? null
          : FilledButton.tonal(
              onPressed: controller.reload,
              child: const Text('刷新'),
            ),
      extraSlivers: (context) => [
        // ▎正在热播 [换一批 ↻]——仅推荐流模式
        if (recommending && !browser && _hotPool.length >= 4)
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(_hPad, 0, _hPad, 0),
              child: SectionHeader(
                title: '正在热播',
                trailingWidget: TextButton.icon(
                  style: const ButtonStyle(
                    visualDensity:
                        VisualDensity(horizontal: -3, vertical: -2),
                  ),
                  onPressed: _shuffleHot,
                  icon: const Icon(Icons.refresh, size: 16),
                  label:
                      const Text('换一批', style: TextStyle(fontSize: 13)),
                ),
              ),
            ),
          ),
        if (recommending && !browser && _hotPool.length >= 4)
          SliverToBoxAdapter(child: _hotRow(context)),
      ],
    );
  }

  /// 浏览器根层单段路径（当前分类名；推荐流无分类 = 「推荐」，与点播页
  /// _currentCrumb 同口径）
  String get _browserCrumbName =>
      controller.selectedCat.value?.name ?? '推荐';

  /// 统计文案（FileBrowserScaffold 在 Obx 内调用，读 RxList 即响应）
  String _browserStats() {
    final items = controller.list.where(browserVisible).toList();
    final nFolder = items.where((v) => v.isFolder).length;
    return nFolder > 0
        ? '${items.length} 项 · $nFolder 个文件夹'
        : '${items.length} 项';
  }

  /// chips 点击：0=推荐（隐藏时无此项）；已选分类再点 → 方案 1 弹面板 /
  /// 方案 2 显示⇄隐藏常驻筛选块（漏斗图标为入口指示，用户拍板 2026-10-16）；
  /// 未选中分类正常切换
  void _onChipTap(int i) {
    if (!controller.recommendHidden.value && i == 0) {
      controller.backToRecommend();
      return;
    }
    final c = controller.classes[controller.classIndexFromChip(i)];
    final sel = controller.selectedCat.value;
    if (sel?.typeId == c.typeId) {
      if (controller.filters.isNotEmpty) {
        if (filterDisplayNotifier.value == FilterDisplay.inline) {
          filterCollapsedNotifier.value = !filterCollapsedNotifier.value;
        } else {
          _openFilterPanel();
        }
      }
      return;
    }
    controller.selectCategory(c);
  }

  /// 左右滑切分类（内容区手势，2026-10-18）：与手点 chip 走同一条
  /// 切换链（推荐 → 各分类 → …），到头不循环；滑完把选中 chip 滚进视野
  void _swipeCategory(bool next) {
    final hasRec = !controller.recommendHidden.value;
    final tabs = [
      if (hasRec) const T4Category(typeId: '', name: '推荐'),
      ...controller.classes,
    ];
    final target = categorySwipeTargetIndex(
      currentIndex: controller.chipIndexOf(controller.selectedCat.value),
      count: tabs.length,
      next: next,
    );
    if (target == null) return;
    if (hasRec && target == 0) {
      controller.backToRecommend();
    } else {
      controller.selectCategory(
        controller.classes[controller.classIndexFromChip(target)],
      );
    }
    // 下一帧再定位：chips 行随 selectedCat 重建，本帧目标 chip 可能还没
    // 布局出来（GlobalObjectKey 的 currentContext 为空则静默不滚动）
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => CategoryChipsBar.ensureChipVisible('home', target),
    );
  }

  /// 常驻筛选行块（方案 2，docs/ui/VOD-FILTER-MODE2-DESIGN.md §六）：
  /// 仅「竖屏/窄窗 + 用户在设置-外观选了常驻筛选行」时渲染。
  /// 注意 `_content` 在宽屏路径下也作为 Row 子项被构建，宽屏/横屏条件
  /// 必须在此自查（与 showSidebar 同一表达式，勿散写第二种口径）。
  /// 模式读 [filterDisplayNotifier]（页面已监听 it 整页重建）；⚠ FilterBar
  /// 自带 Obx——本方法勿用 Obx 包壳（零依赖红屏实锤）。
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
      actionsScope: 'home',
    );
  }

  /// 重置筛选（方案 2 分类行重置钮）：复用基座 resetFilters
  /// （清空 + toast + 回顶 + reload）；docs/ui/VOD-FILTER-MODE2-DESIGN.md §3.6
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

  /// 筛选面板（选中分类 chip 内嵌漏斗与桌面侧栏共用）。
  /// TV/横屏停用弹层：筛选列常驻左栏（与点播页同规则）；方案 2 下
  /// 本方法 = 确保常驻块显示（显示⇄隐藏切换在调用点由「点已选分类 chip」
  /// 承担；自动化 `home.filter` 亦由此获得落点）
  void _openFilterPanel() {
    // TV/横屏停用弹层：筛选列常驻左栏（与点播页同规则）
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

  /// 首页换源：与设置-源管理「首页源」同款弹窗（applyCurrent=false 只定
  /// 首页源，不动点播当前源）；HomeController 经 HomeSiteFeed 监听自动刷新
  Future<void> _pickHomeSite() async {
    final picked = await showSitePicker(
      context,
      applyCurrent: false,
      title: '选择首页源',
      // 「当前使用」标首页源而非点播源（2026-09-26 用户实锤串台）
      currentSiteKey: SiteController.to.homeSite?.key,
    );
    if (picked == null || !mounted) return;
    SiteController.to.setHomeSiteKey(picked.key);
    SmartDialog.showToast('首页源已切换为「${picked.name}」');
  }

  /// 接口切换底部面板（Stage 6）：全部 profile + 顶部固定「不使用接口」；
  /// Stage 7 加「本地文件夹」一段（导入文件夹名 + 源个数，点一个只看该
  /// 文件夹的源）。点一个调 activateProfile/activateFolder（设置页
  /// _activate 同款文案），首页经 HomeSiteFeed ever 自动 reload。容器对齐
  /// 点播布局面板 showVodLayoutPicker（showAppSheetBox + glassSheet +
  /// sheetScrollBody，内容定高、超了内滚）；行样式对齐设置页 _profileTile
  ///（名字 + 个数 + 选中勾）。
  /// 单源行副标题（源管理页单源卡 _singleSubtitle 同款，简化版）：
  /// 类型标 +「 · 」+ 路径（去 file:// 前缀）；无路径时只显示类型标。
  String _singleSubtitle(T4Site s) {
    final label = switch (s.sourceType) {
      'py-local' => 'py',
      'qjs-local' => 'js',
      'drpy3-local' => 'drpy3',
      'web-local' => 'web',
      'dr2-local' => 'dr2',
      _ => s.sourceType,
    };
    var path = s.api;
    if (path.startsWith('file://')) path = path.substring(7);
    return path.isEmpty ? label : '$label · $path';
  }

  Future<void> _showProfileSheet() async {
    final site = SiteController.to;
    final cs = Theme.of(context).colorScheme;
    // 打开时一次性快照（弹层模态，打开期间 profile 不会变；选完即关，
    // 无需响应式）
    // 四类分组（2.2.7）：在线接口 / 本地包接口 / 文件夹接口 / 单源接口，
    // 与源管理页四张卡同款；「不使用接口」行已拿掉（xu 2026-12-07 决定，
    // 单源组点一行即切到那个源，没必要再单独占一行）。
    final onlineRows = site.profiles
        .where(SiteController.isOnlineProfile)
        .map((p) => (p, site.profileSiteCount(p.id)))
        .toList();
    final localRows = site.profiles
        .where((p) => !SiteController.isOnlineProfile(p))
        .map((p) => (p, site.profileSiteCount(p.id)))
        .toList();
    final activeId = site.activeProfileId.value;
    // 导入文件夹（Stage 7）：名字 = 路径最后一段，个数按注册表归属口径。
    final folders = Pref.importedSourceFolders;
    final folderRows =
        folders.map((f) => (f, site.folderSiteCount(f))).toList();
    final activeFolder = site.activeFolder.value;
    // 单源（2.2.7）：手动/本地源中不属于任何导入文件夹的源，与单源卡同款。
    final singleRows = site.singleSources.toList();
    final currentKey = site.current.value?.key;
    Widget? check(bool selected) =>
        selected ? Icon(Icons.check, size: 18, color: cs.primary) : null;
    Color iconColor(bool selected) =>
        selected ? cs.primary : AppColors.text2;
    Widget sectionHeader(String title) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: AppColors.text2,
            ),
          ),
        );
    final picked = await showAppSheetBox<String>(
      context,
      backgroundColor: AppBackground.sheetColor(cs.brightness),
      builder: (context) => AppBackground.glassSheet(
        context,
        SafeArea(
          child: sheetScrollBody(
            context,
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 6, 16, 8),
                  child: Text(
                    '切换接口',
                    style: TextStyle(
                      fontSize: Ds.fsHead,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                // ▎在线接口：http/https 的接口。
                if (onlineRows.isNotEmpty) ...[
                  sectionHeader('在线接口'),
                  for (final (p, count) in onlineRows)
                    ListTile(
                      leading: Icon(
                        Icons.link,
                        size: 22,
                        color: iconColor(p.id == activeId),
                      ),
                      title:
                          Text(p.name, style: const TextStyle(fontSize: 14)),
                      subtitle: Text(
                        count > 0 ? '$count 个站点' : '未拉取到站点',
                        style: TextStyle(
                            fontSize: 11, color: cs.onSurfaceVariant),
                      ),
                      // 接口眼睛（2.1.18）：行尾睁眼/闭眼管本接口无痕；
                      // 选中勾放眼睛右边
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _InterfaceIncognitoEye(
                            scopeKey: 'profile:${p.id}',
                            displayName: p.name,
                          ),
                          if (p.id == activeId)
                            Icon(Icons.check, size: 18, color: cs.primary),
                        ],
                      ),
                      onTap: () => Navigator.pop(context, p.id),
                    ),
                ],
                // ▎本地包接口：file:// 的本地配置文件接口。
                if (localRows.isNotEmpty) ...[
                  sectionHeader('本地包接口'),
                  for (final (p, count) in localRows)
                    ListTile(
                      leading: Icon(
                        Icons.link,
                        size: 22,
                        color: iconColor(p.id == activeId),
                      ),
                      title:
                          Text(p.name, style: const TextStyle(fontSize: 14)),
                      subtitle: Text(
                        count > 0 ? '$count 个站点' : '未拉取到站点',
                        style: TextStyle(
                            fontSize: 11, color: cs.onSurfaceVariant),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _InterfaceIncognitoEye(
                            scopeKey: 'profile:${p.id}',
                            displayName: p.name,
                          ),
                          if (p.id == activeId)
                            Icon(Icons.check, size: 18, color: cs.primary),
                        ],
                      ),
                      onTap: () => Navigator.pop(context, p.id),
                    ),
                ],
                // ▎文件夹接口（Stage 7）：导入的文件夹名 + 源个数；点一个只看
                // 该文件夹的源。无文件夹时整段不出现。
                if (folderRows.isNotEmpty) ...[
                  sectionHeader('文件夹接口'),
                  for (final (folder, count) in folderRows)
                    ListTile(
                      leading: Icon(
                        Icons.folder_outlined,
                        size: 22,
                        color: iconColor(folder == activeFolder),
                      ),
                      title: Text(
                        SiteController.folderDisplayName(folder),
                        style: const TextStyle(fontSize: 14),
                      ),
                      subtitle: Text(
                        count > 0 ? '$count 个源' : '暂无源',
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      // 文件夹眼睛（2.1.19）：与接口行同款，行尾睁眼/闭眼管
                      // 本文件夹无痕；选中勾放眼睛右边
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _InterfaceIncognitoEye(
                            scopeKey: 'folder:$folder',
                            displayName:
                                SiteController.folderDisplayName(folder),
                          ),
                          if (folder == activeFolder)
                            Icon(Icons.check, size: 18, color: cs.primary),
                        ],
                      ),
                      onTap: () => Navigator.pop(context, folder),
                    ),
                ],
                // ▎单源接口（2.2.7）：点一行切到那个源（走 activateSingleSite，
                // 与单源卡点行启用同款）。无单源时整段不出现。
                if (singleRows.isNotEmpty) ...[
                  sectionHeader('单源接口'),
                  for (final s in singleRows)
                    ListTile(
                      leading: Icon(
                        Icons.insert_drive_file_outlined,
                        size: 22,
                        color: iconColor(s.key == currentKey),
                      ),
                      title: Text(
                        s.name,
                        style: const TextStyle(fontSize: 14),
                      ),
                      subtitle: Text(
                        _singleSubtitle(s),
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      trailing: check(s.key == currentKey),
                      onTap: () =>
                          Navigator.pop(context, 'single:${s.key}'),
                    ),
                ],
                if (onlineRows.isEmpty &&
                    localRows.isEmpty &&
                    folderRows.isEmpty &&
                    singleRows.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Center(
                      child: Text(
                        '暂无接口，可添加配置 URL；下方手动添加的源不受接口切换影响',
                        style: TextStyle(fontSize: 12, color: cs.outline),
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked.startsWith('single:')) {
      // 单源（2.2.7）：single:<siteKey>，切到那个源（与单源卡同款）。
      final key = picked.substring('single:'.length);
      if (key == currentKey) return;
      final s = singleRows.firstWhereOrNull((e) => e.key == key);
      if (s == null) return;
      await site.activateSingleSite(s);
      SmartDialog.showToast('已切换到「${s.name}」');
      return;
    }
    if (picked.startsWith('/')) {
      // 导入文件夹绝对路径（profile id 永不以 / 开头，见 SourceProfile）。
      if (picked == activeFolder) return;
      await site.activateFolder(picked);
      SmartDialog.showToast(
        '已切换到文件夹「${SiteController.folderDisplayName(picked)}」，只看该文件夹的源',
      );
      return;
    }
    if (picked == activeId) return;
    await site.activateProfile(picked);
    final name = site.activeProfile?.name ?? '';
    SmartDialog.showToast('已启用 $name，源列表已整体切换');
  }

  /// 全部分类底部面板：选完关面板并让 chips 行定位到选中项
  Future<void> _showCategorySheet() async {
    final classes = controller.classes;
    final sel = controller.selectedCat.value;
    final hasRec = !controller.recommendHidden.value;
    final tabs = [
      if (hasRec) const T4Category(typeId: '', name: '推荐'),
      ...classes,
    ];
    final current = controller.chipIndexOf(sel);
    final picked = await showCategorySheet(context, tabs: tabs, current: current);
    if (picked == null || !mounted) return;
    if (picked == 0 && hasRec) {
      await controller.backToRecommend();
    } else if (picked != current) {
      await controller.selectCategory(tabs[picked]);
    }
    CategoryChipsBar.ensureChipVisible('home', picked);
  }

  /// 路由跳转防抖（与点播页 _navDebored 同款，100ms）：连点只进一次搜索页。
  DateTime _lastNavTap = DateTime.fromMillisecondsSinceEpoch(0);

  void _navDebored(VoidCallback go) {
    final now = DateTime.now();
    if (now.difference(_lastNavTap) < const Duration(milliseconds: 100)) return;
    _lastNavTap = now;
    go();
  }

  /// 焦点海报详情预取（2.1.4）：焦点落在某海报上即通知预取器（停留 400ms
  /// 后后台拉详情进缓存）；浏览器式源（文件行）不走海报网格，不触发。
  /// 2.2.44：按卡所属源配对——只预取当前列表内的卡、源用列表所属源，
  /// 换源后残留旧卡的焦点不触发（跨源误调实锤见 HomeController
  /// _listSiteKey 注释）。
  void _onFocusCard(T4Vod vod) {
    if (!controller.ownsVod(vod)) return;
    final site = controller.listSite;
    if (site == null) return;
    DetailPrefetcher.onFocusedPoster(site, vod);
  }

  /// 搜索入口：进搜索页（与点播页「搜索」按钮同款目的地）。
  void _openSearch() => _navDebored(() => Get.toNamed(Routes.search));

  void _openHistory() => _navDebored(() => Get.toNamed(Routes.history));

  /// 卡片布局切换（与点播页共享面板，7 种布局）
  Future<void> _pickCardLayout() async {
    final picked = await showVodLayoutPicker<VodCardLayout>(
      context,
      current: vodCardLayout.layout.value,
    );
    if (picked == null || picked == vodCardLayout.layout.value) return;
    vodCardLayout.set(picked); // Rx 全局控制器：只重建依赖处，不再全 App 重建
    SmartDialog.showToast('已切换「${picked.label}」布局');
  }

  /// 「正在热播」横滑行：封面高度复算走 vod_grid 的比例常量
  /// （封面 = 宽/kPosterAspectRatio，文字区 kCardTextExtent），比例契约单点。
  /// TV 档卡宽 129（原型 6 卡均分）；焦点到底自动滚出下一屏由 SDK 遍历的
  /// Scrollable.ensureVisible 兜底，无需自写滚动
  Widget _hotRow(BuildContext context) {
    final tvForm = isLandscapeUiForm;
    final cardWidth = tvForm ? Ds.tvHotCardWidth : 124.0;
    return SizedBox(
      height: cardWidth / kPosterAspectRatio + kCardTextExtent,
      child: ListView.separated(
        padding: EdgeInsets.symmetric(horizontal: _hPad),
        scrollDirection: Axis.horizontal,
        itemCount: _hotPool.length,
        separatorBuilder: (_, _) =>
            SizedBox(width: tvForm ? 12 : 10),
        itemBuilder: (context, i) {
          final vod = _hotPool[i];
          return SizedBox(
            width: cardWidth,
            child: VodCard(
              vod: vod,
              // 点击登记所在列表（todo9#3 续播下一部：横滑 Feed 独立构造
              // 不经 VodGridSliver，需单独注册）
              onTap: () {
                DetailSourceQueue.register(_hotPool);
                controller.openDetail(vod);
              },
              onFocusChange: (focused) {
                if (focused) _onFocusCard(vod);
              },
            ),
          );
        },
      ),
    );
  }
}

/// 接口眼睛（2.1.18）：「切换接口」面板每行接口右边的无痕开关。
/// 睁眼 = 该接口看片记历史（默认，全部接口初始都是睁眼）；闭眼 = 该接口
/// 全无痕（看片不写历史）。面板打开时只快照一次、不响应式重建，眼睛
/// 自持图标态；点一下切换并弹提示说明，点眼睛不触发行选中
/// （IconButton 自己接手势，不冒泡到行 onTap）。
/// 2.1.19：本地文件夹行也补眼睛——门按作用域存（接口 `profile:<id>`、
/// 文件夹 `folder:<路径>`），widget 改传 scopeKey，toast 用显示名。
class _InterfaceIncognitoEye extends StatefulWidget {
  const _InterfaceIncognitoEye({
    required this.scopeKey,
    required this.displayName,
  });

  /// 作用域键：接口行 `'profile:<id>'`，文件夹行 `'folder:<路径>'`
  final String scopeKey;

  /// toast 里显示的名字：接口名 / 文件夹显示名
  final String displayName;

  @override
  State<_InterfaceIncognitoEye> createState() =>
      _InterfaceIncognitoEyeState();
}

class _InterfaceIncognitoEyeState extends State<_InterfaceIncognitoEye> {
  late bool _incognito;

  @override
  void initState() {
    super.initState();
    _incognito = SiteController.to.isScopeIncognito(widget.scopeKey);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return IconButton(
      icon: Icon(
        _incognito
            ? Icons.visibility_off_outlined
            : Icons.visibility_outlined,
        size: 20,
        color: _incognito ? AppColors.text2 : cs.primary,
      ),
      onPressed: () {
        final next = !_incognito;
        setState(() => _incognito = next);
        SiteController.to.setScopeIncognito(widget.scopeKey, next);
        SmartDialog.showToast(next
            ? '「${widget.displayName}」已闭眼：看片不记历史'
            : '「${widget.displayName}」已睁眼：看片记历史');
      },
    );
  }
}
