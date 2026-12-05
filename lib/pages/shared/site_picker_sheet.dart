import 'package:ds_player/common/density.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/pages/shared/site_actions_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/common/widgets/pill_button.dart';
import 'package:ds_player/pages/shared/site_layout_sheet.dart';
import 'package:ds_player/common/widgets/source_icon.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/site_family.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/wide_layout.dart';
// material_ui fork 的 Theme 是独立 InheritedWidget：flutter/material 的
// Theme.of 拿不到主题会回落 M3 默认紫，主题相关组件必须走 material_ui
import 'package:material_ui/material_ui.dart';
// ScrollCacheExtent（3.47 新 cache API）经 rendering 层导出，widgets 未转发
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';

/// 布局族（右上按钮循环切换，持久化为该字符串）：
/// list=列表行 / grid=3列网格 / compact=4列紧凑 / icons=5列纯图标
const List<String> kSitePickerLayouts = ['list', 'grid', 'compact', 'icons'];

/// 打开弹层自动定位当前源（2026-10-04 用户反馈：选中的源排得靠后时每次
/// 都要手动滚动找）：布局 → 单项主轴步长（px）。与 build 中各布局的
/// delegate 常量一一对应——list 行高 44 + 分隔 4；grid 3列/间距8/比例0.98、
/// compact 4列/间距8/比例1.1、icons 5列/间距6/比例1.0（单元宽 = 内容宽
/// 反推，内容宽 = 屏宽 - 弹层左右各 16 边距）。改 delegate 必须同步这里。
double sitePickerItemStride(String layout, double contentWidth) =>
    switch (layout) {
      'grid' => (contentWidth - 16) / 3 / 0.98 + 8,
      'compact' => (contentWidth - 24) / 4 / 1.1 + 8,
      'icons' => (contentWidth - 24) / 5 / 1.0 + 6,
      _ => 48.0,
    };

/// 布局每行项数（网格族 = crossAxisCount；列表 = 1）：定位偏移 = 行号 ×
/// 行步长——2026-10-17 根修（用户实锤「只有列表布局定位稳」：原实现
/// `idx * stride` 把网格列当成长列表，偏移过冲列数倍）。改 delegate
/// 的 crossAxisCount 必须同步这里（site_picker_tag_test 对账）。
int sitePickerPerRowOf(String layout) => switch (layout) {
      'grid' => 3,
      'compact' => 4,
      'icons' => 5,
      _ => 1,
    };

/// 站源选择弹层（docs/ui/UI-DESIGN.md §一.2）：
/// 搜索框 + 名称 tag 过滤（自动提取源名中的 [xx] 标签）+ 当前源高亮
/// + 源 logo（无则首字母彩色圆）+ 列表/网格布局切换。
/// 点播页顶栏「片源」与详情页站源 chip 共用；
/// [applyCurrent] = false 时只返回选择不切换全局当前源（如「首页源」设置）；
/// [currentSiteKey] 显式指定「当前使用」高亮归属——不传时默认取点播当前源。
/// 首页源选择必须传首页源 key，否则徽标标到点播源上（2026-09-26 用户实锤：
/// 首页换源面板与点播串台）。
/// [filter] 作用域过滤（自定义标签页专用，docs/ui/CUSTOM-NAV-TAB-DESIGN.md
/// §四）：叠在 tag/关键词过滤之前（红线 R9，不动既有 tag/关键词/布局体系）；
/// [scopeLabel] 标题旁徽标文本（如「小说」）。
Future<T4Site?> showSitePicker(
  BuildContext context, {
  bool applyCurrent = true,
  String title = '选择片源',
  String? currentSiteKey,
  bool Function(T4Site)? filter,
  String? scopeLabel,
}) {
  final brightness = Theme.of(context).colorScheme.brightness;
  return showAppSheetBox<T4Site>(
    context,
    // 背景启用时弹层玻璃化：半透明底色 + 内容包毛玻璃（shape 沿用供禁用时描边）
    backgroundColor: AppBackground.sheetColor(brightness),
    builder: (_) => AppBackground.glassSheet(
      context,
      _SitePickerSheet(
        applyCurrent: applyCurrent,
        title: title,
        currentSiteKey: currentSiteKey,
        filter: filter,
        scopeLabel: scopeLabel,
      ),
    ),
  );
}

class _SitePickerSheet extends StatefulWidget {
  const _SitePickerSheet({
    this.applyCurrent = true,
    this.title = '选择片源',
    this.currentSiteKey,
    this.filter,
    this.scopeLabel,
  });

  final bool applyCurrent;
  final String title;

  /// 「当前使用」高亮归属；null = 跟随点播当前源（原行为）
  final String? currentSiteKey;

  /// 作用域过滤（叠在 _filtered() 链最前，null = 现状全量）
  final bool Function(T4Site)? filter;

  /// 标题旁作用域徽标（filter 非空时的语义提示）
  final String? scopeLabel;

  @override
  State<_SitePickerSheet> createState() => _SitePickerSheetState();
}

class _SitePickerSheetState extends State<_SitePickerSheet>
    with SingleTickerProviderStateMixin {
  String _keyword = '';
  String _tag = '';
  String _layout = 'list';
  bool _refreshing = false;
  // 刷新按钮旋转动画（docs/ui/SITE-PICKER-UPGRADE-DESIGN.md §2.5：800ms/圈）
  late final AnimationController _refreshSpin = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
  );
  final ScrollController _tagChipsController = ScrollController();
  /// tag chip 的 GlobalKey 缓存（tag → 稳定 key 实例）：GlobalObjectKey
  /// 的相等性走 `identical(value)`——「site_tag_$tag」两次运行时插值是
  /// 两个 String 对象永远匹配不上（chips 行定位恒静默失败实锤，
  /// 2026-10-17 修）；同实例 key 让渲染端与定位端互认。
  final Map<String, GlobalKey> _tagKeys = {};
  GlobalKey _tagKeyOf(String tag) =>
      _tagKeys.putIfAbsent(tag, GlobalKey.new);
  // 源列表滚动：打开首帧自动定位当前源（_locateCurrent），布局切换从顶部
  // 重新开始（不同布局步长不同，恢复旧偏移无意义）
  final ScrollController _listCtrl = ScrollController();
  bool _locatedCurrent = false;
  late final TextEditingController _searchCtrl;

  @override
  void initState() {
    super.initState();
    // 状态持久化：布局/tag/搜索词跨次打开恢复（全部入口共享一份记忆）
    _layout = Pref.sitePickerLayout;
    _tag = Pref.sitePickerTag;
    _keyword = Pref.sitePickerKeyword;
    _searchCtrl = TextEditingController(text: _keyword);
    // 打开即定位：首帧后当前源滚进视口 + 当前 tag chip 滚进可视区
    //（记忆的 tag 排得靠后时——如 WEB——tag 条不再显示在开头段）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _locateCurrent();
      _scrollTagToSelected();
    });
    // 真机自动化：弹层内部控件按 id 注册（布局循环/打开面板/刷新/全部标签/固定家族 tag）
    // + 全量源条目 site.pick.<key>（tap 语义与搜索/tag 过滤无关，全量注册）
    UiActions.bindScope('site_picker', {
      'site.layout_toggle': _cycleLayout,
      'site.layout_open': _openLayoutPicker,
      'site.refresh': _doRefresh,
      'site.tag_all': _showTagSheet,
      for (final t in kSitePickerFixedTags) 'site.tag.$t': () => _selectTag(t),
      for (final s in SiteController.to.activeSites)
        'site.pick.${s.key}': () => _pick(s),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('site_picker');
    _refreshSpin.dispose();
    _tagChipsController.dispose();
    _listCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  /// 把当前源滚进视口（居中略偏上）：按布局行步长与行号推算目标偏移。
  /// 当前源被作用域/搜索/tag 滤掉时不动；刷新补出源列表后同样生效
  /// （_doRefresh 收尾再调一次）。幂等，一次打开只定位一次。
  /// 2026-10-17 根修：网格族偏移 = **行号** × 行步长（idx ~/ 列数）——
  /// 原 `idx * stride` 只对单列列表成立，网格下过冲列数倍定位失效
  void _locateCurrent() {
    if (_locatedCurrent || !mounted || !_listCtrl.hasClients) return;
    final currentKey =
        widget.currentSiteKey ?? SiteController.to.current.value?.key;
    final idx = currentKey == null
        ? -1
        : _filtered(_scopedSites()).indexWhere((s) => s.key == currentKey);
    if (idx < 0) return;
    _locatedCurrent = true;
    final pos = _listCtrl.position;
    final stride = sitePickerItemStride(
      _layout,
      MediaQuery.sizeOf(context).width - 32,
    );
    final row = idx ~/ sitePickerPerRowOf(_layout);
    _listCtrl.jumpTo(
      (row * stride - (pos.viewportDimension - stride) / 2).clamp(
        0.0,
        pos.maxScrollExtent,
      ),
    );
  }

  /// 打开首帧把记忆的当前 tag chip 滚进视口（用户诉求：至少可视区域
  /// 有当前选中的那个 tag；chips 行 cacheExtent 已放大全量构建，key ctx
  /// 恒可用）——与面板选后定位共用同一 key 缓存
  void _scrollTagToSelected() {
    if (!mounted) return;
    final tag = _tag.isEmpty ? '全部' : _tag;
    final ctx = _tagKeyOf(tag).currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 200),
      alignment: 0.3,
    );
  }

  /// 静默循环切下一档布局（UI 按钮已改开面板；此函数保留给真机自动化
  /// site.layout_toggle——循环语义无面板等待成本，验收清单要求保留）
  void _cycleLayout() {
    final i = kSitePickerLayouts.indexOf(_layout);
    _layout = kSitePickerLayouts[(i + 1) % kSitePickerLayouts.length];
    Pref.setSitePickerLayout(_layout);
    setState(() {});
    _relayoutToCurrent();
  }

  /// 布局切换后按新布局步长重新定位当前源（2026-10-17 用户实锤：原
  /// 「切布局回顶部」在其他布局上等于丢失定位，长列表要手动找）——
  /// 面板选与自动化循环两条切换路径共用
  void _relayoutToCurrent() {
    _locatedCurrent = false;
    WidgetsBinding.instance.addPostFrameCallback((_) => _locateCurrent());
  }

  /// 布局盒子：打开底部面板一次选中（docs/ui/SITE-PICKER-UPGRADE-DESIGN.md §2.2）
  Future<void> _openLayoutPicker() async {
    final picked = await showSiteLayoutPicker(context, current: _layout);
    if (picked == null || picked == _layout || !mounted) return;
    setState(() => _layout = picked);
    Pref.setSitePickerLayout(_layout);
    _relayoutToCurrent();
  }

  /// 刷新源列表（docs/ui/SITE-PICKER-UPGRADE-DESIGN.md §2.3）：
  /// 按钮转圈禁点、列表可正常浏览；完成后按数量增减/不变/失败三态 toast
  Future<void> _doRefresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    _refreshSpin.repeat();
    final delta = await SiteController.to.refreshActiveWithLocal();
    if (mounted) {
      setState(() => _refreshing = false);
      _refreshSpin
        ..stop()
        ..value = 0;
      // 空态进来的（打开时无源）：列表首帧挂载后再定位
      WidgetsBinding.instance.addPostFrameCallback((_) => _locateCurrent());
    }
    switch (delta) {
      case -1:
        SmartDialog.showToast('刷新失败，请检查网络或接口配置');
      case 0:
        SmartDialog.showToast('已刷新，共 ${SiteController.to.sites.length} 个源');
      case > 0:
        SmartDialog.showToast('已刷新，新增 $delta 个源');
      default:
        SmartDialog.showToast('已刷新，减少 ${-delta} 个源');
    }
  }

  /// 作用域内的源（自定义标签页 filter 非空时 = 命中源；null = 全量）——
  /// tag 行与计数联动收窄（2026-10-03 用户实锤：换源弹层 tag 未联动，
  /// 全量 tag 点了无命中源）。基集 = activeSites（禁用源全入口不可见，
  /// SOURCE-CHECK-DESIGN §五消费点 1/6）
  List<T4Site> _scopedSites() {
    final all = SiteController.to.activeSites.toList();
    return widget.filter == null ? all : all.where(widget.filter!).toList();
  }

  void _pick(T4Site s) {
    if (widget.applyCurrent) {
      SiteController.to.setCurrent(s);
    }
    Navigator.of(context).pop(s);
  }

  /// 列表布局拖动排序（2.1.15）：ReorderableListView.onReorderItem 口径，
  /// newIndex 已按移除位预校正，直接插入（parse_manage 同款）。
  /// 拖动在过滤后的可见列表上发生，合并回完整作用域列表时：可见项按拖后
  /// 的相对顺序回填原位，非可见项不动——筛着 tag/关键词拖，看到什么就
  /// 是什么。落盘走 SiteController.setSiteOrder（按接口存顺序）。
  void _onReorderItem(int oldIndex, int newIndex) {
    final full = _scopedSites();
    final visible = _filtered(full).toList();
    if (oldIndex < 0 ||
        oldIndex >= visible.length ||
        newIndex < 0 ||
        newIndex > visible.length) {
      return;
    }
    final item = visible.removeAt(oldIndex);
    // 插入位：newIndex 已预校正（≤ 旧长）；删后长减 1，超长时贴末尾
    var at = newIndex;
    if (at > visible.length) at = visible.length;
    visible.insert(at, item);
    final visibleKeys = visible.map((s) => s.key).toSet();
    var vi = 0;
    final merged = <T4Site>[
      for (final s in full)
        visibleKeys.contains(s.key) ? visible[vi++] : s,
    ];
    SiteController.to.setSiteOrder(merged.map((s) => s.key).toList());
  }

  /// 改名（2.1.7，列表布局行尾铅笔）：只改名字；本地文件源连磁盘文件
  /// 一起改名，接口源只记覆盖表（配置文件不动）。
  Future<void> _renameSite(T4Site s) async {
    final nameCtrl = TextEditingController(text: s.name);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('改名', style: TextStyle(fontSize: 16)),
        content: ClearableTextField(
          controller: nameCtrl,
          // TV 语义下才 autofocus（readOnly 接管后不弹 IME）
          autofocus: isTvKeyboardSemantics,
          decoration: const InputDecoration(labelText: '源名称'),
        ),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Get.back<void>(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final v = nameCtrl.text.trim();
                if (v.isEmpty) {
                  SmartDialog.showToast('名称不能为空');
                  return;
                }
                if (v.contains(RegExp(r'[/\\:*?"<>|]'))) {
                  SmartDialog.showToast('名称不能包含 / \\ : * ? " < > |');
                  return;
                }
                Get.back<String>(result: v);
              },
              child: const Text('保存'),
            ),
          ]),
        ],
      ),
    );
    nameCtrl.dispose();
    if (newName == null || !mounted) return;
    final err = await SiteController.to.renameSite(s, newName);
    if (!mounted) return;
    if (err != null) {
      SmartDialog.showToast(err);
      return;
    }
    SmartDialog.showToast('已改名');
    setState(() {});
  }

  /// 删除（2.1.7，列表布局行尾 ×）：弹两个选项——「删除列表源」（只从
  /// 列表拿掉，刷新后还能回来）/「删除列表和文件源」（连本地文件夹里的
  /// 源文件一起删，删了就没了；仅文件源有此项，删文件前再确认一次）。
  /// 删正在用的源 → 自动切到被删源的下一个（末尾则切上一个，删空关弹窗）。
  Future<void> _deleteSite(
    T4Site s,
    List<T4Site> visible,
    int index,
  ) async {
    final ctl = SiteController.to;
    final fileBacked = SiteController.isFileBackedLocalSite(s);
    final isManual = s.key.startsWith('manual_');
    final content = fileBacked
        ? '「删除列表源」只从列表拿掉，刷新后还能回来；「删除列表和文件源」会同时删除手机上的源文件，删了就没了。'
        : isManual
            ? '只从列表拿掉，可在回收站里恢复。'
            : '只从列表拿掉，刷新后会重新出现。';
    final choice = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          '删除「${s.name}」？',
          style: const TextStyle(fontSize: 16),
        ),
        content: Text(content),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Get.back<void>(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Get.back<int>(result: 0),
              child: const Text('删除列表源'),
            ),
            if (fileBacked)
              FilledButton(
                onPressed: () => Get.back<int>(result: 1),
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                  foregroundColor: Theme.of(ctx).colorScheme.onError,
                ),
                child: const Text('删除列表和文件源'),
              ),
          ]),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    // 先算下一个源（删之前按当前可见列表）
    T4Site? next;
    if (index + 1 < visible.length) {
      next = visible[index + 1];
    } else if (index - 1 >= 0) {
      next = visible[index - 1];
    }
    final effectiveCurrentKey =
        widget.currentSiteKey ?? ctl.current.value?.key;
    final wasCurrent = effectiveCurrentKey == s.key;
    if (choice == 1) {
      final ok = await confirmAction(
        context,
        content: '删除「${s.name}」？会同时删除手机上的源文件，确定吗？',
        confirmText: '删除',
      );
      if (!ok || !mounted) return;
      final err = await ctl.deleteSiteWithFile(s);
      if (!mounted) return;
      if (err != null) {
        SmartDialog.showToast(err);
        return;
      }
    } else {
      await ctl.deleteListOnly(s);
      if (!mounted) return;
    }
    if (wasCurrent) {
      if (widget.currentSiteKey != null) {
        ctl.setHomeSiteKey(next?.key);
      } else {
        ctl.setCurrent(next);
      }
    }
    if (ctl.sites.isEmpty) {
      // 删空了 → 关弹窗（烛龙同款）
      Navigator.of(context).pop();
      return;
    }
    SmartDialog.showToast('已删除');
    setState(() {});
  }

  void _selectTag(String tag) {
    setState(() => _tag = tag);
    Pref.setSitePickerTag(tag);
  }

  List<String> get _tags {
    final set = <String>{};
    for (final s in _scopedSites()) {
      final m = RegExp(r'\[[^\]]+\]').firstMatch(s.name);
      if (m != null) set.add(m.group(0)!);
    }
    // 固定家族 tag 排在动态 [xx] tag 之后（全部 → 动态 → 固定）；
    // 无命中源的固定 tag 隐藏（2026-10-03 用户拍板：点了只会出空态的
    // tag 没有存在价值）
    final tags = set.toList()..sort();
    final scoped = _scopedSites();
    return [
      '全部',
      ...tags,
      ...kSitePickerFixedTags.where(
        (t) => scoped.any((s) => matchSiteFamilyTag(s, t)),
      ),
    ];
  }

  List<T4Site> _filtered(List<T4Site> sites) {
    // 作用域过滤（自定义标签页）置链最前——tag/关键词在其结果内叠加
    var result = widget.filter == null
        ? sites
        : sites.where(widget.filter!).toList();
    final tag = _tag;
    // tag 已不在当前 tag 表（源增删/作用域收窄后残留的旧记忆）→ 视同
    // 「全部」不过滤
    if (tag.isNotEmpty && tag != '全部' && _tags.contains(tag)) {
      result = kSitePickerFixedTags.contains(tag)
          ? result.where((s) => matchSiteFamilyTag(s, tag)).toList()
          : result.where((s) => s.name.contains(tag)).toList();
    }
    if (_keyword.isNotEmpty) {
      final kw = _keyword.toLowerCase();
      result = result
          .where(
            (s) =>
                s.name.toLowerCase().contains(kw) ||
                s.key.toLowerCase().contains(kw),
          )
          .toList();
    }
    return result;
  }

  /// 标题行右侧源数量统计（§2.4）：matched == total 即视为未筛选；
  /// tag 残留旧记忆等「过滤实际无效」的形态自动归入未筛选，避免
  /// 「共 81 个源 · 匹配 81」的怪文案。sites 是 RxList，刷新增删即时联动。
  /// 作用域模式（自定义标签页）total = 命中源总数
  Widget _countText(ColorScheme cs) {
    return Obx(() {
      final scoped = _scopedSites();
      final total = scoped.length;
      final matched = _filtered(scoped).length;
      return Text(
        matched == total ? '共 $total 个源' : '共 $total 个源 · 匹配 $matched',
        style: TextStyle(fontSize: Ds.fsCaption, color: cs.outline),
      );
    });
  }

  /// 全部标签底部面板（容器结构同点播分类面板）：选完关面板并让 chips 行定位。
  /// 背景启用时玻璃化（半透明底 + 毛玻璃），与主弹层一致
  Future<void> _showTagSheet() async {
    final picked = await showAppSheetBox<String>(
      context,
      backgroundColor: AppBackground.sheetColor(
        Theme.of(context).colorScheme.brightness,
      ),
      builder: (context) => AppBackground.glassSheet(
        context,
        SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * 0.5,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 6, 16, 8),
                  child: Text(
                    '全部标签',
                    style: TextStyle(
                      fontSize: Ds.fsHead,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final tag in _tags)
                            PillButton(
                              tag,
                              selected:
                                  _tag == tag || (tag == '全部' && _tag.isEmpty),
                              onTap: () => Navigator.pop(context, tag),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    _selectTag(picked);
    // ctx 来自 _tagKeyOf（State 持有的稳定 key 实例，与 chips 渲染端
    // 同一对象）；mounted 守卫已确保 State 存活，无跨 gap 风险
    final ctx = _tagKeyOf(picked).currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        // ignore: use_build_context_synchronously
        ctx,
        duration: const Duration(milliseconds: 200),
        alignment: 0.3,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final height = MediaQuery.sizeOf(context).height;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: SizedBox(
        height: height * 0.8,
        child: Column(
          children: [
            // 标题行：左侧标题，右侧源数量统计（筛选后追加「· 匹配 M」，
            // docs/ui/SITE-PICKER-UPGRADE-DESIGN.md §2.4）
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: [
                  Text(
                    widget.title,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  // 作用域徽标（自定义标签页换源时的语义提示）
                  if (widget.scopeLabel != null) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        widget.scopeLabel!,
                        style: TextStyle(
                          fontSize: Ds.fsCaption,
                          color: cs.primary,
                        ),
                      ),
                    ),
                  ],
                  const Spacer(),
                  _countText(cs),
                ],
              ),
            ),
            // 搜索框（背景启用时玻璃填充，与搜索页同款胶囊语言）
            Row(
              children: [
                Expanded(
                  child: ClearableTextField(
                    controller: _searchCtrl,
                    onChanged: (v) {
                      _keyword = v.trim();
                      Pref.setSitePickerKeyword(_keyword);
                      setState(() {});
                    },
                    style: const TextStyle(fontSize: Ds.fsTitle),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '搜索源...',
                      hintStyle: TextStyle(
                        fontSize: Ds.fsTitle,
                        color: cs.outline.withValues(alpha: 0.9),
                      ),
                      prefixIcon: const Icon(
                        Icons.search_rounded,
                        size: Ds.ic3,
                      ),
                      prefixIconColor: cs.outline,
                      filled: true,
                      fillColor:
                          AppBackground.glassSurface(cs.brightness) ??
                          cs.surfaceContainerHigh,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(Ds.r3),
                        borderSide: BorderSide.none,
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(Ds.r3),
                        borderSide: BorderSide(
                          color: cs.outline.withValues(alpha: 0.28),
                          width: 0.8,
                        ),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(Ds.r3),
                        borderSide: BorderSide(
                          color: cs.primary.withValues(alpha: 0.55),
                          width: 1.1,
                        ),
                      ),
                    ),
                  ),
                ),
                // 刷新 + 布局盒子两个按钮（刷新在前：先有数据再看形态，
                // docs/ui/SITE-PICKER-UPGRADE-DESIGN.md §2.3；40×40 规格见 §2.5）
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '刷新源列表',
                  onPressed: _refreshing ? null : _doRefresh,
                  constraints: const BoxConstraints(
                    minWidth: 40,
                    minHeight: 40,
                  ),
                  padding: EdgeInsets.zero,
                  icon: RotationTransition(
                    turns: _refreshSpin,
                    child: const Icon(Icons.refresh_rounded, size: 22),
                  ),
                ),
                IconButton(
                  tooltip: '布局',
                  // 固定「格子」隐喻图标，不随当前布局变化（同点播页布局按钮语义）
                  constraints: const BoxConstraints(
                    minWidth: 40,
                    minHeight: 40,
                  ),
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.grid_view_outlined, size: 22),
                  onPressed: _openLayoutPicker,
                ),
              ],
            ),
            const SizedBox(height: 10),
            // tag 过滤：横向 chips + 右侧固定展开按钮（同点播分类栏，全量 tag 走底部面板）
            SizedBox(
              height: Ds.chipRowHeight,
              child: Row(
                children: [
                  Expanded(
                    child: ListView.separated(
                      controller: _tagChipsController,
                      scrollDirection: Axis.horizontal,
                      // 尾部长 tag（如 WEB）默认在构建窗口外：放大缓存窗
                      // 让全量 chip 常驻构建（tag 数有限），选中定位的
                      // key ctx 恒可用（2026-10-17 与 key 缓存配对修）
                      scrollCacheExtent: const ScrollCacheExtent.pixels(4000),
                      itemCount: _tags.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 6),
                      itemBuilder: (context, i) {
                        final tag = _tags[i];
                        final selected =
                            _tag == tag || (tag == '全部' && _tag.isEmpty);
                        // Center：横向 ListView 垂直约束 tight，转松约束按内容高
                        return Center(
                          child: PillButton(
                            tag,
                            key: _tagKeyOf(tag),
                            selected: selected,
                            onTap: () => _selectTag(tag),
                          ),
                        );
                      },
                    ),
                  ),
                  SizedBox(
                    width: 28,
                    child: IconButton(
                      tooltip: '全部标签',
                      iconSize: 15,
                      color: cs.onSurfaceVariant,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      padding: EdgeInsets.zero,
                      icon: const Icon(Icons.expand_more),
                      onPressed: _showTagSheet,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            // 源列表（响应式：站点增删/切换即时刷新）
            Expanded(
              child: Obx(() {
                final all = _scopedSites();
                final sites = _filtered(all);
                if (sites.isEmpty) {
                  // 空态三分：全局源空 → 引导刷新；作用域内空 → 范围文案；
                  // 筛选无结果 → 现状文案
                  if (SiteController.to.sites.isEmpty) {
                    return Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '暂无片源',
                            style: TextStyle(
                              fontSize: Ds.fsBody,
                              color: cs.outline,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '点右上角刷新试试',
                            style: TextStyle(
                              fontSize: Ds.fsCaption,
                              color: cs.outline.withValues(alpha: 0.8),
                            ),
                          ),
                        ],
                      ),
                    );
                  }
                  return Center(
                    child: Text(
                      widget.filter != null ? '该范围暂无源' : '没有匹配的源',
                      style: TextStyle(fontSize: Ds.fsBody, color: cs.outline),
                    ),
                  );
                }
                final currentKey =
                    widget.currentSiteKey ??
                    SiteController.to.current.value?.key;
                return switch (_layout) {
                  'grid' => GridView.builder(
                    controller: _listCtrl,
                    padding: const EdgeInsets.only(top: 4, bottom: 4),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 3,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          childAspectRatio: 0.98,
                        ),
                    itemCount: sites.length,
                    itemBuilder: (context, i) => _gridItem(
                      context,
                      sites[i],
                      currentKey == sites[i].key,
                    ),
                  ),
                  'compact' => GridView.builder(
                    controller: _listCtrl,
                    padding: const EdgeInsets.only(top: 4, bottom: 4),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 4,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          childAspectRatio: 1.1,
                        ),
                    itemCount: sites.length,
                    itemBuilder: (context, i) => _compactItem(
                      context,
                      sites[i],
                      currentKey == sites[i].key,
                    ),
                  ),
                  'icons' => GridView.builder(
                    controller: _listCtrl,
                    padding: const EdgeInsets.only(top: 4, bottom: 4),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 5,
                          mainAxisSpacing: 6,
                          crossAxisSpacing: 6,
                          childAspectRatio: 1.0,
                        ),
                    itemCount: sites.length,
                    itemBuilder: (context, i) => _iconItem(
                      context,
                      sites[i],
                      currentKey == sites[i].key,
                    ),
                  ),
                  _ => ReorderableListView.builder(
                    scrollController: _listCtrl,
                    // 行高固定 48（行高 44 + 分隔 4，与 sitePickerItemStride
                    // 的 list 口径一致，2.1.22）：无 itemExtent 时懒测量 +
                    // 打开即 jumpTo 定位会在该偏移处漏建一行、留空白格
                    itemExtent: 48.0,
                    // 长按拖拽排序（2.1.15）：默认把手不画，行内自绘把手 +
                    // 整行 ReorderableDelayedDragStartListener（parse_manage
                    // 同款）；onReorderItem 的 newIndex 已按移除位预校正
                    buildDefaultDragHandles: false,
                    onReorderItem: _onReorderItem,
                    // 拖起的卡片抬起来（阴影），看得出正在拖
                    proxyDecorator: (child, index, animation) => Material(
                      elevation: 6,
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(12),
                      child: child,
                    ),
                    itemCount: sites.length,
                    itemBuilder: (context, i) {
                      final s = sites[i];
                      final isCurrent = currentKey == s.key;
                      // TV：列表项（DsFocusable 焦点视觉 + OK 换源，二期）
                      return DsFocusable(
                        key: ValueKey(s.key),
                        showBadge: false,
                        borderRadius: 12,
                        onActivate: () => _pick(s),
                        onMenu: () => showSiteActionsSheet(context, s),
                        onLongPressActivate: () =>
                            showSiteActionsSheet(context, s),
                        child: ReorderableDelayedDragStartListener(
                          index: i,
                          child: Material(
                          color: isCurrent
                              ? cs.primary.withValues(alpha: 0.10)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(12),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => _pick(s),
                            // 长按语义留给拖拽排序（2.1.15，parse_manage 同款：
                            // InkWell 挂 onLongPress 会在手势竞技场抢赢、
                            // 拖拽全废）；操作菜单走行尾 ⋯ 按钮，TV 仍走
                            // DsFocusable 的 onMenu/onLongPressActivate
                            child: Container(
                              margin: const EdgeInsets.only(bottom: 4),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(12),
                                border: isCurrent
                                    ? Border.all(color: cs.primary, width: 1.2)
                                    : null,
                              ),
                              height: 44,
                              child: Row(
                                children: [
                                  // 拖拽把手（2.1.15，parse_manage 同款）：
                                  // 按住即拖；长按行内任意处同样拖拽
                                  ReorderableDragStartListener(
                                    index: i,
                                    child: Padding(
                                      padding: const EdgeInsets.only(right: 2),
                                      child: Icon(
                                        Icons.drag_indicator,
                                        size: 18,
                                        color: cs.outline,
                                      ),
                                    ),
                                  ),
                                  SourceIcon(s),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      s.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: Ds.fsTitle,
                                        color: isCurrent
                                            ? cs.primary
                                            : cs.onSurface,
                                        fontWeight: isCurrent
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                      ),
                                    ),
                                  ),
                                  if (isCurrent)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: cs.primary.withValues(
                                          alpha: 0.12,
                                        ),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        '当前使用',
                                        style: TextStyle(
                                          fontSize: Ds.fsCaption,
                                          color: cs.primary,
                                        ),
                                      ),
                                    ),
                                  // 2.1.7：列表布局才有的铅笔（改名）+ ×（删除），
                                  // 行尾小图标；点图标不触发行切换（IconButton
                                  // 自己吃掉手势）。网格/紧凑/纯图标三个分支
                                  // 不画这两个图标。
                                  const SizedBox(width: 4),
                                  SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: IconButton(
                                      tooltip: '改名',
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 28,
                                        minHeight: 28,
                                      ),
                                      iconSize: 20,
                                      icon: const Icon(Icons.edit),
                                      onPressed: () => _renameSite(s),
                                    ),
                                  ),
                                  SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: IconButton(
                                      tooltip: '删除',
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 28,
                                        minHeight: 28,
                                      ),
                                      iconSize: 20,
                                      icon: Icon(
                                        Icons.close,
                                        color: cs.error,
                                      ),
                                      onPressed: () =>
                                          _deleteSite(s, sites, i),
                                    ),
                                  ),
                                  // 更多操作（2.1.15）：长按改拖拽后菜单的入口
                                  SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: IconButton(
                                      tooltip: '更多操作',
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 28,
                                        minHeight: 28,
                                      ),
                                      iconSize: 20,
                                      icon: const Icon(Icons.more_vert),
                                      onPressed: () =>
                                          showSiteActionsSheet(context, s),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        ),
                      );
                    },
                  ),
                };
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _gridItem(BuildContext context, T4Site s, bool isCurrent) {
    final cs = Theme.of(context).colorScheme;
    // TV：网格项（DsFocusable 焦点视觉 + OK 换源）
    return DsFocusable(
      showBadge: false,
      borderRadius: 12,
      onActivate: () => _pick(s),
      onMenu: () => showSiteActionsSheet(context, s),
      onLongPressActivate: () => showSiteActionsSheet(context, s),
      child: Material(
        color: isCurrent ? cs.primary.withValues(alpha: 0.08) : cs.surface,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => _pick(s),
          onLongPress: () => showSiteActionsSheet(context, s),
          child: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: isCurrent
                    ? cs.primary
                    : cs.outline.withValues(alpha: 0.2),
                width: isCurrent ? 1.2 : 1,
              ),
            ),
            child: Stack(
              children: [
                // 图标固定 44×44 且严格居中：SourceIcon 外再包一层同尺寸
                // SizedBox+Center，防不同 logo 源图比例/加载态导致视觉大小不一
                Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: SourceIcon(s, size: 44, radius: 10),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        s.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.2,
                          color: isCurrent ? cs.primary : cs.onSurface,
                          fontWeight: isCurrent
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ],
                  ),
                ),
                if (isCurrent)
                  Positioned(
                    right: 0,
                    top: 0,
                    child: Icon(
                      Icons.check_circle,
                      size: 16,
                      color: cs.primary,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 紧凑 4 列：34 方形圆角小图标 + 单行小字名（当前源描边 + 角标同网格）
  Widget _compactItem(BuildContext context, T4Site s, bool isCurrent) {
    final cs = Theme.of(context).colorScheme;
    // TV：紧凑项（DsFocusable 焦点视觉 + OK 换源）
    return DsFocusable(
      showBadge: false,
      borderRadius: 10,
      onActivate: () => _pick(s),
      onMenu: () => showSiteActionsSheet(context, s),
      onLongPressActivate: () => showSiteActionsSheet(context, s),
      child: Material(
        color: isCurrent ? cs.primary.withValues(alpha: 0.08) : cs.surface,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => _pick(s),
          onLongPress: () => showSiteActionsSheet(context, s),
          child: Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isCurrent
                    ? cs.primary
                    : cs.outline.withValues(alpha: 0.2),
                width: isCurrent ? 1.2 : 1,
              ),
            ),
            child: Stack(
              children: [
                Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 34,
                        height: 34,
                        child: Center(
                          child: SourceIcon(s, size: 34, radius: 8),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        s.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11,
                          height: 1.15,
                          color: isCurrent ? cs.primary : cs.onSurface,
                          fontWeight: isCurrent
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ],
                  ),
                ),
                if (isCurrent)
                  Positioned(
                    right: 0,
                    top: 0,
                    child: Icon(
                      Icons.check_circle,
                      size: 14,
                      color: cs.primary,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 纯图标 5 列：42 圆形图标无文字（最快视觉扫描），长按 Tooltip 显名；
  /// 当前源右上角标
  Widget _iconItem(BuildContext context, T4Site s, bool isCurrent) {
    final cs = Theme.of(context).colorScheme;
    // TV：图标项（DsFocusable 焦点视觉 + OK 换源）
    return DsFocusable(
      showBadge: false,
      borderRadius: 21,
      onActivate: () => _pick(s),
      onMenu: () => showSiteActionsSheet(context, s),
      onLongPressActivate: () => showSiteActionsSheet(context, s),
      child: Tooltip(
        message: s.name,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: () => _pick(s),
            onLongPress: () => showSiteActionsSheet(context, s),
            child: SizedBox(
              width: double.infinity,
              height: double.infinity,
              child: Stack(
                children: [
                  Center(
                    child: isCurrent
                        ? Container(
                            padding: const EdgeInsets.all(2),
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: cs.primary, width: 1.6),
                            ),
                            child: SourceIcon(s, size: 38, radius: 19),
                          )
                        : SourceIcon(s, size: 42, radius: 21),
                  ),
                  if (isCurrent)
                    Positioned(
                      right: 2,
                      top: 2,
                      child: Icon(
                        Icons.check_circle,
                        size: 15,
                        color: cs.primary,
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
}
