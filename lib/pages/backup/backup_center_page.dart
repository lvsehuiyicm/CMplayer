import 'package:ds_player/pages/backup/restore_preview_page.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/shared/route_backdrop.dart';
import 'package:ds_player/services/backup/backup_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

/// 备份中心（docs/infra/BACKUP-RESTORE-DESIGN.md §六屏 B）：
/// 自动快照开关 + 立即备份 + 按 section 勾选的内容清单（含体积）+
/// 内置快照列表（分享/删除/「数据/含本体」标注）+ 落盘路径展示。
/// 样式复用壳子卡片体系（原型只参考布局）。
/// 自动化 id：`backup.auto` / `backup.now` / `backup.section.<id>` /
/// `backup.snapshot.<N>.share|delete` / `backup.file.restore`。
class BackupCenterPage extends StatefulWidget {
  const BackupCenterPage({super.key});

  @override
  State<BackupCenterPage> createState() => _BackupCenterPageState();
}

class _BackupCenterPageState extends State<BackupCenterPage> {
  final _selected = <String>{};
  var _busy = false;
  List<BackupSnapshot> _snapshots = const [];
  List<({String name, String kind, String version, int fileCount,
      int totalBytes})> _fileItems = const [];
  /// 本体树统计完成标记（统计在 isolate 跑，4~6s；未完成前显示「统计中…」
  /// 而不是误显「无已安装的本体」）
  var _fileItemsReady = false;
  String _rootPath = '';

  @override
  void initState() {
    super.initState();
    for (final d in BackupService.sectionDefs) {
      if (d.defaultOn) _selected.add(d.id);
    }
    _refresh();
    UiActions.bindScope('backup', {
      'backup.auto': () => _toggleAuto(!_autoEnabled),
      'backup.now': _doBackup,
      for (final d in BackupService.sectionDefs)
        'backup.section.${d.id}': () => _toggleSection(d.id),
      'backup.file.restore': _restoreFromFile,
    });
  }

  bool get _autoEnabled =>
      GStorage.setting.get(SettingBoxKey.backupAutoEnabled) != false;

  @override
  void dispose() {
    UiActions.unbindOwner('backup');
    UiActions.unbindOwner('backup.snapshots');
    super.dispose();
  }

  Future<void> _refresh() async {
    // 两段式上屏（2026-10-16 性能修订）：快照列表先出（manifest 快路径
    // ~百 ms），本体树统计在 isolate 里慢慢算（14.7k 文件 4~6s，期间显示
    // 「统计中…」）——此前合并等统计完成才 setState，页面 4s 内全是旧值
    _snapshots = await BackupService.listSnapshots();
    _rootPath = (await BackupService.backupRoot()).path;
    _bindSnapshotActions();
    if (mounted) setState(() {});
    _fileItems = await BackupService.scanFileItemsSummary();
    _fileItemsReady = true;
    if (mounted) setState(() {});
  }

  /// 快照列表动态 id（恢复/分享/删除；备份后列表变化重绑）
  void _bindSnapshotActions() {
    UiActions.bindScope('backup.snapshots', {
      for (var i = 0; i < _snapshots.length; i++) ...{
        'backup.snapshot.$i.restore': () => _restoreSnapshot(_snapshots[i]),
        'backup.snapshot.$i.share': () => _share(_snapshots[i]),
        'backup.snapshot.$i.delete': () => _delete(_snapshots[i]),
      },
    });
  }

  Future<void> _toggleAuto(bool v) async {
    GStorage.setting.put(SettingBoxKey.backupAutoEnabled, v);
    if (mounted) setState(() {});
    SmartDialog.showToast(
        v ? '已开启每日自动快照' : '已关闭自动快照（手动备份仍可用）');
  }

  void _toggleSection(String id) {
    if (_selected.contains(id)) {
      _selected.remove(id);
    } else {
      _selected.add(id);
    }
    setState(() {});
  }

  Future<void> _doBackup() async {
    if (_busy) return;
    if (_selected.where((id) => id != 'pluginFiles').isEmpty) {
      SmartDialog.showToast('请至少勾选一类数据');
      return;
    }
    final includeFiles = _selected.contains('pluginFiles');
    // 勾选本体且总体超 200MB → 确认一次（§5.2 体积控制）
    if (includeFiles) {
      final totalBytes =
          _fileItems.fold<int>(0, (a, e) => a + e.totalBytes);
      if (totalBytes > BackupService.maxWithFilesBytes) {
        final ok = await confirmAction(
          context,
          content: '插件与服务本体约 ${_fmtBytes(totalBytes)}，'
              '备份文件较大且写入耗时，继续？',
          confirmText: '继续备份',
        );
        if (!ok) return;
      }
    }
    _busy = true;
    if (mounted) setState(() {});
    SmartDialog.showToast('正在备份…');
    final f = await BackupService.export(
      sectionIds: _selected,
      includeFiles: includeFiles,
    );
    _busy = false;
    if (!mounted) return;
    if (f == null) {
      SmartDialog.showToast('备份失败，详见日志');
      return;
    }
    SmartDialog.showToast('已备份：${p.basename(f.path)}');
    await _refresh();
  }

  Future<void> _share(BackupSnapshot s) async {
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [
            XFile(s.file.path,
                mimeType: 'application/zip', name: p.basename(s.file.path)),
          ],
          title: 'CMplayer 备份',
        ),
      );
    } catch (e) {
      SmartDialog.showToast('分享失败：$e');
    }
  }

  /// 一键恢复本地快照（2026-10-04 用户需求：免「从文件恢复」再选一遍）：
  /// 直达恢复预览页（策略选择 + 覆盖二次确认都在预览页，无破坏性误触）
  Future<void> _restoreSnapshot(BackupSnapshot s) =>
      _restoreSnapshotFile(s.file.path);

  Future<void> _delete(BackupSnapshot s) async {
    final ok = await confirmAction(
      context,
      content: '删除快照 ${p.basename(s.file.path)}？',
    );
    if (!ok) return;
    try {
      s.file.deleteSync();
    } catch (_) {}
    // 本地摘除（2026-10-16 性能修订，用户实锤「删除卡很久」）：删除只改
    // 这一项，不再全量 _refresh（快照列表重解析 + 本体树重扫=秒级重活；
    // 真机实测修复后删除 <10ms）
    if (!mounted) return;
    setState(() {
      _snapshots = [
        for (final x in _snapshots)
          if (!identical(x, s)) x,
      ];
    });
    _bindSnapshotActions();
  }

  /// 从文件恢复（FilePicker 选 zip → 恢复预览页）
  Future<void> _restoreFromFile() async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    final f = res.singleOrNull;
    if (f == null) return;
    await _restoreSnapshotFile(f.xFile.path);
  }

  /// 恢复入口公共尾：进预览页，返回后刷新快照列表（恢复执行会新增
  /// pre_restore 快照）
  Future<void> _restoreSnapshotFile(String path) async {
    await Get.to(() => RouteBackdrop(child: RestorePreviewPage(zipPath: path)));
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final lastAt = GStorage.setting
        .get(SettingBoxKey.backupLastAt)
        ?.toString();
    return Scaffold(
      appBar: AppBar(title: const Text('备份与恢复')),
      body: ListView(
        // 底部垫系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 全仓排查）
        padding: EdgeInsets.fromLTRB(
            12, 12, 12, 12 + MediaQuery.paddingOf(context).bottom),
        children: [
          _autoCard(lastAt),
          const SizedBox(height: 12),
          _contentCard(),
          const SizedBox(height: 12),
          _snapshotCard(),
          const SizedBox(height: 8),
          _pathStrip(),
        ],
      ),
    );
  }

  Widget _autoCard(String? lastAt) {
    return Card(
      child: Column(
        children: [
          SwitchListTile(
            dense: true,
            secondary: const Icon(Icons.schedule, size: 18),
            title: const Text('每日自动快照', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '每天首次启动后静默备份 · 保留最近 5 份 · 插件本体变更时才携带',
              style: TextStyle(fontSize: 11),
            ),
            value: _autoEnabled,
            onChanged: _toggleAuto,
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.folder_outlined, size: 18),
            title: const Text('上次备份', style: TextStyle(fontSize: 13)),
            subtitle: Text(
              lastAt == null
                  ? '尚未备份过'
                  : '${_fmtTime(lastAt)} · ${_snapshots.length} 份快照',
              style: const TextStyle(fontSize: 11),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _busy ? null : _doBackup,
                icon: _busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.backup_outlined, size: 18),
                label: Text(
                    '立即备份（${_selected.length} / ${BackupService.sectionDefs.length} 类已选）'),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _contentCard() {
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: Text('备份内容',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          ),
          for (final d in BackupService.sectionDefs) _sectionTile(d),
        ],
      ),
    );
  }

  Widget _sectionTile(BackupSectionDef d) {
    final on = _selected.contains(d.id);
    String sub;
    if (d.id == 'pluginFiles') {
      if (!_fileItemsReady) {
        sub = '统计中…';
      } else {
        final total = _fileItems.fold<int>(0, (a, e) => a + e.totalBytes);
        final byKind = <String, int>{};
        for (final e in _fileItems) {
          byKind[e.kind] = (byKind[e.kind] ?? 0) + 1;
        }
        final desc = byKind.isEmpty
            ? '无已安装的本体'
            : byKind.entries.map((e) => '${e.value} ${e.key}').join(' + ');
        sub = '$desc · 本体 ${_fmtBytes(total)}';
      }
    } else if (d.id == 'musicLib') {
      sub = '${BackupService.sectionEntryCount(d.id)} 首 · 可重新扫描重建';
    } else {
      sub = '${BackupService.sectionEntryCount(d.id)} 条';
    }
    return CheckboxListTile(
      dense: true,
      value: on,
      onChanged: (_) => _toggleSection(d.id),
      controlAffinity: ListTileControlAffinity.leading,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      title: Row(
        children: [
          Text(d.label, style: const TextStyle(fontSize: 13)),
          if (d.id == 'settings') ...[
            const SizedBox(width: 6),
            _credentialBadge(),
          ],
        ],
      ),
      subtitle: Text(sub, style: const TextStyle(fontSize: 11)),
    );
  }

  Widget _credentialBadge() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: AppColors.warning.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text('含凭据',
          style: TextStyle(fontSize: 10, color: AppColors.warning)),
    );
  }

  Widget _snapshotCard() {
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: Row(
              children: [
                Text('本地快照',
                    style:
                        TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                Spacer(),
                Text('保留 ${BackupService.keepCount} 份',
                    style: TextStyle(fontSize: 11)),
              ],
            ),
          ),
          if (_snapshots.isEmpty)
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('暂无快照，点上方「立即备份」生成第一份',
                  style: TextStyle(fontSize: 11)),
            )
          else
            for (var i = 0; i < _snapshots.length; i++)
              _snapshotTile(_snapshots[i], i),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _restoreFromFile,
                icon: const Icon(Icons.restore, size: 18),
                label: const Text('从文件恢复…'),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _snapshotTile(BackupSnapshot s, int index) {
    return ListTile(
      dense: true,
      leading: const Icon(Icons.description_outlined, size: 18),
      title: Text(
        '${s.createdAt.month}-${s.createdAt.day} '
        '${s.createdAt.hour.toString().padLeft(2, '0')}:${s.createdAt.minute.toString().padLeft(2, '0')}',
        style: const TextStyle(fontSize: 13),
      ),
      subtitle: Text(
        '${_fmtBytes(s.file.lengthSync())}'
        '${s.appVersion.isEmpty ? '' : ' · ${s.appVersion}'}'
        ' · ${s.tagLabel}'
        '${s.withFiles ? ' · 含本体' : ' · 数据'}'
        ' · 点按恢复',
        style: const TextStyle(fontSize: 11),
      ),
      // 点行 = 一键恢复（预览页内含策略选择与覆盖二次确认，误触无破坏性）
      onTap: () => _restoreSnapshot(s),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '恢复此快照',
            icon: Icon(Icons.restore, size: 18, color: AppColors.primary),
            onPressed: () => _restoreSnapshot(s),
          ),
          IconButton(
            tooltip: '分享',
            icon: const Icon(Icons.ios_share, size: 18),
            onPressed: () => _share(s),
          ),
          IconButton(
            tooltip: '删除',
            icon: Icon(Icons.delete_outline,
                size: 18, color: AppColors.danger),
            onPressed: () => _delete(s),
          ),
        ],
      ),
    );
  }

  Widget _pathStrip() {
    final isSdcard = _rootPath.startsWith('/storage/emulated/0');
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.text3.withValues(alpha: 0.2)),
      ),
      child: Text(
        '快照落盘 ${isSdcard ? 'sdcard/cmplayer pro/backup/' : _rootPath}'
        '（文件管理器可直接拷走迁移）· zip 包含站点凭据 / API Key 等'
        '敏感信息，请妥善保管${isSdcard ? '' : '；当前为应用私有目录回落位（未获存储权限）'}',
        style: const TextStyle(fontSize: 11),
      ),
    );
  }

  static String _fmtBytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)}GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)}MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).round()}KB';
    return '${bytes}B';
  }

  static String _fmtTime(String iso) {
    final t = DateTime.tryParse(iso);
    if (t == null) return iso;
    return '${t.month}-${t.day} '
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }
}
