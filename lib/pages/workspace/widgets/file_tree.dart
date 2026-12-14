import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/workspace/workspace_controller.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/workspace/workspace_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 工作区目录树 + CRUD（docs/plugin/PLAYGROUND-DESIGN.md §六·一）：
/// 嵌套目录（目录先、名称升序）、折叠、选中行 ⋮ CRUD 菜单、
/// 新建文件/文件夹/刷新头。竖屏套 overlay 抽屉壳（[FileDrawer] 直接
/// 放进 AnimatedPositioned），横屏直接嵌侧栏——树组件共用。
class FileDrawer extends StatefulWidget {
  const FileDrawer({
    super.key,
    required this.ctr,
    required this.onPickFile,
  });

  final WorkspaceController ctr;

  /// 点文件回调（页面层：开 Tab + 自动收抽屉）
  final void Function(String rel) onPickFile;

  @override
  State<FileDrawer> createState() => _FileDrawerState();
}

class _FileDrawerState extends State<FileDrawer> {
  /// 折叠目录集（会话内状态）
  final Set<String> _collapsed = {};

  WorkspaceController get ctr => widget.ctr;

  @override
  void dispose() {
    UiActions.unbindOwner('workspace.tree');
    super.dispose();
  }

  /// 树中递归查找节点（UiActions rename/delete 用）
  WorkspaceNode? _findNode(String? rel) {
    if (rel == null) return null;
    WorkspaceNode? walk(List<WorkspaceNode> ns) {
      for (final n in ns) {
        if (n.rel == rel) return n;
        final r = walk(n.children);
        if (r != null) return r;
      }
      return null;
    }

    return walk(ctr.tree);
  }

  /// 收集全部文件节点（`workspace.open.<rel>` id 注册用）
  List<WorkspaceNode> _collectFiles(List<WorkspaceNode> ns) {
    final out = <WorkspaceNode>[];
    void walk(List<WorkspaceNode> list) {
      for (final n in list) {
        if (!n.dir) out.add(n);
        walk(n.children);
      }
    }

    walk(ns);
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 树级语义 id（CRUD 作用于树中当前选中项，§六·五）。**绑定放 build
    // 幂等覆盖**（仓惯例）：放 initState 会滞留旧实例——State 重建后
    // UiActions 命中旧闭包读写旧 controller（tv34 实锤：initState 绑定的
    // newfile 读到 null selectedRel，而 build 闭包路径一切正常）
    UiActions.bindScope('workspace.tree', {
      'workspace.tree.refresh': () => ctr.refreshTree(),
      'workspace.newfile': () =>
          _newFileDialog(context, workspaceTargetDirOf(ctr.selectedRel.value)),
      'workspace.newfolder': () =>
          _newDirDialog(context, workspaceTargetDirOf(ctr.selectedRel.value)),
      'workspace.rename': () {
        final n = _findNode(ctr.selectedRel.value);
        if (n != null) _renameDialog(context, n);
      },
      'workspace.delete': () {
        final n = _findNode(ctr.selectedRel.value);
        if (n != null) _deleteConfirm(context, n);
      },
    });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 「工作区」头：新建文件/新建文件夹/刷新
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 6, 8),
          child: Row(
            children: [
              Expanded(
                child: Text('工作区',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface)),
              ),
              _headIcon(Icons.note_add_outlined, '新建文件', () {
                _newFileDialog(context, _targetDirOf());
              }),
              _headIcon(Icons.create_new_folder_outlined, '新建文件夹', () {
                _newDirDialog(context, _targetDirOf());
              }),
              _headIcon(Icons.refresh, '刷新', () async {
                await ctr.refreshTree();
                SmartDialog.showToast('已刷新');
              }),
            ],
          ),
        ),
        Divider(height: 1, color: cs.outlineVariant),
        Expanded(
          child: Obx(() {
            if (ctr.tree.isEmpty) {
              return Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    const SizedBox(height: 32),
                    Icon(Icons.folder_open_outlined,
                        size: 40, color: cs.outline),
                    const SizedBox(height: 10),
                    Text(
                      ctr.seeded.value
                          ? '工作区为空\n用上方 ＋ 创建第一个文件'
                          : (ctr.seedReason.value ?? '正在准备工作区…'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontSize: 12, color: cs.outline, height: 1.6),
                    ),
                  ],
                ),
              );
            }
            // 文件打开语义 id（tree 刷新即覆盖式重绑；自动化铁律——
            // 树行点击不碰坐标，`tap workspace.open.<rel>` 直达）
            UiActions.bindScope('workspace.open', {
              for (final f in _collectFiles(ctr.tree))
                'workspace.open.${f.rel}': () {
                  // 与树行 onTap 同款两步：选中（CRUD 作用对象）+ 打开
                  ctr.selectedRel.value = f.rel;
                  widget.onPickFile(f.rel);
                },
            });
            return ListView(
              padding: const EdgeInsets.only(top: 4, bottom: 14),
              children: [
                for (final n in ctr.tree) ..._nodeRows(context, n, 0),
              ],
            );
          }),
        ),
        Divider(height: 1, color: cs.outlineVariant),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
          child: Text(
            '工作目录 /sdcard/cmplayer pro/workspace\n点文件打开并自动收起抽屉',
            style: TextStyle(fontSize: 10.5, color: cs.outline, height: 1.6),
          ),
        ),
      ],
    );
  }

  Widget _headIcon(IconData icon, String tooltip, VoidCallback onTap) {
    return IconButton(
      icon: Icon(icon, size: 18),
      tooltip: tooltip,
      onPressed: onTap,
    );
  }

  // ============ 树渲染（递归）============

  List<Widget> _nodeRows(BuildContext context, WorkspaceNode n, int depth) {
    final cs = Theme.of(context).colorScheme;
    final selected = ctr.selectedRel.value == n.rel;
    final isCollapsed = _collapsed.contains(n.rel);
    final lang = WorkspaceService.langOf(n.name);
    final pad = 8.0 + depth * 14;
    return [
      InkWell(
        onTap: () {
          ctr.selectedRel.value = n.rel;
          if (!n.dir) widget.onPickFile(n.rel);
        },
        child: Container(
          color: selected ? cs.primary.withValues(alpha: .10) : null,
          padding: EdgeInsets.fromLTRB(pad, 7, 6, 7),
          child: Row(
            children: [
              SizedBox(
                width: 12,
                child: _chevron(n, isCollapsed, cs),
              ),
              const SizedBox(width: 4),
              _icon(lang, n.dir, isCollapsed, cs),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  n.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 11.5,
                      fontFamily: 'monospace',
                      color: cs.onSurface),
                ),
              ),
              if (selected)
                InkWell(
                  onTap: () => _showCrudMenu(context, n),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(Icons.more_vert,
                        size: 15, color: cs.onSurfaceVariant),
                  ),
                ),
            ],
          ),
        ),
      ),
      if (n.dir && !isCollapsed)
        for (final c in n.children) ..._nodeRows(context, c, depth + 1),
    ];
  }

  Widget? _chevron(WorkspaceNode n, bool isCollapsed, ColorScheme cs) {
    if (!n.dir) return null;
    return Icon(
        isCollapsed
            ? Icons.keyboard_arrow_right
            : Icons.keyboard_arrow_down,
        size: 13,
        color: cs.outline);
  }

  Widget _icon(String? lang, bool dir, bool isCollapsed, ColorScheme cs) {
    if (dir) {
      return Icon(
          isCollapsed ? Icons.folder_outlined : Icons.folder_open_outlined,
          size: 15,
          color: cs.onSurfaceVariant);
    }
    const colors = {
      'js': Color(0xFFB7791F),
      'php': Color(0xFF6B5CC4),
      'py': Color(0xFF2E7DA8),
    };
    const labels = {'js': 'JS', 'php': 'PHP', 'py': 'PY'};
    return Container(
      width: 17,
      height: 17,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(4),
        color: colors[lang] ?? cs.outline,
      ),
      child: Text(labels[lang] ?? '?',
          style: const TextStyle(
              fontSize: 6.5, fontWeight: FontWeight.w700, color: Colors.white)),
    );
  }

  // ============ CRUD ============

  /// CRUD 作用目录（头按钮用）：见顶层 [workspaceTargetDirOf]
  String _targetDirOf() => workspaceTargetDirOf(ctr.selectedRel.value);

  void _showCrudMenu(BuildContext context, WorkspaceNode n) {
    ctr.selectedRel.value = n.rel;
    showAppSheetBox<void>(
      context,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(n.rel,
                    style: TextStyle(
                        fontSize: 11,
                        fontFamily: 'monospace',
                        color: Theme.of(sheetCtx).colorScheme.outline)),
              ),
            ),
            if (n.dir) ...[
              _CrudRow(
                  icon: Icons.note_add_outlined,
                  label: '在此新建文件',
                  onTap: () => _newFileDialog(context, n.rel)),
              _CrudRow(
                  icon: Icons.create_new_folder_outlined,
                  label: '在此新建文件夹',
                  onTap: () => _newDirDialog(context, n.rel)),
            ],
            _CrudRow(
                icon: Icons.edit_outlined,
                label: '重命名',
                onTap: () => _renameDialog(context, n)),
            _CrudRow(
                icon: Icons.delete_outline,
                label: '删除',
                danger: true,
                onTap: () => _deleteConfirm(context, n)),
          ],
        ),
      ),
    );
  }

  Future<void> _newFileDialog(BuildContext context, String dir) async {
    final name = await _textInputDialog(context,
        title: '新建文件',
        hint: dir.isEmpty ? 'my_script.js' : '$dir/my_script.js',
        helper: '后缀限 .js / .php / .py，决定运行时');
    if (name == null || name.trim().isEmpty) return;
    await ctr.createFileAt(dir, name.trim());
  }

  Future<void> _newDirDialog(BuildContext context, String dir) async {
    final name = await _textInputDialog(context,
        title: '新建文件夹', hint: 'nested', helper: '可嵌套（a/b 形式）');
    if (name == null || name.trim().isEmpty) return;
    await ctr.createDirAt(dir, name.trim());
  }

  Future<void> _renameDialog(BuildContext context, WorkspaceNode n) async {
    final name = await _textInputDialog(context,
        title: '重命名',
        hint: n.name,
        helper: '同目录内改名',
        initial: n.name);
    if (name == null || name.trim().isEmpty || name.trim() == n.name) return;
    await ctr.renameNode(n.rel, name.trim());
  }

  Future<void> _deleteConfirm(BuildContext context, WorkspaceNode n) async {
    final cs = Theme.of(context).colorScheme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('删除'),
        content: Text(
          n.dir ? '删除文件夹「${n.name}」及其全部内容？' : '删除「${n.name}」？',
          style: TextStyle(fontSize: 13.5, color: cs.onSurface, height: 1.5),
        ),
        actions: [
          TextButton(
              onPressed: () => Get.back<bool>(result: false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Get.back<bool>(result: true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok == true) await ctr.deleteNode(n.rel);
  }

  Future<String?> _textInputDialog(
    BuildContext context, {
    required String title,
    required String hint,
    required String helper,
    String? initial,
  }) {
    final ctrl = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 15)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
          decoration: InputDecoration(
            hintText: hint,
            helperText: helper,
            helperStyle: TextStyle(
                fontSize: 10.5, color: Theme.of(dlgCtx).colorScheme.outline),
            isDense: true,
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Get.back<String>(result: null),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Get.back<String>(result: ctrl.text),
              child: const Text('确定')),
        ],
      ),
    );
  }
}

class _CrudRow extends StatelessWidget {
  const _CrudRow({
    required this.icon,
    required this.label,
    required this.onTap,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        child: Row(
          children: [
            Icon(icon, size: 18, color: danger ? AppColors.danger : cs.primary),
            const SizedBox(width: 12),
            Text(label,
                style: TextStyle(
                    fontSize: 13.5,
                    color: danger ? AppColors.danger : cs.onSurface)),
          ],
        ),
      ),
    );
  }
}


/// CRUD 作用目录（纯函数，单测覆盖）：选中项是目录 → 其下；是文件 →
/// 其所在目录；未选/空 → 根。
String workspaceTargetDirOf(String? sel) {
  if (sel == null || sel.isEmpty) return '';
  if (WorkspaceService.langOf(sel.split('/').last) != null) {
    final segs = sel.split('/')..removeLast();
    return segs.join('/');
  }
  return sel;
}
