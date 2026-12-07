import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/site/site_checker.dart'
    show SiteVerdict, typeBadgeOf;
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/site_trash.dart'
    show SiteTrash, TrashEntry, siteCheckSafeKeyOf;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 源回收站页（SOURCE-CHECK-DESIGN §4.4，原型 25 屏⑥）：
/// 列表（名称/类型/删除时间/检测结论徽标/文件缺失标注）+ 每行恢复/彻底删 +
/// 顶部清空（二次确认）+ 30 天自动清理说明。文件即唯一事实源（目录扫描）。
class SiteTrashPage extends StatefulWidget {
  const SiteTrashPage({super.key});

  @override
  State<SiteTrashPage> createState() => _SiteTrashPageState();
}

class _SiteTrashPageState extends State<SiteTrashPage> {
  List<TrashEntry> _entries = const [];
  bool _loading = true;

  /// 多选批量态（2026-10-06 修订：回收站补批量操作——批量恢复/批量彻底删）
  final _selected = <String>{}; // 选中的 trash 文件名集合
  bool get _multiselect => _selected.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final list = await SiteTrash.list();
    if (!mounted) return;
    setState(() {
      _entries = list;
      _loading = false;
      _selected.removeWhere((f) => !list.any((e) => e.file.path == f));
    });
    UiActions.bindScope('trash', {
      'trash.empty': _emptyAll,
      'trash.selectall': _selectAll,
      'trash.clearsel': _clearSelection,
      'trash.bulk.restore': () => _bulkRestore(_selectedFiles()),
      'trash.bulk.purge': () => _bulkPurge(_selectedFiles()),
      for (final e in _entries) ...{
        'trash.restore.${siteCheckSafeKeyOf(e.site.key)}': () => _restore(e),
        'trash.delete.${siteCheckSafeKeyOf(e.site.key)}': () => _purge(e),
        'trash.toggle.${siteCheckSafeKeyOf(e.site.key)}': () =>
            _toggleSelect(e),
      },
    });
  }

  void _toggleSelect(TrashEntry e) => setState(
    () => _selected.contains(e.file.path)
        ? _selected.remove(e.file.path)
        : _selected.add(e.file.path),
  );

  void _selectAll() =>
      setState(() => _selected.addAll(_entries.map((e) => e.file.path)));

  void _clearSelection() => setState(_selected.clear);

  List<TrashEntry> _selectedFiles() => _entries
      .where((e) => _selected.contains(e.file.path))
      .toList(growable: false);

  @override
  void dispose() {
    UiActions.unbindOwner('trash');
    super.dispose();
  }

  /// 恢复（key 冲突提示；本地源文件缺失仍恢复并标注）
  Future<void> _restore(TrashEntry e) async {
    final site = SiteController.to;
    final r = await SiteTrash.restore(
      e.file,
      existsKey: site.siteExists,
      onRestore: (s) {
        site
          ..addSite(s)
          // 接口源回写 profileSites（R1-B 补链：过滤是覆盖式落盘，恢复不
          // 回写则离线重启 _rebuildSites 播种不认 → 丢失）
          ..appendProfileSiteOnRestore(s);
      },
    );
    if (r.error != null) {
      SmartDialog.showToast(r.error!);
      return;
    }
    // R5 恢复×剪枝对齐：恢复即用户明确要这个源，清该 key 的剪枝待删标记
    site.clearPrunedPending(e.site.key);
    Audit.log(
      'site.trash.restore',
      target: e.site.name,
      after: {'key': e.site.key},
    );
    SmartDialog.showToast(
      r.missingFile != null
          ? '已恢复「${e.site.name}」（源文件已缺失，请尽快放回原目录，否则将被自动清理）'
          : '已恢复「${e.site.name}」',
    );
    await _reload();
  }

  /// 彻底删除（本地源连真源文件一并删——二次确认列出路径）
  Future<void> _purge(TrashEntry e) async {
    final src = e.sourceFile;
    var content = '彻底删除「${e.site.name}」？回收站条目将不可恢复。';
    if (src != null) {
      content = '彻底删除「${e.site.name}」？将连同源文件一起删除：\n$src';
    }
    final ok = await confirmAction(context, content: content);
    if (!ok) return;
    final r = await SiteTrash.purge(e.file);
    Audit.log(
      'site.trash.purge',
      target: e.site.name,
      after: {'files': '${r.removed.length}'},
    );
    SmartDialog.showToast(
      r.fileFailed != null
          ? '条目已删除，但源文件删除失败：${r.fileFailed}\n请手动清理该文件'
          : '已彻底删除',
    );
    await _reload();
  }

  /// 清空（不碰本地源真源文件——只放弃恢复凭证）
  Future<void> _emptyAll() async {
    final ok = await confirmAction(
      context,
      content: '清空回收站？全部 ${_entries.length} 条删除记录将不可恢复（本地源文件不删除）。',
    );
    if (!ok) return;
    final n = await SiteTrash.empty();
    Audit.log('site.trash.purge', after: {'count': '$n', 'bulk': 'empty'});
    SmartDialog.showToast('已清空 $n 条');
    await _reload();
  }

  /// 批量恢复：逐条走单条恢复语义（key 冲突跳过并计数提示）
  Future<void> _bulkRestore(List<TrashEntry> list) async {
    if (list.isEmpty) return;
    final site = SiteController.to;
    var ok = 0, skip = 0;
    for (final e in list) {
      final r = await SiteTrash.restore(
        e.file,
        existsKey: site.siteExists,
        onRestore: (s) {
          site
            ..addSite(s)
            ..appendProfileSiteOnRestore(s); // 同 _restore：接口源回写持久层
        },
      );
      if (r.error == null) {
        ok++;
        site.clearPrunedPending(e.site.key); // R5：恢复清剪枝待删标记
      } else {
        skip++;
      }
    }
    Audit.log('site.trash.restore', after: {'count': '$ok', 'skip': '$skip'});
    SmartDialog.showToast('已恢复 $ok 个${skip > 0 ? '，跳过 $skip 个（源已存在）' : ''}');
    _clearSelection();
    await _reload();
  }

  /// 批量彻底删（本地源连真源文件一并删——二次确认列出数量与文件数）
  Future<void> _bulkPurge(List<TrashEntry> list) async {
    if (list.isEmpty) return;
    final withFile = list.where((e) => e.sourceFile != null).length;
    final ok = await confirmAction(
      context,
      content:
          '彻底删除所选 ${list.length} 条？回收站条目将不可恢复'
          '${withFile > 0 ? '，其中 $withFile 个本地源将连同源文件一起删除' : ''}。',
    );
    if (!ok) return;
    final failed = <String>[];
    for (final e in list) {
      final r = await SiteTrash.purge(e.file);
      if (r.fileFailed != null) failed.add(r.fileFailed!);
    }
    Audit.log(
      'site.trash.purge',
      after: {'count': '${list.length}', 'bulk': 'multi'},
    );
    SmartDialog.showToast(
      failed.isEmpty
          ? '已彻底删除 ${list.length} 条'
          : '已彻底删除，${failed.length} 个源文件删除失败：\n${failed.join('\n')}',
    );
    _clearSelection();
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _multiselect ? '回收站 · 已选 ${_selected.length}' : '回收站',
          style: const TextStyle(fontSize: 17),
        ),
        actions: [
          if (_multiselect)
            TextButton(
              onPressed: _clearSelection,
              child: const Text('退出多选', style: TextStyle(fontSize: 12)),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Stack(
              children: [
                ListView(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: AppColors.bgSurface,
                        border: Border.all(color: AppColors.border),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        '删除的源在这里保留 30 天，超期自动清理。本地源的真源文件保留在 spider/ 原目录，恢复时自动校验；彻底删除本地源会连同源文件一起删除（二次确认）。',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text2,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        ActionChip(
                          avatar: Icon(
                            Icons.delete_forever,
                            size: 16,
                            color: AppColors.danger,
                          ),
                          label: Text(
                            '清空回收站',
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.danger,
                            ),
                          ),
                          onPressed: _entries.isEmpty ? null : _emptyAll,
                        ),
                        const SizedBox(width: 8),
                        if (_entries.isNotEmpty)
                          ActionChip(
                            avatar: const Icon(Icons.select_all, size: 16),
                            label: Text(
                              _selected.length == _entries.length
                                  ? '取消全选'
                                  : '全选 (${_entries.length})',
                              style: const TextStyle(fontSize: 12),
                            ),
                            onPressed: _selected.length == _entries.length
                                ? _clearSelection
                                : _selectAll,
                          ),
                        const SizedBox(width: 8),
                        Text(
                          '共 ${_entries.length} 项',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.text3,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (_entries.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 40),
                        child: Center(
                          child: Text(
                            '回收站是空的\n删除的源会出现在这里（30 天内可恢复）',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.text3,
                              height: 1.8,
                            ),
                          ),
                        ),
                      )
                    else
                      for (final e in _entries) _entryCard(e),
                    if (_entries.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Center(
                          child: Text(
                            '恢复时 key 已存在 → 跳过并提示（在线 profile 源刷新后重收录属预期）',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: AppColors.text3,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                if (_multiselect) _bulkBottomBar(),
              ],
            ),
    );
  }

  /// 批量操作底栏（多选态常驻）
  Widget _bulkBottomBar() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        // 底部垫系统导航栏 inset（三大金刚虚拟键机型，同源检测页口径）
        padding: EdgeInsets.fromLTRB(
            12, 10, 12, 12 + MediaQuery.paddingOf(context).bottom),
        decoration: BoxDecoration(
          color: AppColors.bgSurface,
          border: Border(top: BorderSide(color: AppColors.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: FilledButton.tonal(
                onPressed: () => _bulkRestore(_selectedFiles()),
                child: Text(
                  '批量恢复 (${_selected.length})',
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.tonal(
                style: FilledButton.styleFrom(
                  foregroundColor: AppColors.danger,
                  backgroundColor: AppColors.danger.withValues(alpha: 0.10),
                ),
                onPressed: () => _bulkPurge(_selectedFiles()),
                child: Text(
                  '批量彻底删 (${_selected.length})',
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _entryCard(TrashEntry e) {
    final deleted = DateTime.fromMillisecondsSinceEpoch(e.deletedAt);
    final mm = deleted.month.toString().padLeft(2, '0');
    final dd = deleted.day.toString().padLeft(2, '0');
    final hh = deleted.hour.toString().padLeft(2, '0');
    final mi = deleted.minute.toString().padLeft(2, '0');
    final missing = !e.sourceFileExists;
    final sel = _selected.contains(e.file.path);
    // TV：OK 切勾（多选态）/OK 长按进多选，与触摸同交互（二期）
    return DsFocusable(
      showBadge: false,
      borderRadius: 14,
      onActivate: _multiselect ? () => _toggleSelect(e) : null,
      onLongPressActivate: () => _toggleSelect(e),
      child: InkWell(
        // 长按进多选；多选态点卡切换勾选（与检测页列表同交互）
        onLongPress: () => _toggleSelect(e),
        onTap: _multiselect ? () => _toggleSelect(e) : null,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: AppColors.bgSurface,
            border: Border.all(
              color: sel ? AppColors.primary : AppColors.border,
              width: sel ? 1.5 : 1,
            ),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            children: [
              if (_multiselect) ...[
                GestureDetector(
                  onTap: () => _toggleSelect(e),
                  child: Icon(
                    sel ? Icons.check_box : Icons.check_box_outline_blank,
                    size: 20,
                    color: sel ? AppColors.primary : AppColors.text3,
                  ),
                ),
                const SizedBox(width: 9),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            e.site.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        _badge(typeBadgeOf(e.site)),
                        if (e.verdict == SiteVerdict.dead)
                          _badgeC('失效', AppColors.danger),
                        if (missing) _badgeC('文件已缺失', AppColors.warning),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '$mm-$dd $hh:$mi 删除'
                      '${e.from == 'check'
                          ? ' · 来自检测页批量'
                          : e.from == 'profile'
                          ? ' · 接口源'
                          : ' · 手动源'}'
                      '${missing && e.sourceFile != null ? ' · ${e.sourceFile} 已不在' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10.5, color: AppColors.text3),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (!_multiselect) ...[
                TextButton(
                  onPressed: () => _restore(e),
                  child: const Text('恢复', style: TextStyle(fontSize: 12)),
                ),
                TextButton(
                  onPressed: () => _purge(e),
                  child: Text(
                    '彻底删',
                    style: TextStyle(fontSize: 12, color: AppColors.danger),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _badge(String text) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
    decoration: BoxDecoration(
      color: AppColors.primary.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 9,
        fontWeight: FontWeight.w600,
        color: AppColors.primary,
      ),
    ),
  );

  Widget _badgeC(String text, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      text,
      style: TextStyle(fontSize: 9, fontWeight: FontWeight.w600, color: color),
    ),
  );
}
