import 'package:ds_player/common/density.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/extension/theme_ext.dart';

import 'package:ds_player/utils/storage_pref.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoThemeData;
import 'package:flutter/foundation.dart'
    show PlatformDispatcher, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

abstract final class ThemeUtils {
  static late ThemeData lightTheme;

  static late ThemeData darkTheme;

  /// 全局外观版本号（主题色/模式/背景/动态取色等任何外观令牌变化时
  /// bump）：MyApp.build 用 ValueListenableBuilder 监听它重新生成
  /// ThemeData——**禁用 Get.forceAppUpdate()**（= performReassemble，
  /// hot-reload 级全树无差别重建，debug JIT + 低端盒子直接 ANR 闪退，
  /// 2026-09-27 实锤已入 CLAUDE.md）；Get.appUpdate() 也不可用（只刷
  /// GetBuilder 层，够不到 MyApp.build 的 ThemeData 生成）。
  /// bump 后 MyApp rebuild → 新 ThemeData 经 Inherited 下发 + 全路由
  /// 传染 rebuild，壳内 LazyIndexedStack 短路后台 tab 页控制峰值
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static void bumpRevision() => revision.value++;

  static late ThemeMode themeMode;

  static ThemeData get theme {
    if (themeMode == .dark ||
        (themeMode == .system &&
            PlatformDispatcher.instance.platformBrightness == .dark)) {
      return darkTheme;
    }
    return lightTheme;
  }

  static String themeUrl(bool isDark) =>
      'native.theme=${isDark ? 2 : 1}&night=${isDark ? 1 : 0}';

  /// 按钮触摸兜底：移动端保 padded 命中区（≥40px），桌面鼠标精度高用 shrinkWrap。
  static MaterialTapTargetSize get _buttonTapTarget =>
      switch (defaultTargetPlatform) {
        .android || .iOS => .padded,
        _ => .shrinkWrap,
      };

  /// 焦点即高亮（docs/ui/TV-FOCUS-FIX-DESIGN.md §三.1a，TV 六问题 #2 根修）：
  /// M3 默认 focused overlay 是 onSurface ~10%，TV 观看距离下等于没有。
  /// focused 态给背景级 overlay（主色 26%），非 focused 返回 null 回落组件
  /// 自身样式——常态外观零变化，触摸形态无键盘源永不聚焦（红线 8）。
  /// 26% 是 DBBOX5C 弹窗实测两轮上调：18% 在浅色弹窗上依旧「非常不明显」。
  static WidgetStateProperty<Color?> _focusOverlay(Color color) =>
      WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.focused) ? color.withValues(alpha: 0.26) : null,
      );

  /// focused 态描边（2px 焦点色），同上非 focused 回落默认。
  static WidgetStateProperty<BorderSide?> _focusSide(Color color) =>
      WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.focused)
            ? BorderSide(color: color, width: 2)
            : null,
      );

  static ThemeData getThemeData({
    required ColorScheme colorScheme,
    required bool isDynamic,
    bool isDark = false,
  }) {
    final fontWeight = Pref.appFontWeight;
    const fontFamily = null;

    TextTheme? textTheme;
    if (fontWeight != .normal) {
      final textStyle = TextStyle(fontWeight: fontWeight);
      textTheme = TextTheme(
        displayLarge: textStyle,
        displayMedium: textStyle,
        displaySmall: textStyle,
        headlineLarge: textStyle,
        headlineMedium: textStyle,
        headlineSmall: textStyle,
        titleLarge: textStyle,
        titleMedium: textStyle,
        titleSmall: textStyle,
        bodyLarge: textStyle,
        bodyMedium: textStyle,
        bodySmall: textStyle,
        labelLarge: textStyle,
        labelMedium: textStyle,
        labelSmall: textStyle,
      );
    }

    final theme = ThemeData(
      useMaterial3: true,
      colorScheme: colorScheme,
      fontFamily: fontFamily,
      textTheme: textTheme,
      // 裸 InkWell/ListTile/菜单项 focused 态的默认底衬统一为焦点色
      // （M3 默认 onSurface 12% 灰，TV 观看距离不可辨——2026-09-27 用户
      // 实锤「分类按钮聚焦只有灰底」）。描边级焦点视觉由 DsFocusable/
      // 六类按钮 _focusSide 负责，这里管「没接焦点视觉体系的手写控件」
      // 的底色兜底
      focusColor: AppColors.focusRing.withValues(alpha: 0.25),
      // 全局密度基线（docs/ui/UI-COMPACT-REDESIGN.md）：紧凑档对齐全库控件，
      // 局部覆写原则上删除（负值叠加只会更挤），确有特殊语义的保留并注释。
      visualDensity: VisualDensity.compact,
      // 背景图启用时 scaffold 默认透明：全局背景层（AppBackground.globalWrapper
      // 包 Navigator）透过所有未显式设底色的页面显示（收藏/历史/设置等次级页）
      scaffoldBackgroundColor:
          AppBackground.enabled ? Colors.transparent : null,
      appBarTheme: AppBarTheme(
        elevation: 0,
        // 0 = 标题紧跟 leading（路由页带返回箭头时的既定视觉）。
        // ⚠️ 无 leading 的页面（壳内常驻 tab 页，canPop=false）必须显式
        // 覆盖 titleSpacing: 16，否则标题直接贴屏幕左缘被裁切
        //（实验室页 2026-10-20 实锤；书架/搜索等 tab 页均已覆盖）
        titleSpacing: 0,
        centerTitle: false,
        toolbarHeight: Ds.appBarHeight,
        scrolledUnderElevation: 0,
        // 背景启用时 AppBar 半透明玻璃底（毛玻璃 blur 仍是各 tab 页
        // flexibleSpace 单独加；这里保证次级页 AppBar 也透出背景）
        backgroundColor:
            AppBackground.barColor(isDark ? Brightness.dark : Brightness.light) ??
                colorScheme.surface,
        titleTextStyle: TextStyle(
          fontSize: Ds.fsHead,
          fontWeight: fontWeight,
          fontFamily: fontFamily,
          color: colorScheme.onSurface,
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        height: Ds.navBarHeight,
        surfaceTintColor: isDark ? colorScheme.surfaceContainerHighest : null,
        // 选中胶囊改为自绘（shell_page._selectedPill）：M3 内置 indicator
        // 尺寸固定 64×32 且受 icon 槽约束压成短粗椭圆（9 项底栏实测
        // 40×28、宽高比 1.43、直边段≈0——"不够胶囊"，2026-10-16 用户
        // 实锤要求微调）。内置置透明后由自绘 pill 控制宽高比与圆角
        indicatorColor: Colors.transparent,
        // 底栏选中变色（xu 2026-12-14）：选中图标+文字变主题色、
        // 未选灰色，三区（影视/音乐/书籍）底栏统一；音乐/书籍另在
        // 页面层给分区色 indicator 胶囊，影视用自绘 _NavPill
        iconTheme: WidgetStateProperty.resolveWith(
          (s) => IconThemeData(
            color: s.contains(WidgetState.selected)
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant,
          ),
        ),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (s) => TextStyle(
            fontSize: 12,
            fontWeight: s.contains(WidgetState.selected)
                ? FontWeight.w600
                : FontWeight.w400,
            color: s.contains(WidgetState.selected)
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        elevation: 20,
        actionTextColor: colorScheme.primary,
        closeIconColor: colorScheme.secondary,
        backgroundColor: colorScheme.secondaryContainer,
        contentTextStyle: TextStyle(
          fontFamily: fontFamily,
          fontWeight: fontWeight,
          color: colorScheme.onSecondaryContainer,
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        surfaceTintColor: isDark ? colorScheme.surfaceContainerHighest : null,
      ),
      cardTheme: CardThemeData(
        elevation: 1,
        margin: EdgeInsets.zero,
        shadowColor: Colors.transparent,
        surfaceTintColor: isDark ? colorScheme.onSurfaceVariant : null,
      ),
      progressIndicatorTheme: isDark
          ? ProgressIndicatorThemeData(
              // ignore: deprecated_member_use
              year2023: false,
              refreshBackgroundColor: colorScheme.onInverseSurface,
            )
          // ignore: deprecated_member_use
          : const ProgressIndicatorThemeData(year2023: false),
      dialogTheme: DialogThemeData(
        titleTextStyle: TextStyle(
          fontSize: Ds.fsDialog,
          fontWeight: fontWeight,
          fontFamily: fontFamily,
          color: colorScheme.onSurface,
        ),
        backgroundColor: colorScheme.surface,
        // 弹窗统一宽度（2026-10-19 用户实锤「手动源弹窗偏窄，端口清理那个
        // 宽度才舒服」）：`AlertDialog` 内部是 `IntrinsicWidth`，宽度取
        // **内容固有宽**再夹到 [minWidth, maxWidth]——长文案会把宽度撑满，
        // 而纯表单（TextField 固有宽极小）会缩成一窄条，同尺寸屏幕下两种
        // 弹窗宽度不一。改成**定宽**（min=max=420）后所有弹窗恒取
        // min(屏幕可用宽, 420)：手机上是满宽（对齐端口清理那个观感），
        // 桌面/TV 封顶 420 不散架。仍受屏幕可用宽度约束（ConstrainedBox
        // 会 enforce 父约束），360dp 屏上自动变 312，不会溢出。
        // 需要自定义宽度的弹窗仍可用 `AlertDialog(constraints: ...)` 覆盖
        constraints: const BoxConstraints.tightFor(width: 420),
        // 小屏适配（2026-10-19 用户实锤）：M3 默认横向各 40dp inset +
        // 动作区各 24dp padding，360dp 设备上动作行只剩 232dp——3 个以上
        // 按钮被 OverflowBar 逼成「一行一个」。收紧到 24/16 多出 48dp，
        // 让常见 3~4 按钮弹窗在窄屏也能一行或两行折行放下
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(Ds.r4)),
        ),
      ),
      listTileTheme: const ListTileThemeData(
        controlAffinity: .leading,
        dense: true,
        contentPadding: EdgeInsets.symmetric(horizontal: Ds.sp5),
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: Ds.sp5,
          vertical: Ds.sp4,
        ),
        hintStyle: TextStyle(
          fontSize: Ds.fsTitle,
          fontWeight: fontWeight,
          fontFamily: fontFamily,
        ),
      ),
      chipTheme: ChipThemeData(
        labelPadding: const EdgeInsets.symmetric(horizontal: Ds.sp4),
        padding: const EdgeInsets.symmetric(horizontal: Ds.sp2),
        labelStyle: TextStyle(
          fontSize: Ds.fsBody,
          fontFamily: fontFamily,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      // 六类按钮主题统一注入 focused 态 overlay + 描边（TV 焦点即高亮）。
      // 焦点视觉色统一走 AppColors.focusRing（默认跟随主题色，外观页
      // 「遥控焦点色」可覆盖）——不再按按钮底色区分 onPrimary/primary，
      // 全形态一致的焦点边框是用户拍板诉求
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          iconSize: const WidgetStatePropertyAll(Ds.ic3),
          overlayColor: _focusOverlay(AppColors.focusRing),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: Ds.compactButton().copyWith(
          shadowColor: const WidgetStatePropertyAll(Colors.transparent),
          tapTargetSize: _buttonTapTarget,
          textStyle: WidgetStatePropertyAll(
            TextStyle(fontSize: Ds.fsTitle, fontWeight: fontWeight),
          ),
          overlayColor: _focusOverlay(AppColors.focusRing),
          side: _focusSide(AppColors.focusRing),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: Ds.compactButton().copyWith(
          tapTargetSize: _buttonTapTarget,
          textStyle: WidgetStatePropertyAll(
            TextStyle(fontSize: Ds.fsTitle, fontWeight: fontWeight),
          ),
          overlayColor: _focusOverlay(AppColors.focusRing),
          side: _focusSide(AppColors.focusRing),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: Ds.compactButton().copyWith(
          tapTargetSize: _buttonTapTarget,
          textStyle: WidgetStatePropertyAll(
            TextStyle(fontSize: Ds.fsTitle, fontWeight: fontWeight),
          ),
          overlayColor: _focusOverlay(AppColors.focusRing),
          side: _focusSide(AppColors.focusRing),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ButtonStyle(
          overlayColor: _focusOverlay(AppColors.focusRing),
          side: _focusSide(AppColors.focusRing),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          overlayColor: _focusOverlay(AppColors.focusRing),
          side: _focusSide(AppColors.focusRing),
        ),
      ),
      // ignore: deprecated_member_use
      sliderTheme: const SliderThemeData(year2023: false),
      tooltipTheme: TooltipThemeData(
        textStyle: TextStyle(
          fontSize: 12,
          color: Colors.white,
          fontFamily: fontFamily,
          fontWeight: fontWeight,
        ),
        decoration: const BoxDecoration(
          color: Color(0xE6616161), // Colors.grey[700]!.withValues(alpha: 0.9)
          borderRadius: BorderRadius.all(Radius.circular(4)),
        ),
      ),
      cupertinoOverrideTheme: CupertinoThemeData(
        selectionHandleColor: colorScheme.primary,
      ),
      switchTheme: const SwitchThemeData(
        padding: .zero,
        materialTapTargetSize: .shrinkWrap,
        thumbIcon: WidgetStateProperty<Icon?>.fromMap(
          <WidgetStatesConstraint, Icon?>{
            WidgetState.selected: Icon(Icons.done),
            WidgetState.any: null,
          },
        ),
      ),
      expansionTileTheme: const ExpansionTileThemeData(
        shape: Border(),
        collapsedShape: Border(),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: ZoomPageTransitionsBuilder(),
        },
      ),
    );
    if (isDark && Pref.isPureBlackTheme) {
      return darkenTheme(theme);
    }
    return theme;
  }

  static ThemeData darkenTheme(ThemeData theme) {
    final colorScheme = theme.colorScheme;
    final color = colorScheme.surfaceContainerHighest.darken(0.7);
    return theme.copyWith(
      canvasColor: Colors.black,
      scaffoldBackgroundColor: Colors.black,
      appBarTheme: theme.appBarTheme.copyWith(
        backgroundColor: Colors.black,
      ),
      cardTheme: theme.cardTheme.copyWith(
        color: colorScheme.surfaceContainer.darken(0.75),
      ),
      dialogTheme: theme.dialogTheme.copyWith(backgroundColor: color),
      bottomSheetTheme: theme.bottomSheetTheme.copyWith(
        backgroundColor: color,
      ),
      bottomNavigationBarTheme: theme.bottomNavigationBarTheme.copyWith(
        backgroundColor: color,
      ),
      navigationBarTheme: theme.navigationBarTheme.copyWith(
        backgroundColor: color,
      ),
      navigationRailTheme: theme.navigationRailTheme.copyWith(
        backgroundColor: Colors.black,
      ),
      popupMenuTheme: theme.popupMenuTheme.copyWith(color: color),
      colorScheme: colorScheme.copyWith(
        primary: colorScheme.primary.darken(0.1),
        onPrimary: colorScheme.onPrimary.darken(0.1),
        primaryContainer: colorScheme.primaryContainer.darken(0.1),
        onPrimaryContainer: colorScheme.onPrimaryContainer.darken(0.1),
        inversePrimary: colorScheme.inversePrimary.darken(0.1),
        secondary: colorScheme.secondary.darken(0.05),
        onSecondary: colorScheme.onSecondary.darken(0.05),
        secondaryContainer: colorScheme.secondaryContainer.darken(0.05),
        onSecondaryContainer: colorScheme.onSecondaryContainer.darken(0.05),
        error: colorScheme.error.darken(0.05),
        surface: Colors.black,
        onSurface: colorScheme.onSurface.darken(0.15),
        surfaceTint: colorScheme.surfaceTint.darken(),
        inverseSurface: colorScheme.inverseSurface.darken(),
        onInverseSurface: colorScheme.onInverseSurface.darken(),
        surfaceContainer: colorScheme.surfaceContainer.darken(),
        surfaceContainerHigh: colorScheme.surfaceContainerHigh.darken(),
        surfaceContainerHighest: colorScheme.surfaceContainerHighest.darken(
          0.4,
        ),
      ),
    );
  }
}
