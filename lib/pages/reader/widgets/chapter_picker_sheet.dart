import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 选章下载底部面板（docs/reader/READER-DESIGN.md §八 P2-1）：
/// 全部 / 区间 / 自选 三模式 + 章名搜索，3700 章级 ListView 懒加载。
/// 返回选中章节序号列表（「全部」= 显式全序号列表，非 null）；
/// **null = 用户放弃**（点外部/返回关闭），调用方据此忽略。
Future<List<int>?> showChapterPicker(
  BuildContext context, {
  required List<String> names,

  /// 逐章状态（有则显示已下/失败标记；可缺省）
  List<int> statuses = const [],
}) {
  return showAppSheetBox<List<int>?>(
    context,
    backgroundColor: AppColors.bgSurface,
    builder: (_) => _ChapterPicker(names: names, statuses: statuses),
  );
}

class _ChapterPicker extends StatefulWidget {
  const _ChapterPicker({required this.names, required this.statuses});

  final List<String> names;
  final List<int> statuses;

  @override
  State<_ChapterPicker> createState() => _ChapterPickerState();
}

class _ChapterPickerState extends State<_ChapterPicker> {
  /// 0 全部 / 1 区间 / 2 自选
  int _mode = 0;
  final _startCtrl = TextEditingController(text: '1');
  final _endCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();
  final Set<int> _checked = {};

  List<int> get _filtered {
    final q = _searchCtrl.text.trim();
    if (q.isEmpty) return List.generate(widget.names.length, (i) => i);
    return [
      for (var i = 0; i < widget.names.length; i++)
        if (widget.names[i].contains(q)) i,
    ];
  }

  @override
  void dispose() {
    _startCtrl.dispose();
    _endCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _confirm() {
    switch (_mode) {
      case 0:
        // 全部 = 显式全序号列表（null 保留给「放弃」，与 dismiss 区分）
        Get.back(
            result: List.generate(widget.names.length, (i) => i));
      case 1:
        final total = widget.names.length;
        final start = (int.tryParse(_startCtrl.text.trim()) ?? 1)
            .clamp(1, total);
        final end = (int.tryParse(_endCtrl.text.trim()) ?? total)
            .clamp(start, total);
        Get.back(result: [for (var i = start - 1; i < end; i++) i]);
      default:
        if (_checked.isEmpty) {
          SmartDialog.showToast('先勾选要下载的章节');
          return;
        }
        final picked = _checked.toList()..sort();
        Get.back(result: picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final names = widget.names;
    return SizedBox(
      height: MediaQuery.of(context).size.height * 0.78,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
            child: Row(
              children: [
                const Text('选择下载章节',
                    style:
                        TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                const Spacer(),
                Text('${names.length} 章',
                    style: TextStyle(
                        fontSize: 13,
                        color: AppColors.text2)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 0, label: Text('全部')),
                ButtonSegment(value: 1, label: Text('区间')),
                ButtonSegment(value: 2, label: Text('自选')),
              ],
              selected: {_mode},
              onSelectionChanged: (s) => setState(() => _mode = s.first),
              showSelectedIcon: false,
            ),
          ),
          // 模式区
          if (_mode == 1)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Expanded(
                    child: ClearableTextField(
                      controller: _startCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '起始章（1 起）',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: Text('—'),
                  ),
                  Expanded(
                    child: ClearableTextField(
                      controller: _endCtrl..text = _endCtrl.text.isEmpty
                          ? '${names.length}'
                          : _endCtrl.text,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '结束章',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (_mode == 2) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: ClearableTextField(
                controller: _searchCtrl,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  hintText: '搜索章节名',
                  prefixIcon: Icon(Icons.search, size: 20),
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Row(
                children: [
                  TextButton(
                    onPressed: () => setState(() {
                      _checked
                        ..clear()
                        ..addAll(_filtered);
                    }),
                    child: const Text('全选'),
                  ),
                  TextButton(
                    onPressed: () => setState(_checked.clear),
                    child: const Text('反选清空'),
                  ),
                  const Spacer(),
                  Text('已勾选 ${_checked.length} 章',
                      style:
                          TextStyle(fontSize: 12, color: AppColors.text2)),
                ],
              ),
            ),
          ],
          // 章节列表（全部/区间模式也展示，供浏览确认）
          Expanded(
            child: _mode == 2 ? _checkList() : _browseList(),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _confirm,
                  child: Text(switch (_mode) {
                    0 => '下载全部 ${names.length} 章',
                    1 => '下载区间章节',
                    _ => '下载已选 ${_checked.length} 章',
                  }),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 自选勾选列表
  Widget _checkList() {
    final list = _filtered;
    if (list.isEmpty) {
      return Center(
          child: Text('没有匹配的章节',
              style: TextStyle(fontSize: 13, color: AppColors.text2)));
    }
    return ListView.builder(
      itemExtent: 44,
      itemCount: list.length,
      itemBuilder: (context, i) {
        final idx = list[i];
        final status = idx < widget.statuses.length
            ? widget.statuses[idx]
            : ChapterStatus.pending;
        return CheckboxListTile(
          value: _checked.contains(idx),
          onChanged: (v) => setState(() {
            v == true ? _checked.add(idx) : _checked.remove(idx);
          }),
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(
            widget.names[idx],
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 13,
                color: status == ChapterStatus.done
                    ? AppColors.text2
                    : AppColors.text1),
          ),
          secondary: _statusIcon(status),
        );
      },
    );
  }

  /// 全部/区间浏览列表（当前章进度一览）
  Widget _browseList() {
    return ListView.builder(
      itemExtent: 40,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      itemCount: widget.names.length,
      itemBuilder: (context, i) {
        final status = i < widget.statuses.length
            ? widget.statuses[i]
            : ChapterStatus.pending;
        return Row(
          children: [
            SizedBox(
              width: 44,
              child: Text('${i + 1}',
                  style:
                      TextStyle(fontSize: 12, color: AppColors.text2)),
            ),
            Expanded(
              child: Text(
                widget.names[i],
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 13,
                    color: status == ChapterStatus.done
                        ? AppColors.text2
                        : AppColors.text1),
              ),
            ),
            _statusIcon(status),
          ],
        );
      },
    );
  }

  Widget _statusIcon(int status) => switch (status) {
        ChapterStatus.done => Icon(Icons.check_circle_outline,
            size: 16, color: AppColors.primary),
        ChapterStatus.failed => Icon(Icons.error_outline,
            size: 16, color: AppColors.danger),
        _ => const SizedBox.shrink(),
      };
}
