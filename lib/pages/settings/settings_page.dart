import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/breakpoints.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/pages/common/focus/ds_focus_scope.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/common/focus/focus_wrap.dart';
import 'package:ds_player/pages/settings/parse_manage_page.dart';
import 'package:ds_player/pages/settings/tabs/about_tab.dart';
import 'package:ds_player/pages/settings/tabs/appearance_tab.dart';
import 'package:ds_player/pages/settings/tabs/data_tab.dart';
import 'package:ds_player/pages/settings/tabs/player_tab.dart';
import 'package:ds_player/pages/settings/tabs/site_manage_tab.dart';
import 'package:flutter/services.dart'
    show
        KeyDownEvent,
        KeyEvent,
        KeyRepeatEvent,
        LogicalKeyboardKey;
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 设置页：源配置 / 播放器 / 外观 / 数据 / 关于。
/// TV/横屏档（原型 06）：顶部 Tab 换左分组栏 196dp（遥控省一次切换），
/// 右侧行卡单列；竖屏/桌面窄窗保持顶部 Tab。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, this.initialTab = 0});

  final int initialTab;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController =
      TabController(length: 5, vsync: this, initialIndex: widget.initialTab);

  /// TV 档分区焦点（对标壳 Rail 定稿，docs/ui/TV-FOCUS-NAV-DESIGN.md
  /// §十三）：侧栏/内容区各一个 scope；侧栏 ↑↓ 域内线性循环、→ 进内容
  /// 区；内容区困域（按左不再几何逃回侧栏），唯一逃离通道 = 返回键
  final _tabsScope = FocusScopeNode();
  final _contentScope = FocusScopeNode();

  /// 侧栏组项持久焦点节点表：返回键从内容区逃离时落「当前组项」
  final _tabNodes = <int, FocusNode>{};

  FocusNode _tabNodeFor(int i) =>
      _tabNodes.putIfAbsent(i, () => FocusNode(debugLabel: 'settings.snav.$i'));

  static const _tabs = ['源管理', '播放器', '外观', '数据', '关于'];

  static const _tabIcons = [
    Icons.link,
    Icons.play_circle_outline,
    Icons.palette_outlined,
    Icons.auto_awesome_outlined,
    Icons.storage_outlined,
    Icons.info_outline,
  ];

  @override
  void initState() {
    super.initState();
    // 自动化：设置页 tab 按语义 id 可达（`tap settings.tab.2` 切外观等）
    UiActions.bindScope('settings', {
      for (var i = 0; i < _tabs.length; i++)
        'settings.tab.$i': () => _tabController.animateTo(i),
      // 解析管理直达（播放器 tab 内深层入口，遥控遍历停靠点多）
      'settings.parse':
          () => Get.to<void>(() => const ParseManagePage()),
    });
    // 切组动画结束后消费待聚焦目标（见 _activateTab）
    _tabController.addListener(_onTabTick);
    // TV 档初始焦点落侧栏「当前组项」（竖屏档无侧栏不参与；postFrame
    // 因 isWideLayout 类判定依赖 MediaQuery 首帧）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !isLandscapeUiForm || _tabsScope.context == null) return;
      _tabNodeFor(widget.initialTab.clamp(0, _tabs.length - 1)).requestFocus();
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('settings');
    _tabController.removeListener(_onTabTick);
    _tabController.dispose();
    _tabsScope.dispose();
    _contentScope.dispose();
    for (final n in _tabNodes.values) {
      n.dispose();
    }
    super.dispose();
  }

  /// OK 激活侧栏项：切组 + **焦点确定性落到目标页第一个可聚焦元素**
  /// （2026-09-27 用户拍板：nextFocus 模糊语义导致「按了不知道焦点去
  /// 哪儿」）。TabBarView 切页是异步动画——挂 tick 监听等 index 稳定、
  /// 目标页挂载完成后再聚焦，否则聚焦到旧页节点。
  /// 同组重复 OK：animateTo 相同 index 是 no-op（TabController._changeIndex
  /// 直接 return、listener 不触发），必须就地聚焦
  void _activateTab(int i) {
    if (i == _tabController.index) {
      _focusFirstOfContent();
      return;
    }
    _pendingFocusTab = i;
    _tabController.animateTo(i);
  }

  /// 待聚焦的组下标：切组动画结束后消费（同组重复 OK 也重新聚焦首元素）
  int? _pendingFocusTab;

  void _onTabTick() {
    if (_pendingFocusTab == null || _tabController.indexIsChanging) return;
    _pendingFocusTab = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusFirstOfContent();
    });
  }

  /// 显式聚焦内容区**遍历序第一个**可聚焦元素（= 各组页面视觉首项）。
  /// 供 OK 激活侧栏项使用
  void _focusFirstOfContent() {
    final nodes = _contentScope.traversalDescendants
        .where((n) => n.canRequestFocus && !n.skipTraversal)
        .toList();
    if (nodes.isNotEmpty) nodes.first.requestFocus();
  }

  /// 侧栏域键层拦截（挂侧栏容器 Focus.onKeyEvent，勿挂 scope Actions——
  /// 焦点项 DsFocusable 会先消费方向键，scope 级收不到，壳 Rail 同款实锤）：
  /// ↑↓ 域内线性循环。**按右不再进内容区**（2026-09-27 用户拍板：没点
  /// 确认键不该获得对应页面的焦点——进入唯一通道 = OK 激活，见
  /// _activateTab）。← 与其余键放行（域内几何移动无候选自然不动）
  KeyEventResult _onTabsKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (!isFocusWithinScope(_tabsScope)) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp:
        moveFocusWrapInScope(_tabsScope, forward: false);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        moveFocusWrapInScope(_tabsScope, forward: true);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  /// 返回键分层（仅 TV 档）：**打开中的三点菜单优先关闭**（TV 菜单注册
  /// 表，BACK 的 popRoute 通道不经 KeyEvent 只能在此拦）；焦点在内容区
  /// → 焦点回侧栏当前组项；焦点已在侧栏 → 真正 pop 设置页回壳
  void _onBackInvoked(bool didPop, Object? result) {
    if (didPop) return;
    if (TvMenuRegistry.closeAny()) return;
    // BACK 的 KeyEvent 通道已关菜单（焦点已被 _restoreFocus 送回锚点行）：
    // 本次返回视为已消费，跳过分层（否则焦点又被送去侧栏）
    if (TvMenuRegistry.backConsumedRecently()) return;
    if (isFocusWithinScope(_contentScope)) {
      final safe = _tabController.index.clamp(0, _tabs.length - 1);
      final node = _tabNodes[safe];
      if (node != null && node.context != null) {
        node.requestFocus();
        return;
      }
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDesktop =
        MediaQuery.sizeOf(context).width > Bp.tablet || isLandscapeUiForm;
    final tvForm = isLandscapeUiForm;
    return PopScope(
      // TV 档返回分层（焦点在内容区回侧栏当前组项；侧栏上才真正退出）；
      // 竖屏/桌面档 canPop 直通系统默认返回
      canPop: !tvForm,
      onPopInvokedWithResult: _onBackInvoked,
      child: Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        // TV 档标题带当前分组名（原型 06「设置 · 外观」）
        title: tvForm
            ? AnimatedBuilder(
                animation: _tabController,
                builder: (context, _) {
                  final safe = _tabController.index.clamp(0, _tabs.length - 1);
                  return Text('设置 · ${_tabs[safe]}');
                },
              )
            : const Text('设置'),
        bottom: tvForm
            ? null
            : TabBar(
                controller: _tabController,
                isScrollable: isDesktop,
                tabAlignment: isDesktop ? TabAlignment.start : TabAlignment.fill,
                // fill 均分后 5 tab 每 ~78dp，3 字标题 + 默认 12dp 水平 padding
                // 恰好超宽被截断（源管理/播放器实锤）——收窄 padding 放下
                labelPadding:
                    EdgeInsets.symmetric(horizontal: isDesktop ? 12 : 6),
                dividerColor: cs.outlineVariant,
                tabs: [for (final t in _tabs) Tab(text: t)],
              ),
      ),
      body: SafeArea(
        top: false,
        child: tvForm
            ? _tvSettingsBody(context, cs)
            : TabBarView(
                controller: _tabController,
                children: const [
                  SiteManageTab(),
                  PlayerTab(),
                  AppearanceTab(),
                  DataTab(),
                  AboutTab(),
                ],
              ),
      ),
      ),
    );
  }

  /// TV 档体：左分组栏 196dp（原型 06 .snav，5 组固定遍历顺序）+
  /// 右侧当前组内容（TabBarView 无 TabBar 头照常工作）。
  /// 焦点分区对标壳 Rail（§十三）：侧栏 scope 键层拦截 ↑↓ 循环/→ 进
  /// 内容；内容区独立 scope 困域，按左不逃回侧栏
  Widget _tvSettingsBody(BuildContext context, ColorScheme cs) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 拦截必须挂 Focus.onKeyEvent 而非 scope 级 Actions：焦点项的
        // DsFocusable 自带 DirectionalFocusAction 先消费方向键（壳 Rail
        // 同款实锤，2026-09-26）
        Focus(
          onKeyEvent: _onTabsKey,
          child: DsFocusScope(
            node: _tabsScope,
            child: Container(
              width: 196,
              margin: const EdgeInsets.fromLTRB(24, 12, 0, 12),
              padding:
                  const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerLow,
                borderRadius: BorderRadius.circular(14),
                border: AppColors.cardBorder,
              ),
              child: AnimatedBuilder(
                animation: _tabController,
                builder: (context, _) {
                  final current =
                      _tabController.index.clamp(0, _tabs.length - 1);
                  return Column(
                    children: [
                      for (var i = 0; i < _tabs.length; i++)
                        _snavItem(context, cs, i, current == i),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
        const SizedBox(width: 18),
        Expanded(
          // 内容区独立 scope 无边界回调：方向键到域边即停（焦点困域，
          // 逃离唯一通道 = 返回键 → _onBackInvoked 交回侧栏当前组项）
          child: DsFocusScope(
            node: _contentScope,
            child: TabBarView(
              controller: _tabController,
              children: const [
                SiteManageTab(),
                PlayerTab(),
                AppearanceTab(),
                DataTab(),
                AboutTab(),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 分组项（原型 .sni）：38dp 行、选中 primary-soft 底 + 左缘 3dp 指示条
  Widget _snavItem(BuildContext context, ColorScheme cs, int i, bool selected) {
    final tint = selected ? cs.primary : AppColors.text2;
    return SizedBox(
      width: double.infinity,
      height: 38,
      child: Stack(
        alignment: Alignment.centerLeft,
        children: [
          DsFocusable(
            showBadge: false,
            borderRadius: 10,
            // 外部持久节点：返回键从内容区逃离时按组下标落「当前组项」
            focusNode: _tabNodeFor(i),
            onActivate: () => _activateTab(i),
            child: GestureDetector(
              onTap: () => _tabController.animateTo(i),
              behavior: HitTestBehavior.opaque,
              child: Container(
                width: double.infinity,
                height: 38,
                padding: const EdgeInsets.only(left: 10),
                decoration: selected
                    ? BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                      )
                    : null,
                child: Row(
                  children: [
                    Icon(_tabIcons[i], size: 18, color: tint),
                    const SizedBox(width: 9),
                    Text(
                      _tabs[i],
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w500,
                        color: tint,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // 左缘指示条（原型 .sni.on::before：贴项左缘 3dp）
          if (selected)
            Positioned(
              left: 0,
              top: 10,
              bottom: 10,
              child: Container(
                width: 3,
                decoration: BoxDecoration(
                  color: cs.primary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
