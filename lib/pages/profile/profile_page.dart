import 'package:ds_player/utils/theme_utils.dart';
import 'package:ds_player/common/constants.dart';
import 'package:ds_player/main.dart' show MyApp;
import 'package:ds_player/models/common/theme/theme_color_type.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/shell/shell_page.dart' show ShellController;
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show formatBytes;
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';

/// 「我的」tab：品牌 Hero 卡 + 快捷宫格 + 底部锚定菜单组（docs/ui/PROFILE-DESIGN.md）。
/// 布局关键：SliverFillRemaining(hasScrollBody:false) + Spacer——正常屏高菜单组
/// 贴住底部导航栏、设置行收底；小屏内容超高时整页可滚。
/// 取色全部运行时经 Theme.of(context).colorScheme 派生，跟随「外观-主体色」。
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  bool _clearing = false;

  /// 色带滚动：选中项滚进可视区（色点 35 + 右距 9）
  late final ScrollController _swatchCtrl = ScrollController(
    initialScrollOffset: (Pref.customColor * 44 - 120)
        .clamp(0, double.infinity)
        .toDouble(),
  );
  bool _swatchScrolled = false;

  /// 估算 initialScrollOffset 可能超 maxScroll（被弹回 0），且「我的」tab
  /// 启动时未必挂载——在色带真实挂载的那一帧后按 maxScrollExtent 纠正
  void _scrollSwatchToSelectedOnce() {
    if (_swatchScrolled) return;
    _swatchScrolled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_swatchCtrl.hasClients) {
        _swatchCtrl.jumpTo(
          (Pref.customColor * 44 - 120)
              .clamp(
                0.0,
                _swatchCtrl.position.maxScrollExtent,
              )
              .toDouble(),
        );
      }
    });
  }

  @override
  void initState() {
    super.initState();
    // 页面可交互控件注册语义 id（DebugAutomation `tap <id>`，禁坐标铁律）
    UiActions.bindScope('profile', {
      'profile.stat.fav': () => Get.toNamed(Routes.favorite),
      'profile.stat.history': () => Get.toNamed(Routes.history),
      'profile.stat.sources': _openSourceManage,
      'profile.grid.history': () => Get.toNamed(Routes.history),
      'profile.grid.plugins': () => Get.toNamed(Routes.plugins),
      // Py 源管理/实验室已迁入实验室（2026-10-20 用户需求），「我的」页不再
      // 展示这两行；以下 id 保留为兼容入口（外部自动化/旧脚本仍可用），
      // 统一走 lab 智能跳转：实验室 tab 开着就切 tab，否则按路由压栈
      'profile.menu.py': () => Get.toNamed(Routes.pySources),
      'profile.menu.lab': _openLab,
      'profile.menu.cache': _clearCache,
      'profile.menu.disclaimer': () => Get.toNamed(Routes.disclaimer),
      'profile.menu.changelog': () => Get.toNamed(Routes.changelog),
      'profile.menu.settings': () => Get.toNamed(Routes.settings),
      // 主题快捷区块（docs/ui/PROFILE-THEME-DESIGN.md）
      'profile.theme.more': () => Get.toNamed(Routes.settings, arguments: 2),
      'profile.theme.mode.light': () => _setThemeMode(ThemeMode.light),
      'profile.theme.mode.dark': () => _setThemeMode(ThemeMode.dark),
      'profile.theme.mode.system': () => _setThemeMode(ThemeMode.system),
      'profile.theme.picker': () => _showColorPickerDialog(context),
    });
  }

  /// 「源」统计入口：设置-源管理 tab（统计点播配置 + 自定义源总数）
  void _openSourceManage() => Get.toNamed(Routes.settings, arguments: 0);

  /// 实验室入口（2026-10-13 迁入；2026-10-20 实验室变常驻 tab）：有 tab
  /// 切 tab、无 tab 走路由——避免同时存在「tab 内 LabPage」与「路由 LabPage」
  void _openLab() {
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.openLabTab();
      return;
    }
    Get.toNamed(Routes.lab);
  }

  @override
  void dispose() {
    UiActions.unbindOwner('profile');
    _swatchCtrl.dispose();
    super.dispose();
  }

  /// 在线状态点的语义绿（原型 #7CFFB2，状态色不随主题）
  static const Color _statusGreen = Color(0xFF7CFFB2);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 背景图启用时页底透明透出壳子背景层（AppBackground）
      backgroundColor: AppBackground.scaffoldColor,
      body: SafeArea(
        bottom: false,
        // SingleChildScrollView+minHeight 而非 SliverFillRemaining：
        // 大屏内容≤视口 → Spacer 撑开菜单组贴底、无滚量不滚（等价旧观感）；
        // 小屏/内容超视口 → 整页可滚露出设置行。旧 SliverFillRemaining
        // 超高时滚不动+设置卡内层列表拦手势，设置行永远看不到（2026-09-18 实锤）
        child: LayoutBuilder(
          builder: (context, cons) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: cons.maxHeight),
              // IntrinsicHeight 给 Column 有界高度：滚动视图里 Spacer(flex)
              // 遇无界约束直接布局失败整页空白（unbounded RenderFlex 实锤），
              // 官方 sticky-footer-with-scroll 标准配方
              child: IntrinsicHeight(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                      child: _buildHero(context),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                      child: _buildQuickGrid(context),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                      child: _buildThemeCard(context),
                    ),
                    const Spacer(),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: _buildMenuGroup(context),
                    ),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── Hero 品牌资料卡 ─────────────────────────────────────────────

  Widget _buildHero(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = cs.brightness == Brightness.dark;
    // 背景图开启时切毛玻璃卡：文字回 onSurface 体系、不画光斑（设计 §四）
    final glass = AppBackground.enabled;

    final Color titleColor = glass ? cs.onSurface : Colors.white;
    final Color subColor = glass
        ? cs.onSurfaceVariant
        : Colors.white.withValues(alpha: .78);
    final Color dividerColor = glass
        ? cs.outlineVariant
        : Colors.white.withValues(alpha: .22);
    final Color avatarBorder = glass
        ? cs.primary.withValues(alpha: .5)
        : Colors.white.withValues(alpha: .5);
    final Color statSplash = glass
        ? cs.onSurface.withValues(alpha: .08)
        : Colors.white.withValues(alpha: .12);

    final content = Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              // app 真实图标（mipmap ic_launcher 拷入 assets）
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: avatarBorder, width: 1.5),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(2.5),
                  child: ClipOval(
                    child: Image.asset(
                      'assets/images/app_icon.png',
                      width: 45,
                      height: 45,
                      fit: BoxFit.cover,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            Constants.appName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              letterSpacing: .5,
                              color: titleColor,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            color: glass
                                ? cs.primary.withValues(alpha: .12)
                                : Colors.white.withValues(alpha: .2),
                            border: Border.all(
                              color: glass
                                  ? cs.outlineVariant
                                  : Colors.white.withValues(alpha: .35),
                            ),
                          ),
                          child: Text(
                            Constants.appVersion,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: subColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    _buildSourceLine(subColor),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(height: 1, color: dividerColor),
          _buildStats(titleColor, subColor, statSplash),
        ],
      ),
    );

    final Widget card;
    if (glass) {
      // 玻璃质感开启时 Hero 降一档填充透明度让背景透出来（BackdropFilter
      // 模糊兜底可读性）；玻璃关时退回不透明 surface 避免文字压在原图上
      final baseFill = AppBackground.glassSurface(cs.brightness);
      final heroFill = baseFill == null
          ? cs.surfaceContainerLow
          : baseFill.withValues(alpha: baseFill.a * 0.72);
      card = ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: AppBackground.glassBar(
          cs.brightness,
          Material(
            type: MaterialType.transparency,
            child: Ink(
              decoration: BoxDecoration(
                color: heroFill,
                border: AppBackground.glassBorder(cs.brightness),
              ),
              child: content,
            ),
          ),
        ),
      );
    } else {
      card = ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: Material(
          type: MaterialType.transparency,
          child: Ink(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  cs.primary,
                  Color.lerp(cs.primary, Colors.black, isDark ? .22 : .15)!,
                ],
              ),
              boxShadow: [
                BoxShadow(
                  color: cs.primary.withValues(alpha: isDark ? .35 : .28),
                  blurRadius: 26,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: Stack(
              children: [
                // 装饰光斑：右上大圆 + 右下小圆（低透明白，随渐变卡裁切）
                Positioned(
                  right: -46,
                  top: -52,
                  child: _lightSpot(170, .14),
                ),
                Positioned(
                  right: 36,
                  bottom: -64,
                  child: _lightSpot(120, .08),
                ),
                content,
              ],
            ),
          ),
        ),
      );
    }
    return card;
  }

  Widget _lightSpot(double size, double alpha) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: Colors.white.withValues(alpha: alpha),
      ),
    );
  }

  /// 当前源状态行（Obx 响应源切换）；无源时给引导文案
  Widget _buildSourceLine(Color subColor) {
    return Obx(() {
      final site = SiteController.to.current.value;
      return Row(
        children: [
          if (site != null)
            Container(
              width: 6,
              height: 6,
              margin: const EdgeInsets.only(right: 5),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _statusGreen,
                boxShadow: [
                  BoxShadow(
                    color: _statusGreen.withValues(alpha: .6),
                    blurRadius: 6,
                  ),
                ],
              ),
            ),
          Flexible(
            child: Text(
              site?.name ?? '未配置源 · 在源管理中添加',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: subColor,
              ),
            ),
          ),
        ],
      );
    });
  }

  // ── 主题快捷区块（docs/ui/PROFILE-THEME-DESIGN.md，2026-09-18）──────
  // 单一事实源：直读直写 设置-外观 同键（themeMode/customColor + 同款写入
  // 三件套），不建新状态；卡片质感对齐 Hero 规则（背景图启用时毛玻璃）。

  Widget _buildThemeCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color:
            AppBackground.glassSurface(cs.brightness) ?? cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: AppColors.cardBorder,
        boxShadow: AppColors.cardShadow,
      ),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 头部行：标题 + 更多外观设置入口（低频项不搬家）
          Row(
            children: [
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  color: cs.primary.withValues(alpha: .12),
                ),
                child: Icon(
                  Icons.palette_outlined,
                  size: 14,
                  color: cs.primary,
                ),
              ),
              const SizedBox(width: 7),
              const Text(
                '主题',
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              // TV：入口文字钮（DsFocusBox 补焦点视觉，二期）
              DsFocusBox(
                borderRadius: 6,
                onActivate: () => Get.toNamed(Routes.settings, arguments: 2),
                child: InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: () => Get.toNamed(Routes.settings, arguments: 2),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 3,
                    ),
                    child: Text(
                      '更多外观设置 ›',
                      style: TextStyle(fontSize: 11, color: cs.primary),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // 主题模式三段（与外观页同款组件同键）
          SizedBox(
            height: 36,
            child: SegmentedButton<ThemeMode>(
              showSelectedIcon: false,
              style: const ButtonStyle(
                textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 12)),
              ),
              segments: const [
                ButtonSegment(value: ThemeMode.light, label: Text('亮色')),
                ButtonSegment(value: ThemeMode.dark, label: Text('暗色')),
                ButtonSegment(value: ThemeMode.system, label: Text('跟随系统')),
              ],
              selected: {Pref.themeMode},
              onSelectionChanged: (modes) {
                GStorage.setting.put('themeMode', modes.first.index);
                ThemeUtils.bumpRevision();
              },
            ),
          ),
          const SizedBox(height: 9),
          // 「主题色」标签行：动态取色生效时提示去外观页关闭
          Row(
            children: [
              Text(
                '主题色',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
              const Spacer(),
              if (MyApp.dynamicColorActive)
                DsFocusBox(
                  borderRadius: 6,
                  onActivate: () => Get.toNamed(Routes.settings, arguments: 2),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () => Get.toNamed(Routes.settings, arguments: 2),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Text(
                        '动态取色中 · 点此去外观页关闭',
                        style: TextStyle(
                          fontSize: 10,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 5),
          // 色带单行横滑（快速直选）+ 「›」弹全量网格
          Row(
            children: [
              Expanded(
                child: IgnorePointer(
                  ignoring: MyApp.dynamicColorActive,
                  child: Opacity(
                    opacity: MyApp.dynamicColorActive ? 0.38 : 1,
                    child: Builder(
                      builder: (context) {
                        _scrollSwatchToSelectedOnce();
                        return SingleChildScrollView(
                          controller: _swatchCtrl,
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            children: [
                              for (var i = 0; i < colorThemeTypes.length; i++)
                                Padding(
                                  padding: const EdgeInsets.only(right: 9),
                                  child: _colorDot(
                                    context,
                                    colorThemeTypes[i],
                                    i,
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 2),
              _moreColorsButton(context),
            ],
          ),
        ],
      ),
    );
  }

  /// 主题色写入三件套（与外观页 _colorSwatch onTap 逐字同款）
  void _applyColor(int index) {
    GStorage.setting.put('customColor', index);
    AppColors.applyThemeColor(index);
    ThemeUtils.bumpRevision();
    if (_swatchCtrl.hasClients) {
      _swatchCtrl.animateTo(
        (index * 44 - 120)
            .clamp(
              0.0,
              _swatchCtrl.position.maxScrollExtent,
            )
            .toDouble(),
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    }
  }

  void _setThemeMode(ThemeMode mode) {
    if (Pref.themeMode == mode) return;
    GStorage.setting.put('themeMode', mode.index);
    ThemeUtils.bumpRevision();
  }

  /// 色带色点（36 圆；渐变项画渐变；选中=外描边 + 右下角对勾徽标）
  Widget _colorDot(BuildContext context, ColorTheme theme, int index) {
    final cs = Theme.of(context).colorScheme;
    final selected = Pref.customColor == index;
    // TV：色带色点（DsFocusable 补焦点 + OK 选色，2026-10-07 审计；
    // 外观页 _colorSwatch 同款先例）
    return DsFocusable(
      onActivate: () => _applyColor(index),
      showBadge: false,
      borderRadius: 18,
      child: GestureDetector(
        onTap: () => _applyColor(index),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              width: 35,
              height: 35,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: theme.gradient == null ? theme.color : null,
                gradient: theme.gradient == null
                    ? null
                    : LinearGradient(
                        colors: theme.gradient!,
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                border: Border.all(
                  color: selected ? cs.onSurface : Colors.transparent,
                  width: 2,
                ),
              ),
            ),
            if (selected)
              Positioned(
                right: -2,
                bottom: -2,
                child: Container(
                  width: 15,
                  height: 15,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: cs.onSurface,
                    border: Border.all(
                      color: cs.surfaceContainerLow,
                      width: 1.5,
                    ),
                  ),
                  child: Icon(
                    Icons.check,
                    size: 9,
                    color: cs.surfaceContainerLow,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 「›」圆钮：弹 7×4 全量色板（居中紧凑卡，点遮罩/✕/选中即关）
  Widget _moreColorsButton(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // TV：「›」全量色板入口（DsFocusable 补焦点）
    return DsFocusable(
      onActivate: () => _showColorPickerDialog(context),
      showBadge: false,
      borderRadius: 15,
      child: GestureDetector(
        onTap: () => _showColorPickerDialog(context),
        child: Container(
          width: 30,
          height: 30,
          margin: const EdgeInsets.only(bottom: 4),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: cs.surfaceContainerHigh,
            border: Border.all(color: cs.outlineVariant, width: 1),
          ),
          child: Icon(
            Icons.chevron_right,
            size: 16,
            color: cs.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  Future<void> _showColorPickerDialog(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          final cs = Theme.of(dialogCtx).colorScheme;
          return Dialog(
            backgroundColor: cs.surfaceContainerLow,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 13, 16, 17),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            color: cs.primary.withValues(alpha: .12),
                          ),
                          child: Icon(
                            Icons.palette_outlined,
                            size: 14,
                            color: cs.primary,
                          ),
                        ),
                        const SizedBox(width: 7),
                        const Text(
                          '主题色',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Spacer(),
                        // TV：弹窗关闭钮（DsFocusable 补焦点 + OK 关）
                        DsFocusable(
                          onActivate: () => Navigator.pop(dialogCtx),
                          showBadge: false,
                          borderRadius: 999,
                          autofocus: true,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(999),
                            onTap: () => Navigator.pop(dialogCtx),
                            child: Padding(
                              padding: const EdgeInsets.all(4),
                              child: Icon(
                                Icons.close,
                                size: 15,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 7,
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 8,
                            childAspectRatio: 1,
                          ),
                      itemCount: colorThemeTypes.length,
                      // TV：弹窗色块（DsFocusable 补焦点 + OK 选色）
                      itemBuilder: (ctx, i) => DsFocusable(
                        onActivate: () {
                          _applyColor(i);
                          setDialogState(() {});
                        },
                        showBadge: false,
                        borderRadius: 999,
                        child: GestureDetector(
                          onTap: () {
                            _applyColor(i);
                            setDialogState(() {});
                          },
                          child: _pickerDot(
                            dialogCtx,
                            colorThemeTypes[i],
                            i,
                            setDialogState,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 弹窗网格色点（尺寸随格自适应；选中描边+对勾；点击外层已写入选中态）
  Widget _pickerDot(
    BuildContext context,
    ColorTheme theme,
    int index,
    StateSetter setDialogState,
  ) {
    final cs = Theme.of(context).colorScheme;
    final selected = Pref.customColor == index;
    return Padding(
      padding: const EdgeInsets.all(3),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: theme.gradient == null ? theme.color : null,
              gradient: theme.gradient == null
                  ? null
                  : LinearGradient(
                      colors: theme.gradient!,
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
              border: Border.all(
                color: selected ? cs.onSurface : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          if (selected)
            Positioned(
              right: -2,
              bottom: -2,
              child: Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: cs.onSurface,
                  border: Border.all(color: cs.surfaceContainerLow, width: 1.5),
                ),
                child: Icon(
                  Icons.check,
                  size: 8.5,
                  color: cs.surfaceContainerLow,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 数据三连：收藏/历史/源 实时计数（收藏/历史 = 服务 RxMap 长度，
  /// 源 = SiteController 合成视图数量），点击直达对应页
  Widget _buildStats(Color numberColor, Color labelColor, Color splash) {
    Widget stat(String value, String label, VoidCallback onTap, {String? sub}) {
      return Expanded(
        // TV：数据三连（DsFocusBox 补焦点视觉）
        child: DsFocusBox(
          borderRadius: 10,
          onActivate: onTap,
          child: InkWell(
            onTap: onTap,
            splashColor: splash,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                children: [
                  Text(
                    value,
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: numberColor,
                      height: 1.2,
                    ),
                  ),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 10.5,
                      letterSpacing: 1,
                      color: labelColor,
                    ),
                  ),
                  // 源卡分类小字（2026-09-17）：在线/手动/本地 三段口径
                  if (sub != null)
                    Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 9,
                        color: labelColor.withValues(alpha: 0.85),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    // 授权门（2026-10-20）：未授权时影视统计整块不渲染
    // （收藏/历史/源 都是影视数据，没授权就没有这些数据）。
    // ⚠️ 判断必须在 Obx **之外**：Obx 内直接 return 空盒 = 零 Rx 依赖，
    // GetX 会判「improper use」整块红屏（首页同款坑，2026-10-20 真机实锤）
    if (!ProCatalog.mediaVisible) return const SizedBox.shrink();

    return Obx(() {
      final favCount = FavoriteService.to.favorites.length;
      final hisCount = HistoryService.to.histories.length;
      final counts = SiteController.to.siteCounts;
      return Row(
        children: [
          stat(_fmtCount(favCount), '收藏', () => Get.toNamed(Routes.favorite)),
          stat(_fmtCount(hisCount), '历史', () => Get.toNamed(Routes.history)),
          stat(
            _fmtCount(SiteController.to.sites.length),
            '源',
            _openSourceManage,
            sub: '在线${counts.online} 手动${counts.manual} 本地${counts.local}',
          ),
        ],
      );
    });
  }

  String _fmtCount(int n) => n > 999 ? '999+' : '$n';

  // ── 快捷宫格 ────────────────────────────────────────────────────

  Widget _buildQuickGrid(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    Widget tile(IconData icon, String label, VoidCallback onTap) {
      return Expanded(
        // TV：快捷宫格卡（DsFocusBox 补焦点视觉）
        child: DsFocusBox(
          borderRadius: 14,
          onActivate: onTap,
          child: Material(
            color:
                AppBackground.glassSurface(cs.brightness) ??
                cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 12, 4, 10),
                child: Column(
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        color: cs.primary.withValues(alpha: .12),
                      ),
                      child: Icon(icon, size: 21, color: cs.primary),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    // 授权门（2026-10-20）：观看历史/离线下载属于影视功能，未授权时不渲染；
    // 音乐库/插件中心/手机推送保留（非影视入口）
    final media = ProCatalog.mediaVisible;
    return Row(
      children: [
        if (media) ...[
          tile(Icons.history, '观看历史', () => Get.toNamed(Routes.history)),
          const SizedBox(width: 10),
        ],
        tile(
          Icons.extension_outlined,
          '插件中心',
          () => Get.toNamed(Routes.plugins),
        ),
        const SizedBox(width: 10),
        // 手机推送（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md §5.4）：二维码引导页
        tile(Icons.send_outlined, '手机推送', () => Get.toNamed(Routes.push)),
      ],
    );
  }

  // ── 底部锚定菜单组 ──────────────────────────────────────────────

  Widget _buildMenuGroup(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 不钉固定高（曾 351 = 老 5 行预算，「编程调试」行加入后内容 363 差
    // 12px 直接 RenderFlex 溢出——TV 横屏黄黑条实锤 2026-10-08）：外壳是
    // SingleChildScrollView 整页滚动配方，内容超高时整页滚即可露出全部
    // 行；内容≤视口时外层 Spacer 照旧撑开贴底。勿再给本卡片钉高。
    // 内层也不要包 ListView（无滚量拦外层手势，页面滚不动实锤见下）
    return Material(
      color:
          AppBackground.glassSurface(cs.brightness) ?? cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 书架（2026-10-20 用户拍板）：**不在「我的」页给入口**——它是
          // 「系统可选开启的常驻底栏 tab」，开关就在外观页；没开就当作
          // 用户不需要这个功能，不在别处留后门入口。
          _cacheRow(context),
          Container(height: 1, color: cs.outlineVariant),
          _menuRow(
            context,
            icon: Icons.verified_user_outlined,
            title: '免责声明',
            subtitle: '使用前请阅读完整条款',
            onTap: () => Get.toNamed(Routes.disclaimer),
          ),
          Container(height: 1, color: cs.outlineVariant),
          _menuRow(
            context,
            icon: Icons.article_outlined,
            title: '更新日志',
            subtitle: '查看版本演进与功能更新',
            onTap: () => Get.toNamed(Routes.changelog),
          ),
          Container(height: 1, color: cs.outlineVariant),
          _menuRow(
            context,
            icon: Icons.settings_outlined,
            title: '设置',
            emphasized: true,
            onTap: () => Get.toNamed(Routes.settings),
          ),
        ],
      ),
    );
  }

  /// 通用菜单行；emphasized = 设置强调行（primary tint 图标 + primary 加粗标题）；
  /// subtitle = 双行结构（标题下加副标题，如免责声明行），无则保持单行
  Widget _menuRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    required VoidCallback? onTap,
    bool emphasized = false,
    Widget? trailing,
    String? subtitle,
  }) {
    final cs = Theme.of(context).colorScheme;
    // TV：菜单行（DsFocusBox 补焦点视觉；onTap 可空 = 禁用态不接焦点）
    return DsFocusBox(
      onActivate: onTap,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: emphasized ? 56 : (subtitle != null ? 62 : 52),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(9),
                    color: emphasized
                        ? cs.primary.withValues(alpha: .12)
                        : cs.surfaceContainerHigh,
                  ),
                  child: Icon(
                    icon,
                    size: 16,
                    color: emphasized ? cs.primary : cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: subtitle == null
                      ? Text(
                          title,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: emphasized
                                ? FontWeight.w600
                                : FontWeight.w400,
                            color: emphasized ? cs.primary : cs.onSurface,
                          ),
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              style: TextStyle(
                                fontSize: 14,
                                color: cs.onSurface,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              style: TextStyle(
                                fontSize: 11,
                                color: cs.outline,
                              ),
                            ),
                          ],
                        ),
                ),
                if (trailing != null) ...[
                  trailing,
                  const SizedBox(width: 6),
                ],
                Icon(Icons.chevron_right, size: 16, color: cs.outline),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 清理图片缓存：确认 → 清空 → toast（v1 流程原样保留）
  Future<void> _clearCache() async {
    final ok = await confirmAction(
      context,
      content: '确定清理图片缓存？缓存会在浏览时自动重建。',
      confirmText: '清理',
    );
    if (!ok) return;
    if (!mounted) return;
    setState(() => _clearing = true);
    try {
      final size = await T4ImageCache.totalSize();
      await T4ImageCache.clear();
      SmartDialog.showToast(size == 0 ? '暂无缓存可清理' : '已清理 ${formatBytes(size)}');
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  /// 清理图片缓存：trailing 实时显示占用，点击清空并提示（流程与 v1 一致）
  Widget _cacheRow(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return _menuRow(
      context,
      icon: Icons.cleaning_services_outlined,
      title: '清理图片缓存',
      onTap: _clearing ? null : _clearCache,
      trailing: FutureBuilder<int>(
        future: T4ImageCache.totalSize(),
        builder: (context, snap) {
          final size = snap.data ?? 0;
          return Text(
            size == 0 ? '暂无缓存' : formatBytes(size),
            style: TextStyle(fontSize: 11.5, color: cs.outline),
          );
        },
      ),
    );
  }
}
