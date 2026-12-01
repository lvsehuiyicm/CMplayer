import 'dart:io' show File;

import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/shared/route_backdrop.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;
import 'package:ds_player/services/backup/backup_restore.dart';
import 'package:ds_player/services/backup/backup_service.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;

/// 恢复预览页（BACKUP-RESTORE-DESIGN §六屏 C → 执行 → 屏 C-vDone/D）：
/// 文件信息卡 + 逐 section 卡（备份/当前条目对比 + 三档策略 segmented）+
/// 含凭据徽标 + 恢复前快照/停服务提示 + 覆盖红警示二次确认；执行后切结果
/// 视图（逐 section 计数 + 插件还原卡 + APK 类引导 + 固定提示）。
/// 自动化 id：`backup.restore.execute` / `backup.restore.section.<id>` /
/// `backup.restore.policy.<id>` / `backup.restore.done`。
class RestorePreviewPage extends StatefulWidget {
  const RestorePreviewPage({super.key, required this.zipPath});
  final String zipPath;
  @override
  State<RestorePreviewPage> createState() => _RestorePreviewPageState();
}

enum _Phase { preview, running, done }

class _RestorePreviewPageState extends State<RestorePreviewPage> {
  _Phase _phase = _Phase.preview;
  String? _error;
  RestorePreview? _preview;
  RestoreResult? _result;
  final _selected = <String>{};
  final _policies = <String, RestorePolicy>{};
  var _progressLabel = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final pv = BackupRestore.loadPreview(File(widget.zipPath));
      _preview = pv;
      for (final id in pv.backupCounts.keys) {
        _selected.add(id);
        _policies[id] = RestorePolicy.merge;
      }
      if (pv.hasFiles) {
        _selected.add('pluginFiles');
        _policies['pluginFiles'] = RestorePolicy.merge;
      }
      _bindActions();
    } on RestoreReject catch (e) {
      _error = e.message;
    } catch (e) {
      _error = '解析失败：$e';
    }
    if (mounted) setState(() {});
  }

  void _bindActions() {
    UiActions.bindScope('backup.restore', {
      'backup.restore.execute': _start,
      'backup.restore.autostart': _autoStartServices,
      for (final id in _selected) ...{
        'backup.restore.section.$id': () => _toggle(id),
        'backup.restore.policy.$id': () => _cyclePolicy(id),
      },
      'backup.restore.done': () => Get.back<void>(),
    });
  }

  void _toggle(String id) {
    if (_selected.contains(id)) {
      _selected.remove(id);
    } else {
      _selected.add(id);
    }
    setState(() {});
  }

  void _cyclePolicy(String id) {
    final cur = _policies[id] ?? RestorePolicy.merge;
    _policies[id] = switch (cur) {
      RestorePolicy.merge => RestorePolicy.fillOnly,
      RestorePolicy.fillOnly => RestorePolicy.overwrite,
      RestorePolicy.overwrite => RestorePolicy.merge,
    };
    setState(() {});
  }

  Future<void> _start() async {
    final pv = _preview;
    if (pv == null || _phase != _Phase.preview) return;
    if (_selected.where((id) => id != 'pluginFiles').isEmpty) {
      SmartDialog.showToast('请至少勾选一类数据');
      return;
    }
    // 覆盖档二次确认（红警示）
    final overwriteIds = [
      for (final e in _policies.entries)
        if (e.value == RestorePolicy.overwrite && _selected.contains(e.key))
          e.key,
    ];
    if (overwriteIds.isNotEmpty) {
      final names = [
        for (final id in overwriteIds)
          BackupService.sectionDefOf(id)?.label ?? id,
      ].join('、');
      final ok = await confirmAction(
        context,
        content: '「覆盖」将先清空当前的$names再导入备份内容，'
            '当前多出的条目将丢失。确定继续？',
        confirmText: '覆盖恢复',
      );
      if (!ok) return;
    }
    setState(() {
      _phase = _Phase.running;
      _progressLabel = '正在恢复…';
    });
    final result = await BackupRestore.execute(
      preview: pv,
      selected: _selected,
      policies: _policies,
      restoreFiles: _selected.contains('pluginFiles'),
    );
    if (!mounted) return;
    setState(() {
      _result = result;
      _phase = _Phase.done;
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('backup.restore');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _phase != _Phase.running,
      child: Scaffold(
        appBar: AppBar(title: Text(_phase == _Phase.done ? '恢复结果' : '恢复预览')),
        body: _phase == _Phase.done
            ? _doneView()
            : _previewView(context),
      ),
    );
  }

  Widget _previewView(BuildContext context) {
    if (_error != null) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    Icon(Icons.error_outline, color: AppColors.danger, size: 20),
                    const SizedBox(width: 8),
                    const Text('无法恢复',
                        style: TextStyle(
                            fontSize: 14, fontWeight: FontWeight.w600)),
                  ]),
                  const SizedBox(height: 6),
                  Text(_error!,
                      style: const TextStyle(fontSize: 12)),
                ],
              ),
            ),
          ),
        ],
      );
    }
    final pv = _preview;
    if (pv == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final size = File(widget.zipPath).lengthSync();
    return ListView(
      // 底部垫系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 变体排查）
      padding: EdgeInsets.fromLTRB(
          12, 12, 12, 12 + MediaQuery.paddingOf(context).bottom),
      children: [
        _fileCard(pv, size),
        const SizedBox(height: 8),
        _sectionsCard(pv),
        if (_anyOverwrite) _overwriteWarn(),
        const SizedBox(height: 8),
        _infoStrip(
          'import 类插件与服务本体已随备份携带（binary / so 载体 / '
          '服务本体 server 树）；APK 类插件按安装记录引导从市场重装。',
        ),
        _infoStrip(
          '执行前自动保存「恢复前快照」并停止运行中的服务——恢复错了可从'
          '快照列表回到恢复前状态。',
        ),
        if (pv.unknownSectionCount > 0)
          _infoStrip('备份中有 ${pv.unknownSectionCount} 个未知类目已忽略'
              '（来自更新版本的 app）'),
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: _phase == _Phase.running ? null : _start,
            icon: _phase == _Phase.running
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.restore, size: 18),
            label: Text(
                _phase == _Phase.running ? _progressLabel : '开始恢复'),
          ),
        ),
      ],
    );
  }

  Widget _fileCard(RestorePreview pv, int size) {
    final created = pv.createdAt;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(p.basename(widget.zipPath),
                style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFeatures: [FontFeature.tabularFigures()])),
            const SizedBox(height: 4),
            Text(
              '${created != null ? '${created.year}-${_two(created.month)}-${_two(created.day)} '
                  '${_two(created.hour)}:${_two(created.minute)} · ' : ''}'
              '${pv.appVersion.isEmpty ? '未知版本' : pv.appVersion} · '
              '${pv.platform} · ${_fmtBytes(size)} · ${pv.backupCounts.length} 类',
              style: const TextStyle(fontSize: 11),
            ),
            const SizedBox(height: 4),
            Text(
              pv.abiMismatch ? '⚠ 来源平台（${pv.platform}）与当前不一致，binary/so 类插件可能无法运行' : '✓ 解压校验通过（schema v${pv.schema}）',
              style: TextStyle(
                fontSize: 11,
                color: pv.abiMismatch
                    ? AppColors.warning
                    : AppColors.success,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionsCard(RestorePreview pv) {
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: Text('恢复内容',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          ),
          for (final def in BackupService.sectionDefs)
            if (pv.backupCounts.containsKey(def.id) || def.id == 'pluginFiles')
              _sectionTile(pv, def),
        ],
      ),
    );
  }

  Widget _sectionTile(RestorePreview pv, BackupSectionDef def) {
    final on = _selected.contains(def.id);
    final isFiles = def.id == 'pluginFiles';
    if (isFiles && !pv.hasFiles) return const SizedBox.shrink();
    final backupN = pv.backupCounts[def.id] ?? 0;
    final currentN = isFiles ? 0 : BackupRestore.currentCount(def.id);
    final policy = _policies[def.id] ?? RestorePolicy.merge;
    String sub;
    if (isFiles) {
      final items = pv.pluginItems;
      final total = items.fold<int>(0, (a, e) => a + e.bytes);
      sub = '${items.length} 个本体 · ${_fmtBytes(total)}（'
          '${items.where((x) => x.kind == 'binary').length} binary + '
          '${items.where((x) => x.kind == 'so').length} so + '
          '${items.where((x) => x.kind == 'service').length} 服务）';
    } else {
      sub = '备份 $backupN 条 / 当前 $currentN 条';
    }
    return Column(
      children: [
        CheckboxListTile(
          dense: true,
          value: on,
          onChanged: (_) => _toggle(def.id),
          controlAffinity: ListTileControlAffinity.leading,
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          title: Row(
            children: [
              Text(def.label, style: const TextStyle(fontSize: 13)),
              if (def.id == 'settings') ...[
                const SizedBox(width: 6),
                _badge('含凭据', AppColors.warning),
              ],
            ],
          ),
          subtitle: Text(sub, style: const TextStyle(fontSize: 11)),
        ),
        if (on)
          Padding(
            padding: const EdgeInsets.only(right: 16, bottom: 4),
            child: Align(
              alignment: Alignment.centerRight,
              child: _policySeg(def.id, policy),
            ),
          ),
      ],
    );
  }

  Widget _policySeg(String id, RestorePolicy cur) {
    String label(RestorePolicy p) => switch (p) {
          RestorePolicy.merge => '合并',
          RestorePolicy.fillOnly => '仅补缺',
          RestorePolicy.overwrite => '覆盖',
        };
    return SegmentedButton<RestorePolicy>(
      showSelectedIcon: false,
      style: (cur == RestorePolicy.overwrite)
          ? ButtonStyle(
              foregroundColor: WidgetStatePropertyAll(AppColors.danger),
              side: WidgetStatePropertyAll(
                  BorderSide(color: AppColors.danger.withValues(alpha: 0.5))),
            )
          : null,
      segments: [
        for (final pp in RestorePolicy.values)
          ButtonSegment(value: pp, label: Text(label(pp))),
      ],
      selected: {cur},
      onSelectionChanged: (s) => setState(() => _policies[id] = s.first),
    );
  }

  bool get _anyOverwrite => _policies.entries.any((e) =>
      e.value == RestorePolicy.overwrite && _selected.contains(e.key));

  Widget _overwriteWarn() {
    final ids = [
      for (final e in _policies.entries)
        if (e.value == RestorePolicy.overwrite && _selected.contains(e.key))
          e.key,
    ];
    final names = [
      for (final id in ids) BackupService.sectionDefOf(id)?.label ?? id,
    ].join('、');
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.danger.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.danger.withValues(alpha: 0.3)),
      ),
      child: Text(
        '「覆盖」将先清空当前的$names再导入备份内容，当前多出的条目将丢失。',
        style: TextStyle(fontSize: 11, color: AppColors.danger),
      ),
    );
  }

  // ===== 结果视图（屏 C-vDone / 屏 D）=====

  Widget _doneView() {
    final r = _result;
    if (r == null) return const SizedBox.shrink();
    final okCount = r.sections.where((s) => s.failed == 0).length;
    return ListView(
      // 底部垫系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 变体排查）
      padding: EdgeInsets.fromLTRB(
          12, 12, 12, 12 + MediaQuery.paddingOf(context).bottom),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              children: [
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    color: AppColors.success.withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child:
                      Icon(Icons.check, color: AppColors.success, size: 30),
                ),
                const SizedBox(height: 8),
                Text(
                  okCount == r.sections.length ? '恢复完成' : '恢复完成（部分失败）',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 3),
                Text(
                  '导入 ${r.importedTotal} 项 · '
                  '插件/服务还原 ${r.plugins.where((x) => x.restored).length} 个 · '
                  '耗时 ${(r.elapsed.inMilliseconds / 1000).toStringAsFixed(1)} 秒',
                  style: const TextStyle(fontSize: 11),
                ),
                if (r.preRestoreTaken)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: _badge('恢复前快照已保存，可反悔', AppColors.success),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Card(
          child: Column(
            children: [
              for (final s in r.sections)
                ListTile(
                  dense: true,
                  leading: Icon(
                    s.failed > 0 ? Icons.warning_amber : Icons.check_circle,
                    size: 18,
                    color:
                        s.failed > 0 ? AppColors.warning : AppColors.success,
                  ),
                  title: Text(
                      BackupService.sectionDefOf(s.id)?.label ?? s.id,
                      style: const TextStyle(fontSize: 13)),
                  subtitle: Text(
                    s.omitted
                        ? '备份内无此类目'
                        : '导入 ${s.imported} · 跳过 ${s.skipped}'
                          '${s.failed > 0 ? ' · 失败 ${s.failed}' : ''}',
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
            ],
          ),
        ),
        if (r.plugins.isNotEmpty) ...[
          const SizedBox(height: 8),
          _pluginResultCard(r),
        ],
        // A4：还原前置 stopAll 后服务全停——备份含服务配置时显式提示 +
        // 手动拉起（不自动拉起，用户可控）
        if (_preview?.hasServicesBackup ?? false) ...[
          const SizedBox(height: 8),
          _servicesStoppedCard(),
        ],
        const SizedBox(height: 8),
        _infoStrip(
          'APK 类插件（py / mpv / qjs 等系统安装包）不随备份携带——恢复的是'
          '安装记录与开关，如设备上缺失请到插件中心重新安装。',
          action: TextButton(
            onPressed: () => Get.toNamed(Routes.plugins),
            child: const Text('去插件中心'),
          ),
        ),
        _infoStrip('部分外观设置重启后完全生效；服务若引用绝对路径，'
            '请到插件中心 → 服务核对探活状态。'),
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton(
            onPressed: () => Get.back<void>(),
            child: const Text('完成'),
          ),
        ),
      ],
    );
  }

  /// A4：服务停止提示卡（备份含服务配置时显示）+ 手动拉起自启
  Widget _servicesStoppedCard() {
    final n = _preview?.servicesBackupCount ?? 0;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.power_settings_new,
                    size: 16, color: AppColors.warning),
                const SizedBox(width: 6),
                const Text('服务已全部停止',
                    style:
                        TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '恢复前运行中的服务已被停止（备份含 $n 个服务配置）。配置了自启动的服务可一键拉起。',
              style: const TextStyle(fontSize: 11),
            ),
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: _autoStartServices,
              child: const Text('启动自启服务', style: TextStyle(fontSize: 12.5)),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _autoStartServices() async {
    try {
      await ServiceManager.autoStartAll();
      if (!mounted) return;
      SmartDialog.showToast('已触发自启服务，可到插件中心 → 服务查看状态');
    } catch (e) {
      // 失败不阻塞结果页（服务卡有 lastError 失败态可看）
      if (!mounted) return;
      SmartDialog.showToast('自启失败：$e');
    }
  }

  Widget _pluginResultCard(RestoreResult r) {
    final restored = r.plugins.where((x) => x.restored).toList();
    final notRestored = r.plugins.where((x) => !x.restored).toList();
    final warns = restored.where((x) => x.warn).toList();
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: Row(
              children: [
                const Text('插件与服务还原',
                    style:
                        TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                const Spacer(),
                _badge(restored.isEmpty ? '未还原' : '本体已还原',
                    restored.isEmpty ? AppColors.text3 : AppColors.success),
              ],
            ),
          ),
          for (final x in restored)
            ListTile(
              dense: true,
              leading: Icon(
                x.warn ? Icons.warning_amber : Icons.check_circle,
                size: 18,
                color: x.warn ? AppColors.warning : AppColors.success,
              ),
              title: Text('${x.name}（${x.kind}）',
                  style: const TextStyle(fontSize: 13)),
              subtitle: Text(
                x.missingEntries
                    ? '已还原但与备份清单对账缺件（zip 条目不全）'
                    : x.abiMismatch
                        ? '已还原；来源平台与当前不一致，可能无法运行'
                        : '已还原并重打可执行位',
                style: const TextStyle(fontSize: 11),
              ),
            ),
          for (final x in notRestored)
            ListTile(
              dense: true,
              leading: const Icon(Icons.info_outline, size: 18),
              title: Text('${x.name}（${x.kind}）',
                  style: const TextStyle(fontSize: 13)),
              subtitle: const Text('本次未勾选恢复本体',
                  style: TextStyle(fontSize: 11)),
            ),
          if (warns.isEmpty && restored.isNotEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('目录扫到即恢复已装态，无需重装重导',
                  style: TextStyle(fontSize: 11)),
            ),
        ],
      ),
    );
  }

  Widget _badge(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(text, style: TextStyle(fontSize: 10, color: color)),
    );
  }

  Widget _infoStrip(String text, {Widget? action}) {
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.text3.withValues(alpha: 0.2)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child:
                Text(text, style: const TextStyle(fontSize: 11)),
          ),
          ?action,
        ],
      ),
    );
  }

  static String _two(int n) => n.toString().padLeft(2, '0');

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
}

/// 入口：恢复预览页（PyIncomingService「用 DsPlayer 打开」zip /
/// 备份中心「从文件恢复」共用）
Future<void> showRestorePreview(String zipPath) async {
  await Get.to(() => RouteBackdrop(child: RestorePreviewPage(zipPath: zipPath)));
}
