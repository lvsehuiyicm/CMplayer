import 'package:ds_player/utils/theme_utils.dart';
import 'package:ds_player/pages/common/focus/tv_slider.dart';

import 'dart:io' show File;
import 'dart:ui' as ui show instantiateImageCodec;

import 'package:ds_player/main.dart' show MyApp;
import 'package:ds_player/models/common/filter_display.dart';
import 'package:ds_player/models/common/theme/theme_color_type.dart';
import 'package:ds_player/models/common/ui_form.dart';
import 'package:ds_player/common/widgets/confirm.dart' show confirmAction;
import 'package:ds_player/common/widgets/states.dart' show LoadingAnim;
import 'package:ds_player/common/widgets/vod_grid.dart' show VodSkeletonGrid;
import 'package:ds_player/pages/shell/shell_page.dart';
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/plugin/player_kernel/utils/fullscreen.dart'
    show applyUiFormOrientation;
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/wide_layout.dart' show isLandscapeUiForm;
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';

/// 外观设置：主题（模式/纯黑/主题色/动态取色）+ 背景图（来源/透明度/模糊/
/// 蒙层）+ 质感（玻璃/浓度）+ 底部导航常驻开关——四分组信息架构
/// （docs/ui/UI-REDESIGN-PHASE3.md §七）
class AppearanceTab extends StatefulWidget {
  const AppearanceTab({super.key});

  @override
  State<AppearanceTab> createState() => _AppearanceTabState();
}

class _AppearanceTabState extends State<AppearanceTab> {
  /// 主题配色 tab：false=主题色（默认，大部分用户只需要它），true=遥控
  /// 焦点色（2026-09-27 用户拍板收纳进 tab，不再平铺两片网格）
  bool _showFocusColorTab = false;

  /// 影视类功能是否可用（授权门，2026-10-20）：未授权时底栏里的点播/电视/
  /// 搜索/书架开关与「自定义标签页」入口**整个不渲染**——没授权就等于
  /// 没有这些功能。授权变更（激活/退授权）走 revision 监听即时重建。
  bool get mediaVisible => ProCatalog.mediaVisible;

  @override
  void initState() {
    super.initState();
    // 打开本页时清理失效路径（文件被外部删除，设计稿 §七）
    final paths = Pref.loadingAnimPaths;
    final valid = paths.where((f) => File(f).existsSync()).toList();
    if (valid.length != paths.length) {
      Pref.setLoadingAnimPaths(valid);
      final sel = Pref.loadingAnimPath;
      if (sel.isNotEmpty && !valid.contains(sel)) {
        Pref.setLoadingAnimPath(valid.isEmpty ? '' : valid.first);
      }
    }
    _bindActions();
  }

  @override
  void dispose() {
    UiActions.unbindOwner('appearance');
    super.dispose();
  }

  /// 真机自动化 id 注册（bindScope 覆盖式，`appearance.loadanim.item/del`
  /// 随素材列表动态生成——导入/删除后经 [_refreshAnim] 重绑覆盖）
  void _bindActions() {
    UiActions.bindScope('appearance', {
      'bg.none': () => _applyBg(() => Pref.setBgType('none')),
      for (var i = 0; i < kBuiltinBackgrounds.length; i++)
        'bg.builtin.$i': () => _applyBg(() {
          Pref.setBgBuiltinIndex(i);
          Pref.setBgType('builtin');
        }),
      for (var i = 0; i < kBuiltinImageBackgrounds.length; i++)
        'bg.image.$i': () => _applyBg(() {
          Pref.setBgImageIndex(i);
          Pref.setBgType('image');
        }),
      'bg.blur': () => _applyBg(() => Pref.setBgBlurSigma(0)),
      'bg.glass': () => _applyBg(() => Pref.setBgGlass(!Pref.bgGlass)),
      'theme.pure_black': () {
        GStorage.setting.put('isPureBlackTheme', !Pref.isPureBlackTheme);
        ThemeUtils.bumpRevision();
        setState(() {});
      },
      'theme.preset_daozhang': _showPresetPicker,
      'nav.home_tab': () => _setHomeTab(!Pref.showHomeTab),
      'nav.search_tab': () => _setSearchTab(!Pref.showSearchTab),
      'nav.agent_tab': () => _setAgentTab(!Pref.showAgentTab),
      'nav.lab_tab': () => _setLabTab(!Pref.showLabTab),
      'nav.vod_tab': () => _setVodTab(!Pref.showVodTab),
      'nav.live_tab': () => _setLiveTab(!Pref.showLiveTab),
      // 自定义标签页管理页入口（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §六）
      'nav.custom_tabs': () => Get.toNamed(Routes.customTabs),
      // 加载动画（docs/ui/LOADING-ANIM-CUSTOM-DESIGN.md §6.2）
      'appearance.loadanim.off': () => _setAnimMode('off'),
      'appearance.loadanim.dance': () => _setAnimMode('builtin', 'dance'),
      'appearance.loadanim.hudie': () => _setAnimMode('builtin', 'hudie'),
      'appearance.loadanim.dance4': () => _setAnimMode('builtin', 'dance4'),
      'appearance.loadanim.custom': () => _setAnimMode('custom'),
      'appearance.loadanim.add': _importCustomAnim,
      for (var i = 0; i < Pref.loadingAnimPaths.length; i++) ...{
        'appearance.loadanim.item.$i': () => _selectCustomAnim(i),
        // 直驱免确认（自动化通道）；UI 手势走角标/onMenu 的确认弹窗
        'appearance.loadanim.del.$i': () => _deleteAnimAt(i),
      },
      // 主题配色 tab 切换（focuscolor.* 仅焦点色 tab 显示时注册有效）
      'colortab.theme': () => setState(() => _showFocusColorTab = false),
      'colortab.focus': () => setState(() => _showFocusColorTab = true),
      // 遥控焦点色（0=跟随主题，1..N=调色板）：与 _focusSwatch onTap 同逻辑
      'focuscolor.0': () {
        Pref.tvFocusColor = -1;
        ThemeUtils.bumpRevision();
        setState(() {});
      },
      for (var i = 0; i < colorThemeTypes.length; i++)
        'focuscolor.${i + 1}': () {
          Pref.tvFocusColor = i;
          ThemeUtils.bumpRevision();
          setState(() {});
        },
      // 界面模式三选（TV/桌面隐藏该节，id 保留便于自动化一致驱动）
      'form.auto': () => _setUiForm(UiForm.auto),
      'form.portrait': () => _setUiForm(UiForm.portrait),
      'form.landscape': () => _setUiForm(UiForm.landscape),
      // 筛选显示方式（docs/ui/VOD-FILTER-MODE2-DESIGN.md §七）
      'appearance.filter.sheet': () => _setFilterDisplay(FilterDisplay.sheet),
      'appearance.filter.inline': () =>
          _setFilterDisplay(FilterDisplay.inline),
    });
  }

  /// 筛选显示方式切换（设置行 seg 与自动化 id 共用）：Pref setter 已
  /// 双写响应式镜像（filterDisplayNotifier）——常驻 tab 页订阅它即时换形态
  void _setFilterDisplay(FilterDisplay v) {
    Pref.filterDisplay = v;
    if (mounted) setState(() {});
  }

  /// 当前密度档（0 标准 / 1 紧凑 / 2 特紧凑）：按 (uiScale, textScale)
  /// 组合近似匹配，非档位值（用户手动改过 box）回落标准
  int get _densityIndex {
    if ((Pref.uiScale - 1.06).abs() < 0.001) return 1;
    if ((Pref.uiScale - 1.12).abs() < 0.001) return 2;
    return 0;
  }

  /// 推荐配置三套：除背景图与主题色外其余项全部一致——玻璃质感 60%、
  /// 动态取色/蒙层/模糊关、背景透明度 100%。bgIndex = 内置图片（0 起，
  /// UI 编号 +1）；colorIndex = colorThemeTypes 下标
  static const _presets =
      <({String name, String colorLabel, int colorIndex, int bgIndex})>[
        (name: '道长主题', colorLabel: '森野晨绿', colorIndex: 19, bgIndex: 12),
        (name: '琥珀黄昏', colorLabel: '琥珀黄昏', colorIndex: 21, bgIndex: 0),
        (name: '蜜桃仙境', colorLabel: '蜜桃仙境', colorIndex: 22, bgIndex: 4),
      ];

  /// 点击「推荐配置」弹选择小盒：三套预设各带背景图缩略与主题色圆点，
  /// 点选即应用并关闭。
  /// 应用必须等弹层退场动画**完全结束**（await showDialog 的 future 在
  /// 动画后才 resolve）再走——pop 动画帧内叠加 forceAppUpdate 全树重建
  /// + 背景大图首解码 + 毛玻璃重采样，RK3566 debug 包上光栅/JIT 线程
  /// 满载数秒，按键排队超时直接 ANR 闪退（2026-09-27 真机实锤）
  Future<void> _showPresetPicker() async {
    final selected =
        await showDialog<
          ({String name, String colorLabel, int colorIndex, int bgIndex})
        >(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text(
              '推荐配置',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            contentPadding: const EdgeInsets.symmetric(vertical: 8),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (i, p) in _presets.indexed)
                  ListTile(
                    dense: true,
                    autofocus: i == 0,
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      // cacheWidth 降采样：40×56 缩略不解码 1080p 全尺寸大图
                      //（三张全尺寸位图 ≈24MB 主 isolate 拷贝，低端盒子卡顿源）
                      child: Image.asset(
                        kBuiltinImageBackgrounds[p.bgIndex],
                        width: 40,
                        height: 56,
                        fit: BoxFit.cover,
                        cacheWidth: 120,
                      ),
                    ),
                    title: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 12,
                          height: 12,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: LinearGradient(
                              colors: [
                                colorThemeTypes[p.colorIndex].color,
                                colorThemeTypes[p.colorIndex].gradient?.last ??
                                    colorThemeTypes[p.colorIndex].color,
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          p.name,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    subtitle: Text(
                      '主题色 ${p.colorLabel} · 背景图 ${p.bgIndex + 1} · 玻璃质感 60%',
                      style: const TextStyle(fontSize: 11),
                    ),
                    onTap: () => Navigator.pop(context, p),
                  ),
              ],
            ),
          ),
        );
    if (selected == null || !mounted) return;
    await _applyPreset(selected);
  }

  /// 界面模式切换（外观 tab「界面模式」）：落盘 + 立即生效（方向锁 +
  /// 全树重建）。方向已是目标方向时 MediaQuery 不变，forceAppUpdate 仍
  /// 会强制重建（Rail/底栏分叉读 Pref 非响应式，靠它刷新）
  void _setUiForm(UiForm form) {
    Pref.uiForm = form;
    applyUiFormOrientation();
    ThemeUtils.bumpRevision();
    setState(() {});
    // 切形态后焦点可能散落旧语义节点（横屏 Rail 方向键失效实锤）：
    // 下一帧走壳子常驻 id 把焦点拉回 Rail 首项
    WidgetsBinding.instance.addPostFrameCallback((_) {
      UiActions.invoke('ui.railFocus');
    });
  }

  /// 全量落盘一套推荐配置（其余项各套一致，见 [_presets] 注释）。
  /// 刷新只走 forceAppUpdate 一次（setState 双刷是 ANR 减负项：
  /// 弹层退场已错峰，重建也只此一次）
  Future<void> _applyPreset(
    ({String name, String colorLabel, int colorIndex, int bgIndex}) p,
  ) async {
    GStorage.setting.put('customColor', p.colorIndex);
    AppColors.applyThemeColor(p.colorIndex);
    GStorage.setting.put('dynamicColor', false);
    Pref.setBgType('image');
    Pref.setBgImageIndex(p.bgIndex);
    Pref.setBgOpacity(1.0);
    Pref.setBgBlurSigma(0);
    Pref.setBgDim(0);
    Pref.setBgGlass(true);
    Pref.setBgGlassOpacity(0.60);
    ThemeUtils.bumpRevision();
    SmartDialog.showToast('已应用「${p.name}」');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        _groupHeader(context, '主题'),
        ListTile(
          dense: true,
          title: const Text('主题模式', style: TextStyle(fontSize: 13)),
          trailing: SegmentedButton<ThemeMode>(
            showSelectedIcon: false,
            style: const ButtonStyle(),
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
        // 纯黑主题（OLED）：仅暗色语境下有意义
        if (Pref.themeMode != ThemeMode.light)
          SwitchListTile(
            dense: true,
            title: const Text('纯黑主题（OLED）', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '暗色底压至纯黑，省电且更沉浸',
              style: TextStyle(fontSize: 11),
            ),
            value: Pref.isPureBlackTheme,
            onChanged: (v) {
              GStorage.setting.put('isPureBlackTheme', v);
              ThemeUtils.bumpRevision();
              setState(() {});
            },
          ),
        // 界面模式（docs/ui/TV-FOCUS-NAV-DESIGN.md §3.3）：竖/横双形态。
        // 横屏模式 = 锁横屏 + 宽屏 Rail 布局（TV 同构），手机切横屏即可
        // 预览调试；TV（auto 恒横屏）与桌面（resolveUiForm 短路恒横屏
        // TV 式，2026-10-08 形态统一）均隐藏本设置项
        if (!PlatformUtils.isDesktop && !PlatformUtils.isTv)
          ListTile(
            dense: true,
            title: const Text('界面模式', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '横屏模式即 TV 同构布局（左侧栏），用于大屏预览与调试',
              style: TextStyle(fontSize: 11),
            ),
            trailing: SegmentedButton<UiForm>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: UiForm.auto, label: Text('跟随设备')),
                ButtonSegment(value: UiForm.portrait, label: Text('竖屏')),
                ButtonSegment(value: UiForm.landscape, label: Text('横屏')),
              ],
              selected: {Pref.uiForm},
              onSelectionChanged: (modes) => _setUiForm(modes.first),
            ),
          ),
        // 主题配色 tab 行（2026-09-27 用户拍板：与「主题模式」行同构——
        // 左 label 右短两段开关，不再占满整行；焦点色是低频设置收进 tab）
        ListTile(
          dense: true,
          title: Text(
            '主题配色',
            style: TextStyle(fontSize: 13, color: cs.onSurface),
          ),
          trailing: SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('主题色')),
              ButtonSegment(value: true, label: Text('遥控焦点色')),
            ],
            selected: {_showFocusColorTab},
            showSelectedIcon: false,
            onSelectionChanged: (s) =>
                setState(() => _showFocusColorTab = s.first),
          ),
        ),
        const SizedBox(height: 10),
        if (!_showFocusColorTab)
          // 主题色单选（纯色 + 渐变系列）；动态取色生效时被系统色接管，
          // 网格禁用置灰（IgnorePointer+Opacity 不改变布局，开关不跳动）
          IgnorePointer(
            ignoring: MyApp.dynamicColorActive,
            child: Opacity(
              opacity: MyApp.dynamicColorActive ? 0.45 : 1,
              child: _swatchGrid(
                crossCount: isLandscapeUiForm ? 7 : 4,
                itemCount: colorThemeTypes.length,
                itemBuilder: (context, i) {
                  final theme = colorThemeTypes[i];
                  final selected = Pref.customColor == i;
                  return _colorSwatch(context, i, theme, selected);
                },
              ),
            ),
          )
        else ...[
          // 遥控焦点色（TV 焦点视觉统一通道，2026-09-26 用户拍板）：首格
          // 「跟随主题」= Pref.tvFocusColor -1；其余为调色板覆盖色。改色
          // 后 forceAppUpdate 全树重建，AppColors.focusRing 重新求值
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 4, 2, 0),
            child: Text(
              '遥控器/键盘焦点框颜色，默认跟随主题色',
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ),
          const SizedBox(height: 10),
          _swatchGrid(
            crossCount: isLandscapeUiForm ? 7 : 4,
            itemCount: colorThemeTypes.length + 1,
            itemBuilder: (context, i) {
              if (i == 0) {
                return _focusSwatch(
                  context,
                  selected: Pref.tvFocusColor < 0,
                  swatch: AppColors.primary,
                  label: '跟随主题',
                  onTap: () {
                    Pref.tvFocusColor = -1;
                    ThemeUtils.bumpRevision();
                  },
                );
              }
              final theme = colorThemeTypes[i - 1];
              return _focusSwatch(
                context,
                selected: Pref.tvFocusColor == i - 1,
                swatch: theme.color,
                label: theme.label,
                onTap: () {
                  Pref.tvFocusColor = i - 1;
                  ThemeUtils.bumpRevision();
                },
              );
            },
          ),
        ],
        SwitchListTile(
          dense: true,
          title: const Text(
            '动态取色（Material You）',
            style: TextStyle(fontSize: 13),
          ),
          subtitle: const Text(
            '开启后使用系统壁纸取色，应用内主题色选择暂不生效',
            style: TextStyle(fontSize: 11),
          ),
          value: Pref.dynamicColor,
          // 运行中打开必须当场取色：_light/_dark 静态缓存只在启动时（开关
          // 已开）获取，缺这一步「运行中打开」永远不生效（种子色旁路不发生）
          onChanged: (v) async {
            GStorage.setting.put('dynamicColor', v);
            if (v && !MyApp.dynamicColorActive) {
              // 取色失败时 initPlatformState 已自动把开关写回 false；
              // accent 来源 = ROM 不暴露壁纸调色板（如 MIUI），如实提示
              final source = await MyApp.initPlatformState();
              if (source == null) {
                SmartDialog.showToast('当前设备不支持动态取色');
              } else if (source == 'accent') {
                SmartDialog.showToast('本设备不支持壁纸取色，已使用系统强调色');
              }
            }
            ThemeUtils.bumpRevision();
            if (mounted) setState(() {});
          },
        ),
        // 推荐配置：弹选择小盒（三套预设：道长/琥珀黄昏/蜜桃仙境），
        // 点选即全量落盘+刷新
        ListTile(
          dense: true,
          leading: const Icon(Icons.palette_outlined, size: 20),
          title: const Text('推荐配置', style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            '道长主题 · 琥珀黄昏 · 蜜桃仙境，点按选用',
            style: TextStyle(fontSize: 11),
          ),
          onTap: _showPresetPicker,
        ),
        // 界面密度：复用全局缩放管线（Pref.uiScale/defaultTextScale，
        // main._builder 消费）——P0-P3 固定收紧之上的用户可调兜底档
        ListTile(
          dense: true,
          title: const Text('界面密度', style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            '紧凑档在标准布局上再整体收一档',
            style: TextStyle(fontSize: 11),
          ),
          trailing: SegmentedButton<int>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: 0, label: Text('标准')),
              ButtonSegment(value: 1, label: Text('紧凑')),
              ButtonSegment(value: 2, label: Text('特紧凑')),
            ],
            selected: {_densityIndex},
            onSelectionChanged: (modes) {
              final (scale, textScale) = switch (modes.first) {
                1 => (1.06, 0.96),
                2 => (1.12, 0.92),
                _ => (1.0, 1.0),
              };
              GStorage.setting.put('uiScale', scale);
              GStorage.setting.put('defaultTextScale', textScale);
              ThemeUtils.bumpRevision();
            },
          ),
        ),
        // 筛选显示方式（docs/ui/VOD-FILTER-MODE2-DESIGN.md §七）：方案 1
        // 弹层（默认，现状）↔ 方案 2 常驻筛选行（每组一行）。仅竖屏/窄窗
        // 生效——宽屏/TV/横屏恒为左侧常驻栏（副标题说明，不做平台隐藏）
        ListTile(
          dense: true,
          title: const Text('筛选显示方式', style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            '常驻筛选行：每个筛选条件各占一行排在分类下方，超出可横向滑动，'
            '⌄ 展开该条件的全部项目。横屏 / TV / 桌面宽屏恒为左侧常驻栏，'
            '不受此项影响。',
            style: TextStyle(fontSize: 11),
          ),
          trailing: SegmentedButton<FilterDisplay>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(
                value: FilterDisplay.sheet,
                label: Text('弹层（默认）'),
              ),
              ButtonSegment(
                value: FilterDisplay.inline,
                label: Text('常驻筛选行'),
              ),
            ],
            selected: {Pref.filterDisplay},
            onSelectionChanged: (modes) => _setFilterDisplay(modes.first),
          ),
        ),
        // 剧名跑马灯：片名溢出时循环滚动展示（默认关=静态截断）
        SwitchListTile(
          dense: true,
          title: const Text('剧名跑马灯滚动', style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            '片名过长时循环滚动展示，关闭则静态截断',
            style: TextStyle(fontSize: 11),
          ),
          value: Pref.vodNameMarquee,
          onChanged: (v) {
            Pref.setVodNameMarquee(v);
            ThemeUtils.bumpRevision();
            setState(() {});
          },
        ),
        const Divider(height: 24),
        _groupHeader(context, '背景图'),
        _backgroundSection(context),
        const Divider(height: 24),
        _groupHeader(context, '加载动画'),
        _loadingAnimSection(context),
        const Divider(height: 24),
        _groupHeader(context, '质感'),
        SwitchListTile(
          dense: true,
          title: const Text('玻璃质感', style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            '顶栏/底部导航/卡片半透明毛玻璃效果',
            style: TextStyle(fontSize: 11),
          ),
          value: Pref.bgGlass,
          onChanged: (v) => _applyBg(() => Pref.setBgGlass(v)),
        ),
        if (Pref.bgGlass && AppBackground.enabled)
          _sliderTile(
            context,
            title: '玻璃浓度',
            value: _glassEditing ?? Pref.bgGlassOpacity,
            min: 0.30,
            max: 0.85,
            divisions: 11,
            label: '${((_glassEditing ?? Pref.bgGlassOpacity) * 100).round()}%',
            onChanged: (v) => setState(() => _glassEditing = v),
            onChangeEnd: (v) => _applyBg(() => Pref.setBgGlassOpacity(v)),
          ),
        const Divider(height: 24),
        _groupHeader(context, '底部导航'),
        // 底部导航常驻首页（首页在第 0 位，关闭后其余 tab 前移一位）；
        // ShellController.showHomeTab 是 Rx，改动即时刷新底部导航
        SwitchListTile(
          dense: true,
          title: const Text('底部导航常驻首页', style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            '关闭时隐藏首页按钮，其余 tab 依次前移',
            style: TextStyle(fontSize: 11),
          ),
          value: Pref.showHomeTab,
          onChanged: _setHomeTab,
        ),
        // 底部导航常驻点播（2026-10-20 用户拍板，默认关）：点播/电视从
        // 「恒显固定项」降为可关项，新装默认底栏 = 首页/AI/实验室/我的。
        // ⚠️ 关的是底栏可见性——页面恒挂载，程序化入口（自动化/web 桥/
        // 详情返回等）仍可达，不会断 VodController
        //
        // 授权门（2026-10-20 用户拍板）：影视类功能未授权时**这些开关
        // 连按钮都不显示**（不是灰显、不是点了提示）——没授权就等于没有
        // 这个功能，不给用户看到无法使用的东西。
        if (mediaVisible) ...[
          SwitchListTile(
            dense: true,
            title: const Text('底部导航常驻点播', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '关闭时隐藏点播按钮（首页内容区仍可浏览；仅影响底栏显示）',
              style: TextStyle(fontSize: 11),
            ),
            value: Pref.showVodTab,
            onChanged: _setVodTab,
          ),
          // 底部导航常驻电视（默认关，同上）
          SwitchListTile(
            dense: true,
            title: const Text('底部导航常驻电视', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '关闭时隐藏电视按钮（横屏侧栏同步隐藏）',
              style: TextStyle(fontSize: 11),
            ),
            value: Pref.showLiveTab,
            onChanged: _setLiveTab,
          ),
          // 底部导航常驻搜索（默认关：搜索入口在点播区右上角）；
          // ShellController.showSearchTab 是 Rx，改动即时刷新底部导航。
          // 搜索查的是影视源，归影视门（无源时搜索页无意义）
          SwitchListTile(
            dense: true,
            title: const Text('底部导航常驻搜索', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '关闭时从点播区右上角进入搜索',
              style: TextStyle(fontSize: 11),
            ),
            value: Pref.showSearchTab,
            onChanged: _setSearchTab,
          ),
          // 底部导航常驻书架（2026-09-24 用户需求）：竖屏底栏与横屏 Rail
          // 的书架入口均随开关显隐
        ],
        // 底部导航常驻 AI 助手（2026-09-25 用户需求，默认开）：
        // AGENT-TAB-DESIGN §三——对话式遥控主入口；未装 Agent UI 插件时
        // tab 内容出兜底引导，开关不隐藏
        SwitchListTile(
          dense: true,
          title: const Text('底部导航常驻 AI 助手', style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            '对话式遥控：换源 / 搜索 / 播放控制（横屏侧栏同步）',
            style: TextStyle(fontSize: 11),
          ),
          value: Pref.showAgentTab,
          onChanged: _setAgentTab,
        ),
        // 底部导航常驻实验室（2026-10-20 用户需求，默认开）：孵化功能收口
        // 页（编程测试/Linux 沙盒/py 源管理/壳转 T4/嗅探测试）
        SwitchListTile(
          dense: true,
          title: const Text('底部导航常驻实验室', style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            '编程测试 · Linux 沙盒 · py 源管理 · 壳转 T4 · 嗅探测试',
            style: TextStyle(fontSize: 11),
          ),
          value: Pref.showLabTab,
          onChanged: _setLabTab,
        ),
        // 自定义标签页入口（分组内追加；2026-10-03 用户反馈「像 label 不像
        // 入口」——卡片化提视觉层级，与开关行拉开）。
        // 授权门（2026-10-20）：自定义 tab 本质是影视源特化视图，
        // 未授权时整个入口不显示
        if (mediaVisible)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Material(
            color: cs.primary.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => Get.toNamed(Routes.customTabs),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.dashboard_customize,
                      size: 20,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Text(
                                '自定义标签页',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Obx(
                                () => Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: cs.primary.withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    '${ShellController.to.customTabs.length}',
                                    style: TextStyle(
                                      fontSize: 10,
                                      color: cs.primary,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '专属点播页：按类别/源范围独立换源与过滤',
                            style: TextStyle(fontSize: 11, color: cs.outline),
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.chevron_right, size: 20, color: cs.primary),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _groupHeader(BuildContext context, String title) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(left: 2, bottom: 4),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w700,
          color: cs.primary,
        ),
      ),
    );
  }

  /// 统一滑条行：拖动实时预览（本地态），松手 onChangeEnd 落盘
  Widget _sliderTile(
    BuildContext context, {
    required String title,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String label,
    required ValueChanged<double> onChanged,
    required ValueChanged<double> onChangeEnd,
  }) {
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: const Text('', style: TextStyle(fontSize: 13)),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$title · $label', style: const TextStyle(fontSize: 12)),
          TvSlider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            divisions: divisions,
            label: label,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ],
      ),
    );
  }

  /// 底部导航常驻首页开关：落盘 + 通知 ShellController + 刷新开关状态
  void _setHomeTab(bool v) {
    GStorage.setting.put('showHomeTab', v);
    if (Get.isRegistered<ShellController>()) {
      final shell = ShellController.to;
      // 下标校正保持当前页面：重开整体后移一位；关闭整体前移一位，
      // 正停在首页（index 0）则原地落在点播
      final i = shell.index.value;
      shell.index.value = v ? i + 1 : (i == 0 ? 0 : i - 1);
      shell.showHomeTab.value = v;
    }
    setState(() {}); // 开关状态实时刷新（StatelessWidget 下不会重建）
  }

  /// 底部导航常驻搜索开关
  void _setSearchTab(bool v) {
    GStorage.setting.put('showSearchTab', v);
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.showSearchTab.value = v;
    }
    setState(() {});
  }

  void _setAgentTab(bool v) {
    GStorage.setting.put('showAgentTab', v);
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.showAgentTab.value = v;
    }
    setState(() {});
  }

  /// 底部导航常驻实验室开关（默认开；开启后「实验室」成为壳 tab）
  void _setLabTab(bool v) {
    Pref.showLabTab = v;
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.showLabTab.value = v;
    }
    setState(() {});
  }

  /// 底部导航常驻点播开关（默认关；页面恒挂载，仅控底栏可见性）
  void _setVodTab(bool v) {
    Pref.showVodTab = v;
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.showVodTab.value = v;
    }
    setState(() {});
  }

  /// 底部导航常驻电视开关（默认关，同上）
  void _setLiveTab(bool v) {
    Pref.showLiveTab = v;
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.showLiveTab.value = v;
    }
    setState(() {});
  }

  // ===== 加载动画（docs/ui/LOADING-ANIM-CUSTOM-DESIGN.md）=====

  /// 模式/内置选张落盘 + 刷新。消费侧＝页面 build 时的 LoadingAnim.resolved()：
  /// bumpRevision 全壳刷新链让常驻页（LazyIndexedStack 非激活短路）切回时
  /// 重建到位；当次加载保持旧动画到结束可接受（设计稿 §七）
  void _setAnimMode(String mode, [String? builtin]) {
    Pref.setLoadingAnimMode(mode);
    if (builtin != null) Pref.setLoadingAnimBuiltin(builtin);
    _refreshAnim();
  }

  void _selectCustomAnim(int i) {
    final paths = Pref.loadingAnimPaths;
    if (i < 0 || i >= paths.length) return;
    Pref.setLoadingAnimPath(paths[i]);
    Pref.setLoadingAnimMode('custom');
    _refreshAnim();
    SmartDialog.showToast('已切换');
  }

  /// 刷新链：全壳 bumpRevision + 动态 id 重绑（item/del 随素材表变化）+
  /// 本页 setState（导入/删除是异步链，State 可能已 dispose，守卫）
  void _refreshAnim() {
    ThemeUtils.bumpRevision();
    _bindActions();
    if (mounted) setState(() {});
  }

  /// 删除第 i 项（免确认核心，直驱 id 与 UI 确认弹窗共用）：
  /// 删文件 + 移出列表；删除当前选中项 → 指针移剩余首项，
  /// 库空回落内置 dance（设计稿 §六交互）
  void _deleteAnimAt(int i) {
    final paths = Pref.loadingAnimPaths;
    if (i < 0 || i >= paths.length) return;
    final path = paths.removeAt(i);
    Pref.setLoadingAnimPaths(paths);
    if (Pref.loadingAnimPath == path) {
      Pref.setLoadingAnimPath(paths.isEmpty ? '' : paths.first);
      if (paths.isEmpty && Pref.loadingAnimMode == 'custom') {
        Pref.setLoadingAnimMode('builtin');
        Pref.setLoadingAnimBuiltin('dance');
        SmartDialog.showToast('素材库已空，回落内置动画');
      }
    }
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
    _refreshAnim();
  }

  /// UI 删除通道（触摸角标直点 / TV 菜单键 onMenu 同一确认弹窗）
  Future<void> _confirmDeleteAnim(BuildContext context, int i) async {
    if (i < 0 || i >= Pref.loadingAnimPaths.length) return;
    final ok = await confirmAction(context, content: '删除该动画素材？');
    if (!ok || !mounted) return;
    _deleteAnimAt(i);
  }

  /// SAF 导入 gif/动图 webp → 拷入 loading_anims/（文件名带毫秒时间戳，
  /// Flutter 图片缓存按路径键控）→ 首帧解码校验 → 选中即生效
  Future<void> _importCustomAnim() async {
    try {
      final res = await FilePicker.pickFiles(type: FileType.image);
      final src = res.singleOrNull?.path;
      if (src == null || src.isEmpty) return;
      final ext = p.extension(src).toLowerCase();
      if (ext != '.gif' && ext != '.webp') {
        SmartDialog.showToast('仅支持 GIF / 动图 WebP');
        return;
      }
      final f = File(src);
      if (f.lengthSync() > 10 * 1024 * 1024) {
        SmartDialog.showToast('文件超过 10MB 上限');
        return;
      }
      final dir = await getApplicationSupportDirectory();
      final name = 'loading_${DateTime.now().millisecondsSinceEpoch}$ext';
      final target = File(p.join(dir.path, 'loading_anims', name));
      await target.parent.create(recursive: true);
      await f.copy(target.path);
      // 首帧解码校验：防垃圾文件进库后每帧解码报错刷屏（失败删残留）
      try {
        final codec = await ui.instantiateImageCodec(
          await target.readAsBytes(),
        );
        codec.dispose();
      } catch (_) {
        try {
          target.deleteSync();
        } catch (_) {}
        SmartDialog.showToast('文件无法解码');
        return;
      }
      final paths = Pref.loadingAnimPaths..add(target.path);
      Pref.setLoadingAnimPaths(paths);
      Pref.setLoadingAnimPath(target.path);
      Pref.setLoadingAnimMode('custom');
      _refreshAnim();
      SmartDialog.showToast('已添加并启用');
    } catch (e) {
      SmartDialog.showToast('导入失败：$e');
    }
  }

  /// 加载动画节：实时预览条 + 4 卡选择行 + 自定义素材管理条
  Widget _loadingAnimSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mode = Pref.loadingAnimMode;
    final paths = Pref.loadingAnimPaths;
    final selPath = Pref.loadingAnimPath;
    final selValid = selPath.isNotEmpty && File(selPath).existsSync();
    final anim = LoadingAnim.resolved();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        // 当前动画实时预览（所见即所得；关闭态 = 骨架屏示意）
        Container(
          height: 110,
          margin: const EdgeInsets.only(bottom: 10),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: ColoredBox(
              color: cs.onSurface.withValues(alpha: 0.04),
              child: anim == null
                  ? VodSkeletonGrid.fromWidth(
                      MediaQuery.sizeOf(context).width - 24,
                    )
                  : Center(child: anim),
            ),
          ),
        ),
        // 选择行 5 卡：关闭 / dance / hudie / dance4 / 自定义
        SizedBox(
          height: 64,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: 5,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              switch (i) {
                case 0:
                  return _animOption(
                    context,
                    selected: mode == 'off',
                    onTap: () => _setAnimMode('off'),
                    child: Icon(Icons.block, size: 22, color: cs.outline),
                    label: '关闭',
                  );
                case 1:
                  return _animOption(
                    context,
                    // builtin 值任意旧串默认回落 dance（与 resolved 一致）
                    selected:
                        mode == 'builtin' &&
                        (Pref.loadingAnimBuiltin == 'dance' ||
                            (Pref.loadingAnimBuiltin != 'hudie' &&
                                Pref.loadingAnimBuiltin != 'dance4')),
                    onTap: () => _setAnimMode('builtin', 'dance'),
                    child: Image.asset(
                      'assets/images/dance_loading.webp',
                      fit: BoxFit.contain,
                      width: double.infinity,
                      height: double.infinity,
                    ),
                    label: 'dance',
                  );
                case 2:
                  return _animOption(
                    context,
                    selected:
                        mode == 'builtin' && Pref.loadingAnimBuiltin == 'hudie',
                    onTap: () => _setAnimMode('builtin', 'hudie'),
                    child: Image.asset(
                      'assets/images/hudie.gif',
                      fit: BoxFit.contain,
                      width: double.infinity,
                      height: double.infinity,
                    ),
                    label: 'hudie',
                  );
                case 3:
                  return _animOption(
                    context,
                    selected:
                        mode == 'builtin' &&
                        Pref.loadingAnimBuiltin == 'dance4',
                    onTap: () => _setAnimMode('builtin', 'dance4'),
                    child: Image.asset(
                      'assets/images/dance4.webp',
                      fit: BoxFit.contain,
                      width: double.infinity,
                      height: double.infinity,
                    ),
                    label: 'dance4',
                  );
                default:
                  return _animOption(
                    context,
                    selected: mode == 'custom',
                    onTap: () => _setAnimMode('custom'),
                    child: selValid
                        ? ClipRRect(
                            borderRadius: BorderRadius.circular(7),
                            child: Image.file(
                              File(selPath),
                              fit: BoxFit.cover,
                              width: double.infinity,
                              height: double.infinity,
                              // 缩略 46dp×3 限解码，防大图全量解码
                              cacheWidth: 46 * 3,
                              errorBuilder: (_, _, _) => Icon(
                                Icons.broken_image_outlined,
                                size: 18,
                                color: cs.outline,
                              ),
                            ),
                          )
                        : Icon(
                            Icons.add_photo_alternate_outlined,
                            size: 22,
                            color: cs.onSurfaceVariant,
                          ),
                    label: '自定义',
                  );
              }
            },
          ),
        ),
        // 素材管理条（仅自定义模式展开）：缩略 + 选中描边 + 删除角标 + 添加
        if (mode == 'custom') ...[
          Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 4),
            child: Text(
              '我的素材 · 点选生效，点角标或菜单键删除',
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ),
          SizedBox(
            height: 64,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: paths.length + 1,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (context, i) {
                if (i == paths.length) {
                  return _animOption(
                    context,
                    selected: false,
                    onTap: _importCustomAnim,
                    child: Icon(
                      Icons.add,
                      size: 22,
                      color: cs.onSurfaceVariant,
                    ),
                    label: '添加',
                  );
                }
                return _animAssetCard(context, i);
              },
            ),
          ),
        ],
      ],
    );
  }

  /// 选择卡（_bgOption 同款 Column + DsFocusable 外壳）：实底 child 会
  /// 盖住 InkWell 焦点底衬，焦点描边/光晕画外层（照 _colorSwatch 先例）
  Widget _animOption(
    BuildContext context, {
    required bool selected,
    required VoidCallback onTap,
    required Widget child,
    required String label,
  }) {
    final cs = Theme.of(context).colorScheme;
    return DsFocusable(
      onActivate: onTap,
      focusFill: true,
      showBadge: false,
      borderRadius: 10,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 46,
              height: 46,
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: selected ? AppColors.primary : Colors.transparent,
                  width: 1.4,
                ),
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(
                    color: cs.outline.withValues(alpha: 0.2),
                    width: 0.8,
                  ),
                ),
                child: child,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10,
                color: selected ? AppColors.primary : cs.onSurfaceVariant,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 素材条卡片：首帧缩略 + 选中描边 + 触摸删除角标（TV 删除走
  /// DsFocusable.onMenu 菜单键，角标热区小遥控难点）
  Widget _animAssetCard(BuildContext context, int i) {
    final cs = Theme.of(context).colorScheme;
    final path = Pref.loadingAnimPaths[i];
    final selected = Pref.loadingAnimPath == path && File(path).existsSync();
    return DsFocusable(
      onActivate: () => _selectCustomAnim(i),
      onMenu: () => _confirmDeleteAnim(context, i),
      focusFill: true,
      showBadge: false,
      borderRadius: 10,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _selectCustomAnim(i),
        child: SizedBox(
          width: 64,
          height: 64,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Stack(
                children: [
                  Container(
                    width: 46,
                    height: 46,
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: selected
                            ? AppColors.primary
                            : Colors.transparent,
                        width: 1.4,
                      ),
                    ),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: cs.outline.withValues(alpha: 0.2),
                          width: 0.8,
                        ),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(7),
                        child: Image.file(
                          File(path),
                          fit: BoxFit.cover,
                          width: double.infinity,
                          height: double.infinity,
                          cacheWidth: 46 * 3,
                          errorBuilder: (_, _, _) => Icon(
                            Icons.broken_image_outlined,
                            size: 18,
                            color: cs.outline,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    right: 0,
                    top: 0,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _confirmDeleteAnim(context, i),
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          color: cs.error,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(Icons.close, size: 10, color: cs.onError),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 背景图设置：来源（无/内置渐变/内置图/自定义）+ 透明度/模糊/蒙层滑条
  /// （启用后壳子铺背景层，tab 页透明透出）
  Widget _backgroundSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final enabled = AppBackground.enabled;
    final isImageBg = Pref.bgType == 'image' || Pref.bgType == 'custom';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        // 当前背景预览（真实渲染含蒙层，所见即所得）
        if (enabled)
          Container(
            height: 110,
            margin: const EdgeInsets.only(bottom: 10),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: AppBackground.layerOf(cs.brightness),
            ),
          ),
        // 夜场提示：亮色背景自动垫暗（docs/ui/UI-REDESIGN-PHASE3.md §5.2）
        if (enabled &&
            AppColors.isDark &&
            !(Pref.bgType == 'builtin' &&
                kBuiltinBackgrounds[Pref.bgBuiltinIndex.clamp(
                      0,
                      kBuiltinBackgrounds.length - 1,
                    )]
                    .isDark))
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '夜场模式下亮色背景将自动垫暗',
              style: TextStyle(
                fontSize: 11,
                color: cs.onSurfaceVariant.withValues(alpha: 0.8),
              ),
            ),
          ),
        SizedBox(
          height: 64,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: kBuiltinBackgrounds.length + 2,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              // 0=无 1..N=内置 N+1=自定义
              if (i == 0) {
                return _bgOption(
                  context,
                  selected: Pref.bgType == 'none',
                  onTap: () => _applyBg(() {
                    Pref.setBgType('none');
                  }),
                  child: Icon(Icons.block, size: 22, color: cs.outline),
                  label: '无',
                );
              }
              if (i == kBuiltinBackgrounds.length + 1) {
                final isCustom = Pref.bgType == 'custom';
                return _bgOption(
                  context,
                  selected: isCustom,
                  onTap: () async {
                    final ok = await AppBackground.pickCustomImage();
                    if (ok && mounted) {
                      ThemeUtils.bumpRevision();
                      setState(() {});
                      SmartDialog.showToast('自定义背景已启用');
                    }
                  },
                  child: isCustom && Pref.bgCustomPath.isNotEmpty
                      ? ClipRRect(
                          borderRadius: BorderRadius.circular(7),
                          child: Image.file(
                            File(Pref.bgCustomPath),
                            fit: BoxFit.cover,
                            width: double.infinity,
                            height: double.infinity,
                          ),
                        )
                      : Icon(
                          Icons.add_photo_alternate_outlined,
                          size: 22,
                          color: cs.onSurfaceVariant,
                        ),
                  label: '自定义',
                );
              }
              final idx = i - 1;
              final b = kBuiltinBackgrounds[idx];
              return _bgOption(
                context,
                selected:
                    Pref.bgType == 'builtin' && Pref.bgBuiltinIndex == idx,
                onTap: () => _applyBg(() {
                  Pref.setBgBuiltinIndex(idx);
                  Pref.setBgType('builtin');
                }),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(7),
                    gradient: LinearGradient(
                      colors: b.colors,
                      begin: b.begin,
                      end: b.end,
                    ),
                  ),
                  child: const SizedBox.expand(),
                ),
                label: b.name,
              );
            },
          ),
        ),
        // 内置图片背景：21 张竖屏壁纸缩略图（横向滚动预览，点选即用）
        SizedBox(
          height: 64,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: kBuiltinImageBackgrounds.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              return _bgOption(
                context,
                selected: Pref.bgType == 'image' && Pref.bgImageIndex == i,
                onTap: () => _applyBg(() {
                  Pref.setBgImageIndex(i);
                  Pref.setBgType('image');
                }),
                child: Image.asset(
                  kBuiltinImageBackgrounds[i],
                  fit: BoxFit.cover,
                  width: double.infinity,
                  height: double.infinity,
                  // 缩略图 46dp 逻辑宽 × 3 余量限解码，防 1080×2340 原图全量解码
                  cacheWidth: 46 * 3,
                ),
                label: '${i + 1}',
              );
            },
          ),
        ),
        if (enabled) ...[
          _sliderTile(
            context,
            title: '背景透明度',
            value: _opacityEditing ?? Pref.bgOpacity,
            min: 0,
            max: 1,
            divisions: 10,
            label: '${((_opacityEditing ?? Pref.bgOpacity) * 100).round()}%',
            onChanged: (v) => setState(() => _opacityEditing = v),
            onChangeEnd: (v) => _applyBg(() => Pref.setBgOpacity(v)),
          ),
          if (isImageBg)
            _sliderTile(
              context,
              title: '模糊强度',
              value: _blurEditing ?? Pref.bgBlurSigma,
              min: 0,
              max: 30,
              divisions: 15,
              label: (Pref.bgBlurSigma == 0 && _blurEditing == null)
                  ? '关'
                  : 'σ ${(_blurEditing ?? Pref.bgBlurSigma).round()}',
              onChanged: (v) => setState(() => _blurEditing = v),
              onChangeEnd: (v) => _applyBg(() => Pref.setBgBlurSigma(v)),
            ),
          _sliderTile(
            context,
            title: '蒙层浓度',
            value: _dimPreview,
            min: 0,
            max: 0.7,
            divisions: 14,
            label: '${(_dimPreview * 100).round()}%',
            onChanged: (v) => setState(() => _dimEditing = v),
            onChangeEnd: (v) => _applyBg(() => Pref.setBgDim(v)),
          ),
        ],
      ],
    );
  }

  double get _dimPreview =>
      _dimEditing ?? Pref.bgDim.clamp(0.0, 0.7).toDouble();

  double? _dimEditing;
  double? _opacityEditing;
  double? _blurEditing;
  double? _glassEditing;

  /// 应用背景变更：落盘 + 全局重建（与主题色同一机制）
  void _applyBg(VoidCallback apply) {
    apply();
    _dimEditing = null;
    _opacityEditing = null;
    _blurEditing = null;
    _glassEditing = null;
    ThemeUtils.bumpRevision();
    setState(() {});
  }

  Widget _bgOption(
    BuildContext context, {
    required bool selected,
    required VoidCallback onTap,
    required Widget child,
    required String label,
  }) {
    final cs = Theme.of(context).colorScheme;
    // 与 _animOption 同款 DsFocusable 外壳（2026-10-07 焦点审计：本组唯
    // 一漏包的裸 InkWell——实底 child 盖住焦点底衬，描边画外层）
    return DsFocusable(
      onActivate: onTap,
      focusFill: true,
      showBadge: false,
      borderRadius: 10,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 46,
              height: 46,
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: selected ? AppColors.primary : Colors.transparent,
                  width: 1.4,
                ),
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(
                    color: cs.outline.withValues(alpha: 0.2),
                    width: 0.8,
                  ),
                ),
                child: child,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10,
                color: selected ? AppColors.primary : cs.onSurfaceVariant,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 色块网格（Wrap 版）：**勿改回 shrinkWrap GridView**——GridView 即使
  /// physics 禁滚也自带独立 Scrollable，Flutter 方向遍历有 same-scrollable
  /// 过滤（focus_traversal.dart `_findNextFocusInDirection`），焦点在外层
  /// 行（主题模式/动态取色等）时整个网格会被当作异 Scrollable 跳过
  ///（2026-09-27 「28 色块没法切焦点」第二根因，真机取证）。Wrap 无
  /// Scrollable，色块与外层行同属 ListView 一个遍历域
  Widget _swatchGrid({
    required int crossCount,
    required int itemCount,
    required IndexedWidgetBuilder itemBuilder,
  }) {
    return LayoutBuilder(
      builder: (context, cons) {
        final cell = (cons.maxWidth - (crossCount - 1) * 10) / crossCount;
        return Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (var i = 0; i < itemCount; i++)
              SizedBox(
                width: cell,
                height: cell,
                child: itemBuilder(context, i),
              ),
          ],
        );
      },
    );
  }

  Widget _colorSwatch(
    BuildContext context,
    int index,
    ColorTheme theme,
    bool selected,
  ) {
    final cs = Theme.of(context).colorScheme;
    // DsFocusable：色块是实底 child，InkWell 的焦点底衬画在其下被完全
    // 盖住——「28 色块焦点切不动」实为焦点在动但视觉全无（2026-09-27
    // 用户实锤）。描边/光晕画外层可见；OK 激活替代 tap（动态取色接管
    // 时禁用，与 IgnorePointer 触摸禁用同语义）
    return DsFocusable(
      onActivate: MyApp.dynamicColorActive
          ? null
          : () {
              GStorage.setting.put('customColor', index);
              AppColors.applyThemeColor(index);
              ThemeUtils.bumpRevision();
            },
      focusFill: true,
      showBadge: false,
      borderRadius: 10,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          GStorage.setting.put('customColor', index);
          AppColors.applyThemeColor(index);
          ThemeUtils.bumpRevision();
        },
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? AppColors.primary : Colors.transparent,
              width: 1.4,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Stack(
                alignment: Alignment.center,
                children: [
                  Container(
                    width: 40,
                    height: 28,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(7),
                      gradient: theme.gradient == null
                          ? null
                          : LinearGradient(
                              colors: theme.gradient!,
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                      color: theme.gradient == null ? theme.color : null,
                    ),
                  ),
                  if (selected)
                    Container(
                      width: 40,
                      height: 28,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(7),
                        color: Colors.black26,
                      ),
                      child: Icon(Icons.check, size: 18, color: cs.onPrimary),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                theme.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  color: selected ? AppColors.primary : cs.onSurfaceVariant,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 遥控焦点色格（_colorSwatch 的单色简化版）：色块 + label + 选中描边。
  /// 选中描边用 AppColors.focusRing 所见即所得（选中「跟随主题」时
  /// focusRing == primary，行为与主题色网格一致）
  Widget _focusSwatch(
    BuildContext context, {
    required bool selected,
    required Color swatch,
    required String label,
    required VoidCallback onTap,
  }) {
    final cs = Theme.of(context).colorScheme;
    // DsFocusable 同 _colorSwatch：实底 child 盖住 InkWell 焦点底衬，
    // 焦点描边/光晕须画外层（TV 色块焦点可辨）
    return DsFocusable(
      onActivate: onTap,
      focusFill: true,
      showBadge: false,
      borderRadius: 10,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? AppColors.focusRing : Colors.transparent,
              width: 1.4,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Stack(
                alignment: Alignment.center,
                children: [
                  Container(
                    width: 40,
                    height: 28,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(7),
                      color: swatch,
                    ),
                  ),
                  if (selected)
                    Container(
                      width: 40,
                      height: 28,
                      alignment: Alignment.center,
                      decoration: const BoxDecoration(
                        borderRadius: BorderRadius.all(Radius.circular(7)),
                        color: Colors.black26,
                      ),
                      child: Icon(Icons.check, size: 18, color: cs.onPrimary),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  color: selected ? AppColors.focusRing : cs.onSurfaceVariant,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
