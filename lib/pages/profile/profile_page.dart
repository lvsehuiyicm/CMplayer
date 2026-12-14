import 'package:collection/collection.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/site/boot_guard.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/epg_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show formatBytes;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';

/// 「我的」tab：统计卡 + 源管理卡 + 菜单组（docs/ui/PROFILE-DESIGN.md）。
/// 布局：三张卡自上而下贴着排，菜单组不再贴底（Stage 8 跟进：Spacer 拿掉，
/// 卡片往上收）；内容超高时整页可滚。主题入口已拿掉（2.2.12：我的页主题卡
/// 是设置-外观的重复快捷方式，换主题去设置 → 外观）。
/// 取色全部运行时经 Theme.of(context).colorScheme 派生，跟随「外观-主体色」。
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  bool _clearing = false;
  bool _clearingAll = false;

  @override
  void initState() {
    super.initState();
    // 页面可交互控件注册语义 id（DebugAutomation `tap <id>`，禁坐标铁律）
    UiActions.bindScope('profile', {
      'profile.stat.fav': () => Get.toNamed(Routes.favorite),
      'profile.stat.history': () => Get.toNamed(Routes.history),
      'profile.stat.sources': _openSourceManage,
      // 源管理卡入口（独立源管理页；整卡可点，原菜单组「源管理」行已拿掉）
      'profile.sourceCard.open': _openSourceManage,
      'profile.menu.cache': _clearCache,
      'profile.menu.cache_all': _clearAllCache,
      'profile.menu.disclaimer': () => Get.toNamed(Routes.disclaimer),
      'profile.menu.settings': () => Get.toNamed(Routes.settings),
    });
  }

  /// 「源」统计入口：独立源管理页（统计点播配置 + 自定义源总数）
  void _openSourceManage() => Get.toNamed(Routes.sourceManage);

  @override
  void dispose() {
    UiActions.unbindOwner('profile');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 背景图启用时页底透明透出壳子背景层（AppBackground）
      backgroundColor: AppBackground.scaffoldColor,
      body: SafeArea(
        bottom: false,
        // SingleChildScrollView+minHeight 而非 SliverFillRemaining：
        // 卡片自上而下贴着排（Spacer 已拿掉，菜单组不再贴底）；
        // 内容超视口 → 整页可滚露出设置行。旧 SliverFillRemaining
        // 超高时滚不动+设置卡内层列表拦手势，设置行永远看不到（2026-09-18 实锤）
        child: LayoutBuilder(
          builder: (context, cons) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: cons.maxHeight),
              // IntrinsicHeight 给 Column 有界高度，避免滚动视图里
              // Column 无界约束布局失败整页空白（unbounded RenderFlex 实锤）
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
                      child: _buildSourceCard(context),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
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

  // ── 统计卡（原 Hero 品牌资料卡：Stage 8 去掉顶部品牌行——图标/应用名/
  // 版本徽章/当前源行——只剩收藏/历史/源三连；卡片外壳与玻璃/渐变不动）──

  Widget _buildHero(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = cs.brightness == Brightness.dark;
    // 背景图开启时切毛玻璃卡：文字回 onSurface 体系、不画光斑（设计 §四）
    final glass = AppBackground.enabled;

    final Color titleColor = glass ? cs.onSurface : Colors.white;
    final Color subColor = glass
        ? cs.onSurfaceVariant
        : Colors.white.withValues(alpha: .78);
    final Color statSplash = glass
        ? cs.onSurface.withValues(alpha: .08)
        : Colors.white.withValues(alpha: .12);

    final content = Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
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

  // ── 源管理卡（2026-12-06：从菜单组独立出来，放在菜单组上边）────────
  // 只显示，不带按钮/不带数（数在上边统计卡的「源」里有了，重复不放）：
  // 「源管理」标题 +「接口与站点管理」副标题 +「当前接口」+「当前源」两行。
  // 接口是选的配置、源是接口里边的，不能混着写。整卡点进源管理页。
  // 当前接口名与当前源名是 Obx 响应式，切换后自动刷新。
  // 字体：标题 14 加粗 primary（与设置强调行同款）、副标题 12 灰色、两行 13 深色。
  Widget _buildSourceCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color:
          AppBackground.glassSurface(cs.brightness) ?? cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: DsFocusBox(
        onActivate: _openSourceManage,
        child: InkWell(
          onTap: _openSourceManage,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 卡头：图标砖 + 标题/副标题 + 箭头
                Row(
                  children: [
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(9),
                        color: cs.primary.withValues(alpha: .12),
                      ),
                      child: Icon(
                        Icons.manage_search,
                        size: 16,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '源管理',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: cs.primary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '接口与站点管理',
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.outline,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.chevron_right, size: 16, color: cs.outline),
                  ],
                ),
                const SizedBox(height: 12),
                // 当前接口 + 当前源（Obx 同步段快照，见 GetX 纪律）
                Obx(() {
                  final site = SiteController.to;
                  final activeId = site.activeProfileId.value;
                  final folder = site.activeFolder.value;
                  final all = site.profiles.toList();
                  final homeSite = site.homeSite;
                  final interfaceName = folder.isNotEmpty
                      ? SiteController.folderDisplayName(folder)
                      : all.firstWhereOrNull((p) => p.id == activeId)?.name ??
                          '不使用接口';
                  final sourceName = homeSite?.name ?? '未配置源';
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '当前接口：$interfaceName',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '当前源：$sourceName',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: cs.onSurface),
                      ),
                    ],
                  );
                }),
              ],
            ),
          ),
        ),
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
      // 历史只显示当前接口（3.0.8），数字同口径只数当前接口（3.0.9）
      final hisCount = HistoryService.to.currentCount;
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

  // ── 菜单组 ────────────────────────────────────────────────────────

  Widget _buildMenuGroup(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 不钉固定高（曾 351 = 老 5 行预算，「编程调试」行加入后内容 363 差
    // 12px 直接 RenderFlex 溢出——TV 横屏黄黑条实锤 2026-10-08）：外壳是
    // SingleChildScrollView 整页滚动配方，内容超高时整页滚即可露出全部
    // 行。勿再给本卡片钉高。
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
          // 「源管理」行已独立成卡（_buildSourceCard），
          // 不再占菜单组一行。
          _cacheRow(context),
          Container(height: 1, color: cs.outlineVariant),
          _clearAllCacheRow(context),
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

  /// 清理全部缓存（2.2.30）：图片缓存 + 详情磁盘缓存 + 首页磁盘快照 +
  /// EPG 缓存。源、收藏、历史、设置不动。确认 → 清空 → toast。
  Future<void> _clearAllCache() async {
    final ok = await confirmAction(
      context,
      content: '确定清理全部缓存？图片、详情、首页快照、节目单缓存都会清掉，浏览时自动重建。源、收藏、历史、设置不受影响。',
      confirmText: '清理',
    );
    if (!ok) return;
    if (!mounted) return;
    setState(() => _clearingAll = true);
    try {
      final size = await T4ImageCache.totalSize();
      await T4ImageCache.clear();
      await BootGuard.clearTempCaches();
      await EpgService.clearDisk();
      SmartDialog.showToast(size == 0 ? '缓存已清理' : '已清理 ${formatBytes(size)}');
    } finally {
      if (mounted) setState(() => _clearingAll = false);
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

  /// 清理全部缓存（2.2.30）：图片 + 详情 + 首页快照 + EPG。trailing 与
  /// 上面同款显示图片缓存占用（占大头）。
  Widget _clearAllCacheRow(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return _menuRow(
      context,
      icon: Icons.delete_sweep_outlined,
      title: '清理缓存',
      onTap: _clearingAll ? null : _clearAllCache,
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
