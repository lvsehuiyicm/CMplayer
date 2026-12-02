import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/pages/workspace/workspace_controller.dart';
import 'package:ds_player/pages/workspace/widgets/console_panel.dart';
import 'package:ds_player/pages/workspace/widgets/editor_host.dart';
import 'package:ds_player/pages/workspace/widgets/file_tree.dart';
import 'package:ds_player/pages/workspace/widgets/runtime_sheet.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/workspace/workspace_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 编程调试 IDE 单页（docs/plugin/PLAYGROUND-DESIGN.md §六）：
/// 竖屏（<600dp）= 覆盖式文件抽屉 + 顶栏（← ☰ 运行时 ▾ ⋮ ▶），
/// 编辑区恒吃满屏宽；大屏 = 固定侧栏分栏（可折叠）+ 控制台右栏。
/// 系统返回键分层（PopScope）：抽屉开着 → 收抽屉；dirty Tab → 确认；
/// 否则直接返回。
///
/// 结构纪律（CLAUDE.md 悬浮件几何坑）：Stack 的 Positioned 一律作为
/// Stack 直接子级，显隐动画在 Positioned **内部**做（AnimatedOpacity /
/// AnimatedPositioned），绝不把 Obx 插在 Stack 与 Positioned 之间。
class WorkspacePage extends StatefulWidget {
  const WorkspacePage({super.key});

  @override
  State<WorkspacePage> createState() => _WorkspacePageState();
}

class _WorkspacePageState extends State<WorkspacePage> {
  final WorkspaceController ctr = WorkspaceController();
  final FocusNode _editorFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    ctr.init();
  }

  void _bindUi() {
    // 每 build 幂等覆盖（仓惯例）：绑定恒指向当前活实例——放 initState
    // 会滞留旧闭包（tv34 实锤同 file_tree）
    UiActions.bindScope('workspace', {
      'workspace.back': _popPage,
      'workspace.drawer.toggle': ctr.drawerOpen.toggle,
      'workspace.tab.close': () {
        final r = ctr.activeTabRel;
        if (r != null) ctr.closeTabWithConfirm(r, context);
      },
      'editor.save': ctr.saveActive,
      'editor.run': _runFromUi,
      'editor.stop': ctr.stop,
      'editor.runtime.pick': () => showRuntimeSheet(context, ctr),
      'editor.console.toggle': () {
        final s = ctr.consoleState.value;
        ctr.consoleState.value = (s + 1) % 3;
      },
      'editor.console.clear': ctr.consoleClear,
      'editor.console.copy': ctr.consoleCopy,
      'editor.console.export': ctr.consoleExport,
      'editor.export': ctr.consoleExport,
      'editor.term.run': ctr.execTerminal,
      'editor.term.focus': ctr.termFocus.requestFocus,
      'editor.mode.out': () => ctr.termMode.value = false,
      'editor.mode.term': ctr.showTerminal,
    });
    // 运行时档位 id：js 组 editor.runtime.auto|qjs|node；
    // py 组 editor.runtime.py.auto|cha|bin（双引擎 2026-10-04）
    UiActions.bindScope('workspace.rt', {
      'editor.runtime.auto': () => ctr.setRuntimeJs('auto'),
      'editor.runtime.qjs': () => ctr.setRuntimeJs('qjs'),
      'editor.runtime.node': () => ctr.setRuntimeJs('node'),
      'editor.runtime.php': () {
        SmartDialog.showToast('php 恒自动判定，无需选择');
      },
      'editor.runtime.py': () {
        SmartDialog.showToast('请选择 py.auto / py.cha / py.bin');
      },
      'editor.runtime.py.auto': () => ctr.setRuntimePy('auto'),
      'editor.runtime.py.cha': () => ctr.setRuntimePy('cha'),
      'editor.runtime.py.bin': () => ctr.setRuntimePy('bin'),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('workspace');
    UiActions.unbindOwner('workspace.rt');
    _editorFocus.dispose();
    super.dispose();
  }

  void _runFromUi() {
    // 运行钮可点：先收键盘 → 自动保存（run 内）→ 执行
    FocusScope.of(context).unfocus();
    ctr.run();
  }

  void _popPage() => Get.back<void>();

  /// 系统返回分层：抽屉 → 收抽屉；dirty Tab → 确认；否则直接返回
  Future<bool> _onWillPop() async {
    if (ctr.drawerOpen.value) {
      ctr.drawerOpen.value = false;
      return false;
    }
    final dirty = ctr.tabs.where((t) => t.dirty).toList();
    if (dirty.isEmpty) {
      ctr.popping.value = true; // 摘除抽屉树，防转场中半开残影闪现
      return true;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('未保存的修改'),
        content: Text(
          '${dirty.length} 个文件有未保存修改（${dirty.map((t) => t.rel.split('/').last).join('、')}）',
          style: const TextStyle(fontSize: 13.5, height: 1.5),
        ),
        actions: [
          dialogActionRow([
            TextButton(
                onPressed: () => Get.back<bool>(result: null),
                child: const Text('取消')),
            TextButton(
                onPressed: () => Get.back<bool>(result: false),
                child: const Text('丢弃并退出')),
            FilledButton(
                onPressed: () => Get.back<bool>(result: true),
                child: const Text('保存并退出')),
          ]),
        ],
      ),
    );
    if (ok == null) return false; // 取消：留在页面
    ctr.popping.value = true;
    if (ok) {
      for (final t in dirty) {
        await ctr.saveTab(t);
      }
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    _bindUi();
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final allow = await _onWillPop();
        if (allow && context.mounted) Navigator.of(context).pop();
      },
      child: Scaffold(
        backgroundColor: AppColors.bgSurface,
        body: SafeArea(
          bottom: false,
          child: LayoutBuilder(builder: (context, cons) {
            final wide = cons.maxWidth >= 600;
            return wide ? _buildLandscape() : _buildPortrait(cons);
          }),
        ),
      ),
    );
  }

  // ============ 竖屏：顶栏 + Tab + 编辑 + 控制台 + overlay 抽屉 ============

  Widget _buildPortrait(BoxConstraints cons) {
    // 键盘弹出时控制台自动收起（§六·二）：Scaffold resize 后 body 高度
    // 变小触发本 builder 重跑，判定随之更新
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final drawerW = (cons.maxWidth * 0.78).clamp(260.0, 340.0);
    return Stack(
      children: [
        Column(
          children: [
            _topbar(portrait: true),
            _tabBar(),
            Expanded(child: _editorArea()),
            _portraitConsole(cons, keyboardOpen),
          ],
        ),
        // scrim：Positioned 是 Stack 直接子级，显隐动画在内部
        Positioned.fill(
          child: IgnorePointer(
            ignoring: true,
            child: Obx(() {
              final open = ctr.drawerOpen.value;
              return IgnorePointer(
                ignoring: !open,
                child: AnimatedOpacity(
                  opacity: open ? 1 : 0,
                  duration: const Duration(milliseconds: 180),
                  child: GestureDetector(
                    onTap: () => ctr.drawerOpen.value = false,
                    child: Container(color: Colors.black38),
                  ),
                ),
              );
            }),
          ),
        ),
        // 抽屉：AnimatedPositioned 在 Stack 直接子级（滑入滑出零控制器）
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: drawerW,
          child: Obx(() {
            if (ctr.popping.value) return const SizedBox.shrink();
            final open = ctr.drawerOpen.value;
            return AnimatedSlide(
              offset: open ? Offset.zero : const Offset(-1.08, 0),
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              child: Material(
                color: Theme.of(context).colorScheme.surface,
                elevation: 8,
                child: FileDrawer(
                  ctr: ctr,
                  onPickFile: (rel) {
                    ctr.openFile(rel);
                    ctr.drawerOpen.value = false;
                  },
                ),
              ),
            );
          }),
        ),
      ],
    );
  }

  Widget _portraitConsole(BoxConstraints cons, bool keyboardOpen) {
    return Obx(() {
      final s = ctr.consoleState.value;
      if (s == 0) {
        // 收起态：40px 状态条（点击展开）；底部垫安全区 inset（同输入行，
        // 防手势条遮挡状态文字）
        final safeBottom = MediaQuery.paddingOf(context).bottom;
        return GestureDetector(
          onTap: () => ctr.consoleState.value = 1,
          child: Container(
            height: 40 + safeBottom,
            color: const Color(0xFF1E1E28),
            padding: EdgeInsets.fromLTRB(13, 0, 13, safeBottom),
            child: Row(
              children: [
                const Text('▸ 控制台',
                    style: TextStyle(
                        fontSize: 11,
                        color: Color(0xFF8F8FA3),
                        fontWeight: FontWeight.w600)),
                const Spacer(),
                Flexible(
                  child: Obx(() => Text(
                        ctr.runStatus.value ?? '待运行',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          color: ctr.runOk.value == null
                              ? const Color(0xFF8F8FA3)
                              : (ctr.runOk.value!
                                  ? const Color(0xFF5BD68A)
                                  : const Color(0xFFFF7B72)),
                        ),
                      )),
                ),
              ],
            ),
          ),
        );
      }
      final fullH = s == 2;
      // 键盘自动收起仅输出 tab：终端 tab 打字时控制台必须留在屏上
      if (keyboardOpen && !fullH && !ctr.termMode.value) {
        return const SizedBox.shrink();
      }
      return SizedBox(
        height: fullH ? cons.maxHeight * 0.82 : cons.maxHeight * 0.42,
        child: ConsolePanel(ctr: ctr),
      );
    });
  }

  // ============ 横屏/大屏：固定侧栏 + 编辑左 + 控制台右 ============

  Widget _buildLandscape() {
    return Column(
      children: [
        _topbar(portrait: false),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 侧栏（可折叠）：AnimatedContainer 直接作 Row 子级
              Obx(() {
                final collapsed = ctr.drawerOpen.value; // 横屏复用为折叠标志
                return AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  width: collapsed ? 0 : 200,
                  child: ClipRect(
                    child: collapsed
                        ? const SizedBox.shrink()
                        : DecoratedBox(
                            decoration: BoxDecoration(
                              color: Theme.of(context)
                                  .colorScheme
                                  .surfaceContainerLow,
                              border: Border(
                                right: BorderSide(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .outlineVariant),
                              ),
                            ),
                            child: FileDrawer(
                              ctr: ctr,
                              onPickFile: ctr.openFile,
                            ),
                          ),
                  ),
                );
              }),
              // 编辑区
              Expanded(
                child: Column(
                  children: [
                    _tabBar(),
                    Expanded(child: _editorArea()),
                  ],
                ),
              ),
              // 控制台右栏
              Obx(() {
                final collapsed = ctr.drawerOpen.value;
                return SizedBox(
                  width: collapsed ? 280 : 300,
                  child: ConsolePanel(ctr: ctr),
                );
              }),
            ],
          ),
        ),
      ],
    );
  }

  // ============ 共用块 ============

  Widget _topbar({required bool portrait}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 8, 4),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back, size: 20),
            onPressed: _popPage,
          ),
          if (portrait)
            IconButton(
              icon: const Icon(Icons.menu, size: 20),
              onPressed: ctr.drawerOpen.toggle,
            )
          else
            // 横屏折叠钮（« 收侧栏）
            Obx(() => IconButton(
                  icon: Icon(
                      ctr.drawerOpen.value
                          ? Icons.chevron_right
                          : Icons.chevron_left,
                      size: 20),
                  onPressed: ctr.drawerOpen.toggle,
                )),
          const SizedBox(width: 2),
          // 运行时 chip
          Obx(() => InkWell(
                onTap: () => showRuntimeSheet(context, ctr),
                borderRadius: BorderRadius.circular(999),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: cs.outlineVariant),
                    color: cs.surface,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.bolt, size: 13, color: cs.primary),
                      const SizedBox(width: 4),
                      Text(_runtimeChipText(),
                          style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurface,
                              fontWeight: FontWeight.w600)),
                      Icon(Icons.arrow_drop_down,
                          size: 15, color: cs.onSurfaceVariant),
                    ],
                  ),
                ),
              )),
          const Spacer(),
          // ⋮ 更多
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, size: 20),
            onSelected: (v) async {
              switch (v) {
                case 'save':
                  await ctr.saveActive();
                case 'font':
                  await _fontDialog();
                case 'clear':
                  ctr.consoleClear();
                case 'export':
                  await ctr.consoleExport();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'save', child: Text('保存')),
              PopupMenuItem(value: 'font', child: Text('字号')),
              PopupMenuItem(value: 'clear', child: Text('清空日志')),
              PopupMenuItem(value: 'export', child: Text('导出日志')),
            ],
          ),
          const SizedBox(width: 4),
          // 运行 / 停止
          Obx(() => InkWell(
                onTap: ctr.running.value ? ctr.stop : _runFromUi,
                borderRadius: BorderRadius.circular(999),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    color: ctr.running.value ? cs.surface : cs.primary,
                    border: ctr.running.value
                        ? Border.all(color: AppColors.danger, width: 1.4)
                        : null,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        ctr.running.value ? Icons.stop : Icons.play_arrow,
                        size: 15,
                        color: ctr.running.value
                            ? AppColors.danger
                            : Colors.white,
                      ),
                      const SizedBox(width: 4),
                      Text(ctr.running.value ? '停止' : '运行',
                          style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: ctr.running.value
                                  ? AppColors.danger
                                  : Colors.white)),
                    ],
                  ),
                ),
              )),
        ],
      ),
    );
  }

  String _runtimeChipText() {
    final rel = ctr.activeTabRel;
    final lang = rel
        ?.split('/')
        .last
        .split('.')
        .last
        .toLowerCase();
    if (lang == 'php') return '⚡ PHP';
    if (lang == 'py') {
      return '⚡ ${switch (ctr.runtimePy.value) {
        'cha' => 'Python 引擎',
        'bin' => 'Python 3.12',
        _ => 'Python 自动',
      }}';
    }
    return '⚡ ${switch (ctr.runtimeJs.value) {
      'qjs' => 'QuickJS',
      'node' => 'Node.js',
      _ => '自动',
    }}';
  }

  Widget _tabBar() {
    final cs = Theme.of(context).colorScheme;
    return Obx(() {
      if (ctr.tabs.isEmpty) return const SizedBox.shrink();
      // Tab 语义 id 随 tabs 内容刷新（覆盖式绑定）
      UiActions.bindScope('workspace.tabs', {
        for (var i = 0; i < ctr.tabs.length && i < 8; i++)
          'workspace.tab.$i': () => ctr.activeRel.value = ctr.tabs[i].rel,
      });
      return Container(
        height: 34,
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: cs.outlineVariant),
            bottom: BorderSide(color: cs.outlineVariant),
          ),
        ),
        child: ListView(
          scrollDirection: Axis.horizontal,
          children: [
            for (var i = 0; i < ctr.tabs.length; i++)
              _tab(ctr.tabs[i], ctr.tabs[i].rel == ctr.activeRel.value),
          ],
        ),
      );
    });
  }

  Widget _tab(WorkspaceTabState tab, bool active) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: () => ctr.activeRel.value = tab.rel,
      child: Container(
        padding: const EdgeInsets.only(left: 11, right: 4),
        decoration: BoxDecoration(
          color: active ? cs.surface : null,
          border: Border(
            right: BorderSide(color: cs.outlineVariant),
            top: BorderSide(
                width: 2, color: active ? cs.primary : Colors.transparent),
          ),
        ),
        child: Row(
          children: [
            Text(
              '${tab.rel.split('/').last}${tab.dirty ? ' •' : ''}',
              style: TextStyle(
                  fontSize: 11.5,
                  fontFamily: 'monospace',
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  color: active ? cs.onSurface : cs.onSurfaceVariant),
            ),
            InkWell(
              onTap: () => ctr.closeTabWithConfirm(tab.rel, context),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(Icons.close, size: 12, color: cs.outline),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _editorArea() {
    return Obx(() {
      final tab = ctr.activeTab;
      if (tab == null) {
        final cs = Theme.of(context).colorScheme;
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.code_outlined, size: 44, color: cs.outline),
              const SizedBox(height: 12),
              Text(
                ctr.seeded.value ? '从 ☰ 打开文件开始' : '正在准备工作区…',
                style: TextStyle(fontSize: 13, color: cs.outline),
              ),
            ],
          ),
        );
      }
      return EditorHost(
        controller: tab.controller,
        onChanged: () {},
        fontSize: ctr.fontSize.value,
        lang: WorkspaceService.langOf(tab.rel.split('/').last),
        wordWrap: false,
        focusNode: _editorFocus,
      );
    });
  }

  Future<void> _fontDialog() async {
    await showAppSheet<void>(
      context,
      title: '编辑器字号',
      heightFactor: 0.4,
      child: Obx(() => Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('${ctr.fontSize.value.toStringAsFixed(0)} sp',
                    style: TextStyle(
                        fontSize: ctr.fontSize.value,
                        fontFamily: 'monospace')),
                // Slider 依赖 Material 祖先（tick/ink 渲染）：fork 弹层内
                // lookup 异常（同 runtime_sheet），局部补透明基底
                Material(
                  type: MaterialType.transparency,
                  child: Slider(
                    value: ctr.fontSize.value,
                    min: 10,
                    max: 16,
                    divisions: 6,
                    onChanged: ctr.setFontSize,
                  ),
                ),
              ],
            ),
          )),
    );
  }
}
