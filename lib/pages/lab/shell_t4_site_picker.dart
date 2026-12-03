import 'package:ds_player/common/density.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/common/widgets/pill_button.dart';
import 'package:ds_player/common/widgets/source_icon.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
// material_ui fork 的 Theme 是独立 InheritedWidget：flutter/material 的
// Theme.of 拿不到主题会回落 M3 默认紫，主题相关组件必须走 material_ui
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';

/// 壳转 T4 · 源选择器弹层（docs/lab/SHELL-TO-T4-DESIGN.md §5.3）。
///
/// 融合点播换源弹层（site_picker_sheet）的筛选体系 × 自定义标签页多选
/// 弹层（custom_tabs_page _SiteMultiPicker）的多选语义，支撑 999+ 源：
/// - 三层过滤器串联（AND）：关键词（名称+key）→ 引擎 chips → [xx] 标签
/// - 批量行三动作作用域 = **当前过滤结果集**（全选可见 / 反选 / 清空）
/// - 勾选集独立于过滤视图——搜索/筛选切走后已选项不丢（防「看不见也
///   删不掉」）
/// - ListView.builder 惰性构建；搜索词/引擎/标签/勾选集全放 State
///   （键盘 inset 触发的弹层重建不重置，custom_tabs 实锤坑）
/// - web 源可勾（地址重写直出，仅 DsPlayer 系消费端识别）
Future<List<String>?> showShellT4SitePicker(
  BuildContext context, {
  required Set<String> initialSelected,
}) {
  final brightness = Theme.of(context).colorScheme.brightness;
  return showAppSheetBox<List<String>>(
    context,
    backgroundColor: AppBackground.sheetColor(brightness),
    builder: (_) => AppBackground.glassSheet(
      context,
      _ShellT4SitePicker(initialSelected: initialSelected),
    ),
  );
}

/// 引擎短标签（筛选 chips 与行内徽标共用口径）
String shellT4EngOf(T4Site s) {
  if (s.isWeb) return 'Web';
  if (s.isPy) return 'PY';
  if (s.isQjs) return 'JS';
  if (s.isDrpy3) return 'dr3';
  if (s.isJar) return 'JAR';
  if (s.isCms) return 'CMS';
  return 'T4';
}

const _kEngOrder = ['T4', 'JS', 'dr3', 'JAR', 'PY', 'CMS', 'Web'];

class _ShellT4SitePicker extends StatefulWidget {
  const _ShellT4SitePicker({required this.initialSelected});

  final Set<String> initialSelected;

  @override
  State<_ShellT4SitePicker> createState() => _ShellT4SitePickerState();
}

class _ShellT4SitePickerState extends State<_ShellT4SitePicker> {
  String _kw = '';
  String _eng = 'all';
  String _tag = '';
  late final Set<String> _selected = {...widget.initialSelected};
  late final TextEditingController _searchCtrl;

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController();
    UiActions.bindScope('t4pick', {
      't4pick.all': _batchAll,
      't4pick.invert': _batchInvert,
      't4pick.clear': _batchClear,
      't4pick.confirm': _confirm,
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('t4pick');
    _searchCtrl.dispose();
    super.dispose();
  }

  List<T4Site> _filtered(List<T4Site> all) {
    var r = all;
    if (_eng != 'all') r = r.where((s) => shellT4EngOf(s) == _eng).toList();
    if (_tag.isNotEmpty) r = r.where((s) => s.name.contains(_tag)).toList();
    if (_kw.isNotEmpty) {
      final kw = _kw.toLowerCase();
      r = r
          .where((s) =>
              s.name.toLowerCase().contains(kw) ||
              s.key.toLowerCase().contains(kw))
          .toList();
    }
    return r;
  }

  /// 源名中的 [xx] 动态标签（换源弹层同款提取口径）
  List<String> _tags(List<T4Site> all) {
    final set = <String>{};
    for (final s in all) {
      final m = RegExp(r'\[[^\]]+\]').firstMatch(s.name);
      if (m != null) set.add(m.group(0)!);
    }
    return set.toList()..sort();
  }

  void _toggle(T4Site s) => setState(() {
        if (!_selected.remove(s.key)) _selected.add(s.key);
      });

  void _batchAll() => setState(() {
        for (final s in _filtered(SiteController.to.activeSites)) {
          _selected.add(s.key);
        }
      });

  void _batchInvert() => setState(() {
        for (final s in _filtered(SiteController.to.activeSites)) {
          if (!_selected.remove(s.key)) _selected.add(s.key);
        }
      });

  void _batchClear() => setState(_selected.clear);

  void _confirm() => Navigator.of(context).pop(_selected.toList());

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.8,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 标题行 + 计数（筛选后追加匹配数）
            Obx(() {
              final all = SiteController.to.activeSites.toList();
              final matched = _filtered(all).length;
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    const Text(
                      '选择参与转换的源',
                      style:
                          TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                    ),
                    const Spacer(),
                    Text(
                      matched == all.length
                          ? '共 ${all.length} 源'
                          : '共 ${all.length} 源 · 匹配 $matched',
                      style:
                          TextStyle(fontSize: Ds.fsCaption, color: cs.outline),
                    ),
                  ],
                ),
              );
            }),
            // 搜索框（背景启用时玻璃填充，换源弹层同款胶囊语言）
            ClearableTextField(
              controller: _searchCtrl,
              onChanged: (v) => setState(() => _kw = v.trim()),
              style: const TextStyle(fontSize: Ds.fsTitle),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索源名称 / key…',
                hintStyle: TextStyle(
                    fontSize: Ds.fsTitle, color: cs.outline.withValues(alpha: 0.9)),
                prefixIcon: const Icon(Icons.search_rounded, size: Ds.ic3),
                prefixIconColor: cs.outline,
                filled: true,
                fillColor: AppBackground.glassSurface(cs.brightness) ??
                    cs.surfaceContainerHigh,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(Ds.r3),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(Ds.r3),
                  borderSide: BorderSide(
                      color: cs.outline.withValues(alpha: 0.28), width: 0.8),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(Ds.r3),
                  borderSide: BorderSide(
                      color: cs.primary.withValues(alpha: 0.55), width: 1.1),
                ),
              ),
            ),
            const SizedBox(height: 8),
            // 引擎 chips（带计数——「全部 qjs 源导出」是一键动作）
            _chipRow(
              cs,
              [
                ('all', '全部'),
                ...[
                  for (final e in _kEngOrder)
                    (e, '$e ${SiteController.to.activeSites.where((s) => shellT4EngOf(s) == e).length}'),
                ],
              ],
              _eng,
              (v) => setState(() => _eng = v),
            ),
            const SizedBox(height: 4),
            // [xx] 标签 chips（动态提取，换源弹层同款；无标签源不产出）
            Obx(() => _chipRow(
                  cs,
                  [('', '全部标签'), ...[for (final t in _tags(SiteController.to.activeSites.toList())) (t, t)]],
                  _tag,
                  (v) => setState(() => _tag = v),
                )),
            const SizedBox(height: 6),
            // 批量行：作用域 = 当前过滤结果集
            Obx(() {
              final n = _filtered(SiteController.to.activeSites.toList()).length;
              return Row(
                children: [
                  Expanded(
                    child: Text(
                      '批量 · 作用域 = 当前过滤 $n 项',
                      style:
                          TextStyle(fontSize: Ds.fsCaption, color: cs.outline),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  TextButton(
                      onPressed: _batchAll, child: const Text('全选可见')),
                  TextButton(onPressed: _batchInvert, child: const Text('反选')),
                  TextButton(onPressed: _batchClear, child: const Text('清空')),
                ],
              );
            }),
            const SizedBox(height: 4),
            // 源列表（ListView.builder 惰性——999+ 红线；响应式增删联动）
            Expanded(
              child: Obx(() {
                final all = SiteController.to.activeSites.toList();
                final list = _filtered(all);
                if (list.isEmpty) {
                  return Center(
                    child: Text(
                      all.isEmpty ? '暂无可用源' : '没有匹配的源',
                      style:
                          TextStyle(fontSize: Ds.fsBody, color: cs.outline),
                    ),
                  );
                }
                return ListView.separated(
                  itemCount: list.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                  itemBuilder: (context, i) {
                    final s = list[i];
                    final checked = _selected.contains(s.key);
                    final eng = shellT4EngOf(s);
                    return DsFocusBox(
                      onActivate: () => _toggle(s),
                      child: Material(
                        color: checked
                            ? cs.primary.withValues(alpha: 0.08)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(12),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => _toggle(s),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(12),
                              border: checked
                                  ? Border.all(color: cs.primary, width: 1.2)
                                  : null,
                            ),
                            height: 44,
                            child: Row(
                              children: [
                                SourceIcon(s),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    s.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: Ds.fsTitle,
                                      fontWeight: FontWeight.w600,
                                      color: checked ? cs.primary : cs.onSurface,
                                    ),
                                  ),
                                ),
                                _engChip(cs, eng),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                );
              }),
            ),
            const SizedBox(height: 8),
            // 底部确定（已选计数实时联动；弹层内累积、确定才落盘）
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _confirm,
                child: Text('确定（已选 ${_selected.length} 个）'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _chipRow(ColorScheme cs, List<(String, String)> items, String current,
      void Function(String) onPick) {
    return SizedBox(
      height: Ds.chipRowHeight,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: items.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final (val, label) = items[i];
          return Center(
            child: PillButton(
              label,
              selected: current == val,
              onTap: () => onPick(val),
            ),
          );
        },
      ),
    );
  }

  Widget _engChip(ColorScheme cs, String eng) {
    final isWeb = eng == 'Web';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: isWeb
            ? cs.outline.withValues(alpha: 0.10)
            : cs.primary.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        isWeb ? 'Web·仅DsPlayer端' : eng,
        style: TextStyle(
          fontSize: 9.5,
          color: isWeb ? cs.outline : cs.primary,
        ),
      ),
    );
  }
}
