import 'dart:io' show File;
import 'dart:ui' show ImageFilter;

import 'package:ds_player/common/density.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:material_ui/material_ui.dart';

/// 内置背景：1080×1920 级竖屏纯色/渐变背景的程序化定义
/// （渲染用 LinearGradient，任意分辨率无损、零 APK 资产体积）
class BuiltinBackground {
  final String name;
  final List<Color> colors;
  final Alignment begin;
  final Alignment end;

  /// 深色系背景（夜场模式选亮色背景时设置页角标提示「自动垫暗」）
  final bool isDark;
  const BuiltinBackground(
    this.name,
    this.colors, {
    this.begin = Alignment.topCenter,
    this.end = Alignment.bottomCenter,
    this.isDark = false,
  });
}

/// 内置图片背景（21 张竖屏壁纸，源自 hiker/img/yuedu，assets/bg/）。
/// 已统一转 WebP 压缩（照片类 720×1562 q72，插画类 1080 级 q78），总体 1.35MB
final kBuiltinImageBackgrounds = List<String>.generate(
  21,
  (i) => 'assets/bg/${(i + 1).toString().padLeft(2, '0')}.webp',
);

/// 内置背景图列表（纯色 2 + 渐变 4，色系与「放映手册」主题兼容）
const kBuiltinBackgrounds = <BuiltinBackground>[
  BuiltinBackground('晨雾纸白', [Color(0xFFF7F3EC), Color(0xFFE7DFD0)]),
  BuiltinBackground('暗夜蓝黑', [Color(0xFF232B3A), Color(0xFF0D1119)], isDark: true),
  BuiltinBackground('暮色暖橙', [Color(0xFFFFE9D6), Color(0xFFFFA98A)]),
  BuiltinBackground('海雾青蓝', [Color(0xFFE3F2F9), Color(0xFF89B9D8)]),
  BuiltinBackground('紫霞', [Color(0xFFEDE4FA), Color(0xFF9C84E6)]),
  BuiltinBackground('森野晨绿', [Color(0xFFE6F3E6), Color(0xFF8CC998)]),
];

/// 应用背景图（设置-外观）：壳子铺背景层，tab 页 Scaffold/AppBar 透明化。
/// 设置变更走 ThemeUtils.bumpRevision()（与主题色同一机制，页面状态保留）。
abstract final class AppBackground {
  /// 是否启用背景（none 时不铺层、页面不透明化）
  static bool get enabled => Pref.bgType != 'none';

  static bool get isCustom => Pref.bgType == 'custom';

  static bool get isImage => Pref.bgType == 'image';

  /// 玻璃质感开关（设置-外观；关 = 只透出背景，顶栏/导航/卡片不透明）
  static bool get glass => Pref.bgGlass;

  /// 玻璃浓度基准（设置-外观滑条 0.30–0.85，默认 0.60）：
  /// 夜场乘 0.92 深一档（docs/ui/UI-REDESIGN-PHASE3.md §5.1）
  static double _glassBase(Brightness b) =>
      Pref.bgGlassOpacity * (b == Brightness.dark ? 0.92 : 1.0);

  /// tab 页 Scaffold 背景色：启用时透明（次级路由保持纸白不受影响）
  static Color? get scaffoldColor => enabled ? Colors.transparent : null;

  /// 玻璃条（AppBar/导航栏）底色：半透明 surface，配合 glassBar 的
  /// BackdropFilter 构成毛玻璃；未启用返回 null 走主题默认
  static Color? barColor(Brightness brightness) {
    if (!enabled || !glass) return null;
    final a = _glassBase(brightness);
    return brightness == Brightness.dark
        ? const Color(0xFF1A1A20).withValues(alpha: a)
        : Colors.white.withValues(alpha: a);
  }

  /// 卡片玻璃填充：半透明 surface（背景层已自带模糊，卡片用「填充+描边」
  /// 表达磨砂即可，滚动列表零 BackdropFilter 开销）；未启用返回 null
  static Color? glassSurface(Brightness brightness) {
    if (!enabled || !glass) return null;
    final a = _glassBase(brightness);
    return brightness == Brightness.dark
        ? const Color(0xFF1C1C22).withValues(alpha: a)
        : Colors.white.withValues(alpha: a + 0.02);
  }

  /// 玻璃高光描边：细白边模拟玻璃切面反光
  static Border? glassBorder(Brightness brightness) {
    if (!enabled || !glass) return null;
    return Border.all(
      color: brightness == Brightness.dark
          ? Colors.white.withValues(alpha: 0.10)
          : Colors.white.withValues(alpha: 0.55),
      width: 0.8,
    );
  }

  /// 玻璃面对角渐变（左上高光 → 右下沉）：比平铺填充更像玻璃反光；
  /// 与 glassSurface 二选一使用（gradient 存在时 Container 忽略 color）
  static Gradient? glassGradient(Brightness brightness) {
    if (!enabled || !glass) return null;
    final a = _glassBase(brightness);
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: brightness == Brightness.dark
          ? [
              const Color(0xFF2E2E38).withValues(alpha: a * 1.27),
              const Color(0xFF141419).withValues(alpha: a * 0.83),
            ]
          : [
              Colors.white.withValues(alpha: (a + 0.22).clamp(0.0, 1.0)),
              Colors.white.withValues(alpha: a * 0.77),
            ],
    );
  }

  /// 大面积毛玻璃条（真 BackdropFilter，只用于 AppBar/底部导航/弹层
  /// 这类低频大面积区域；列表卡片禁用——每卡一个滤镜层是滑动卡顿根源）
  static Widget glassBar(Brightness brightness, Widget child) {
    if (!enabled || !glass) return child;
    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
        child: child,
      ),
    );
  }

  /// 页面内容四周留白：背景启用时给内容与屏幕边缘之间留出空隙，
  /// 让背景图作为「画框」透出来，内容不再贴边（电视/搜索等满幅页用）
  static EdgeInsets pageInset(BuildContext context) {
    if (!enabled) return EdgeInsets.zero;
    return const EdgeInsets.fromLTRB(10, 8, 10, 0);
  }

  /// 底部弹层玻璃化：启用时圆角裁切 + 毛玻璃（底色由 sheetColor 提供）。
  /// 圆角与 showAppSheetBox 的 shape 同源 Ds.r4（2026-10-02 R2 统一：
  /// 原字面量 20 与外层 shape 12 不齐，背景启用时裁切角错位）
  static Widget glassSheet(BuildContext context, Widget child) {
    if (!enabled) return child;
    return ClipRRect(
      borderRadius:
          const BorderRadius.vertical(top: Radius.circular(Ds.r4)),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
        child: child,
      ),
    );
  }

  /// 全局背景包裹（GetMaterialApp._builder 调用，包住 Navigator）：
  /// 所有路由页共享同一背景层；主题层同步把 scaffoldBackgroundColor
  /// 透明化（theme_utils），未显式设底色的页面即透出背景。
  /// 背景从系统状态栏下沿开始，状态栏区域垫主题纸面色不侵入系统区。
  static Widget globalWrapper(BuildContext context, Widget child) {
    final brightness = Theme.of(context).colorScheme.brightness;
    final layer = layerOf(brightness);
    // 结构恒定：背景层恒占 0 号位、Navigator 恒占 1 号位。enabled 翻转只换
    // 0 号位的内容（背景层 ↔ 空盒），Navigator 的挂载位置永不变——否则
    // Stack↔child 的结构翻转会把 Navigator 子树卸载重挂，TabBarView 的
    // 页位置丢掉、设置页从「外观」滑回「播放器」（2.1.28 根修）。
    // 沉浸式状态栏：背景层铺满全屏（含状态栏区域），状态栏透明浮于其上——
    // 旧方案在状态栏区垫 surface 会造成背景图与状态栏「颜色脱节」，
    // 丧失沉浸感（详情页对照实锤）。
    // 背景层本身是半透明组合（背景图×bgOpacity + 渐变蒙层），必须在下垫
    // 不透明 surface 同源底色：转场垫层（route_backdrop）用同一组合保持
    // 首尾像素一致；底色缺失时垫层会在转场期直接透出下层路由（2026-10-08
    // 详情页返回「半透明透视」帧证）
    return Stack(
      children: [
        Positioned.fill(
          child: layer == null
              ? const SizedBox.shrink()
              : ColoredBox(
                  color: Theme.of(context).colorScheme.surface,
                  child: layer,
                ),
        ),
        child,
      ],
    );
  }

  /// 弹层底色（配合 glassSheet；未启用返回 null 走主题默认）
  static Color? sheetColor(Brightness brightness) => barColor(brightness);

  /// 蒙层基色：亮色白幕/暗色黑幕（浓度 = bgDim 基础 + 保底）
  static Color _scrim(Brightness brightness, double alpha) =>
      brightness == Brightness.dark
          ? Colors.black.withValues(alpha: alpha)
          : Colors.white.withValues(alpha: alpha);

  /// 壳子背景层（铺满，放 ShellPage Stack 最底）。
  /// 内置 = 渐变；自定义 = 本地图片（可选高斯模糊）。
  /// 蒙层用上下渐变（顶部浅底部深）：留白区透出背景主体，导航区更沉稳有纵深。
  static Widget? layerOf(Brightness brightness) {
    if (!enabled) return null;
    final Widget bg;
    if (isImage || isCustom) {
      final Widget image;
      if (isImage) {
        final idx = Pref.bgImageIndex
            .clamp(0, kBuiltinImageBackgrounds.length - 1)
            .toInt();
        image = Image.asset(
          kBuiltinImageBackgrounds[idx],
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          gaplessPlayback: true,
        );
      } else {
        final path = Pref.bgCustomPath;
        if (path.isEmpty || !File(path).existsSync()) {
          return null; // 图片被清理：静默退回无背景
        }
        image = Image.file(
          File(path),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          gaplessPlayback: true,
        );
      }
      // 高斯模糊对位图（内置图/自定义图）均有效；RepaintBoundary 把整层
      // 隔离成独立图层，模糊只算一次，列表滚动不会反复重滤镜。
      // σ 由设置滑条（0–30，0=关）：保留原图轮廓可辨识（过深糊成一团色块）
      final sigma = Pref.bgBlurSigma;
      bg = RepaintBoundary(
        child: sigma > 0
            ? ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
                child: image,
              )
            : image,
      );
    } else {
      final b = kBuiltinBackgrounds[Pref.bgBuiltinIndex
          .clamp(0, kBuiltinBackgrounds.length - 1)
          .toInt()];
      bg = DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: b.colors,
            begin: b.begin,
            end: b.end,
          ),
        ),
        child: const SizedBox.expand(),
      );
    }
    final base = 0.14 + Pref.bgDim.clamp(0.0, 0.7).toDouble() * 0.62;
    // 夜场蒙层自动垫暗：亮色渐变图在暗底自动沉底，零设置成本（docs §5.2）
    final dim = brightness == Brightness.dark ? base * 1.25 : base;
    return Stack(
      fit: StackFit.expand,
      children: [
        // 背景图层透明度（0–1）：调「背景多显眼」，与蒙层的「前景多易读」分离
        Opacity(opacity: Pref.bgOpacity.clamp(0.0, 1.0), child: bg),
        // 渐变蒙层：顶 0.5× / 中 1× / 底 1.35×（状态栏区透、导航区沉）
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0.0, 0.45, 1.0],
              colors: [
                _scrim(brightness, dim * 0.5),
                _scrim(brightness, dim),
                _scrim(brightness, dim * 1.35),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 从相册选择自定义背景图并复制到应用私有目录（file_picker）。
  /// 成功返回 true（已写 Pref），失败弹 toast。
  static Future<bool> pickCustomImage() async {
    try {
      final res = await FilePicker.pickFiles(type: FileType.image);
      final src = res.singleOrNull?.path;
      if (src == null || src.isEmpty) return false;
      final dir = await getApplicationSupportDirectory();
      // 文件名带时间戳：固定路径换图会命中 Flutter 图片缓存（按路径键控）
      // 导致「换了图不生效」——路径必须每次不同
      final name =
          'custom_bg_${DateTime.now().millisecondsSinceEpoch}'
          '${p.extension(src).toLowerCase()}';
      final target = File(p.join(dir.path, 'backgrounds', name));
      await target.parent.create(recursive: true);
      final old = Pref.bgCustomPath;
      await File(src).copy(target.path);
      Pref.setBgType('custom');
      Pref.setBgCustomPath(target.path);
      if (old.isNotEmpty && old != target.path) {
        final oldFile = File(old);
        if (oldFile.existsSync()) oldFile.deleteSync();
      }
      return true;
    } catch (e) {
      SmartDialog.showToast('选择图片失败：$e');
      return false;
    }
  }
}
