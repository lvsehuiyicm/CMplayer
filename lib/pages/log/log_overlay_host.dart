import 'dart:async' show Timer, unawaited;
import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/plugin/mpv_kernel/utils/fullscreen.dart'
    show systemBarHidden;
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_exporter.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/log/log_record.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/log/log_window.dart';
import 'package:ds_player/pages/log/log_window_controller.dart';

/// 悬浮层宿主（docs/infra/LOGGER-DESIGN.md §4.4）：挂在 main.dart `_builder` 的
/// MediaQuery 覆盖**之内**（uiScale/textScaler 生效后），与页面共享同一
/// MediaQuery。开关关闭时直接返回 child（零布局成本、无定时器）。
///
/// ⚠️ 绝不能吞页面事件（§5.5 首条）：Stack 内页面本身 + 按钮与窗口各自
/// Positioned，只在自己 Rect 内命中——禁止全屏 GestureDetector/不透明容器。
class LogOverlayHost extends StatelessWidget {
  const LogOverlayHost({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // 双条件显隐：用户开关 + 全屏遮挡场景（画中画时 suppressed，
    // 悬浮日志按钮不出现）
    return ListenableBuilder(
      listenable:
          Listenable.merge([LogSettings.enabled, LogSettings.suppressed]),
      builder: (_, _) {
        if (!LogSettings.enabled.value || LogSettings.suppressed.value) {
          return child;
        }
        return _LogOverlay(child: child);
      },
    );
  }
}

class _LogOverlay extends StatefulWidget {
  const _LogOverlay({required this.child});

  final Widget child;

  @override
  State<_LogOverlay> createState() => _LogOverlayState();
}

/// 悬浮层内置弹层（宿主 Stack 顶层渲染）：SmartDialog 层在日志窗之下
/// （FlutterSmartDialog.init 把自己包在 _builder 的 child 里，层级低于
/// LogOverlayHost），菜单类弹层放 SmartDialog 会被窗口盖住且无法 toggle
/// （2026-09-10 用户实测），全部改为宿主内状态化弹层。
enum LogSheet { none, more, tag, export, row, fabMenu, modeConfirm }

class _LogOverlayState extends State<_LogOverlay> {
  final LogWindowController _win = LogWindowController();
  bool _winOpen = false;
  LogSheet _sheet = LogSheet.none;

  /// 行菜单目标记录（长按上报）
  LogRecord? _menuRow;

  /// 操作反馈（顶部浮动条，2 秒自动清除）——不用 SmartDialog toast：
  /// 其显示位置在屏幕中下，贴底窗口打开时会被盖住（2026-09-10 用户实测）
  String? _feedback;
  Timer? _feedbackTimer;

  void _showFeedback(String message) {
    setState(() => _feedback = message);
    _feedbackTimer?.cancel();
    _feedbackTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _feedback = null);
    });
  }

  /// 沉浸式全屏时窗口曾展开 → 退出全屏恢复（§4.7）
  bool _fsRestoreWin = false;

  @override
  void initState() {
    super.initState();
    systemBarHidden.addListener(_onSystemBar);
    LogSettings.backHandler = _handleBack;
    // 常驻 owner 不 unbind（§3.6）；每个 action 自愈：窗口未开先开再执行
    UiActions.bindScope('logger', {
      'log.fab': _toggleWin,
      'log.win.close': () => _winOpen ? _closeWin() : null,
      'log.fab.menu': _showFabMenu, // 按钮长按快捷菜单（id 直触发，禁坐标）
      'log.menu.more': () => _openWinAndToggle(LogSheet.more),
      'log.menu.tag': () => _openWinAndToggle(LogSheet.tag),
      'log.menu.export': () {
        _closeWin();
        _toggleSheet(LogSheet.export);
      },
      'log.mode': _requestModeSwitch,
      'log.mode.confirm.ok': _doSwitchMode,
      'log.mode.confirm.cancel': _closeSheet,
      'log.clear': () {
        if (!mounted) return;
        _openWin();
        LogBus.instance.clear();
        Audit.log('log.clear', after: {'op': 'clear'});
      },
      'log.export': () {
        if (!mounted) return;
        // 统一走宿主导出面板（SmartDialog 旧面板是双面板乱源，见下）
        _closeWin();
        _toggleSheet(LogSheet.export);
      },
      'log.pause': () {
        LogBus.instance.collectPaused = !LogBus.instance.collectPaused;
        SmartDialog.showToast(
            LogBus.instance.collectPaused ? '已暂停采集' : '已恢复采集');
      },
      for (final lv in LogLevel.values)
        'log.level.${lv.name}': () {
          _openWin();
          _win.toggleLevel(lv.mask,
              on: _win.levelMask & lv.mask == 0);
        },
      'log.level.we': () {
        _openWin();
        _win.onlyWarnError();
      },
      'log.preset.mini': () => _applyPreset(LogWinPreset.mini),
      'log.preset.half': () => _applyPreset(LogWinPreset.half),
      'log.preset.large': () => _applyPreset(LogWinPreset.large),
      'log.preset.full': () => _applyPreset(LogWinPreset.full),
      'log.opacity.0': () => _winSet((c) => c.setOpacityIdx(0)),
      'log.opacity.1': () => _winSet((c) => c.setOpacityIdx(1)),
      'log.opacity.2': () => _winSet((c) => c.setOpacityIdx(2)),
      'log.font.0': () => _winSet((c) => c.setFontIdx(0)),
      'log.font.1': () => _winSet((c) => c.setFontIdx(1)),
      'log.font.2': () => _winSet((c) => c.setFontIdx(2)),
      'log.buffer.0': () => _winSet((c) => c.setBufferIdx(0)),
      'log.buffer.1': () => _winSet((c) => c.setBufferIdx(1)),
      'log.buffer.2': () => _winSet((c) => c.setBufferIdx(2)),
      'log.buffer.3': () => _winSet((c) => c.setBufferIdx(3)),
      'log.shutdown': () {
        // ⋮「关闭悬浮日志」语义：按钮窗口全消、采集停止
        _closeWin();
        LogSettings.setEnabled(false);
      },
      'log.dumpwin': () {
        // 筛选状态转储（真机排障用，logcat [DSDEBUG]）
        debugPrint('[DSDEBUG] logwin: mask=${_win.levelMask} '
            'tag=${_win.tagFilter} kw="${_win.keyword}" '
            'trace=${_win.traceFilter} following=${_win.following} '
            'preset=${_win.preset.name} stored=${Pref.logWinPreset} '
            'rect=${Pref.logWinRect} '
            'snapshot0=${LogBus.instance.snapshot().isEmpty}');
      },
    });
  }

  @override
  void dispose() {
    _feedbackTimer?.cancel();
    systemBarHidden.removeListener(_onSystemBar);
    // 条件清理：enabled/suppressed 切换会先建新 State 再 dispose 旧的，
    // 无条件置 null 会把新实例刚注册的 handler 抹掉
    if (LogSettings.backHandler == _handleBack) {
      LogSettings.backHandler = null;
    }
    _win.dispose();
    super.dispose();
  }

  /// 返回键接管：弹层 → 窗口逐层收起；都关着不消费（走页面正常返回）
  bool _handleBack() {
    if (!mounted) return false;
    if (_sheet != LogSheet.none) {
      _closeSheet();
      return true;
    }
    if (_winOpen) {
      _closeWin();
      return true;
    }
    return false;
  }

  void _onSystemBar() {
    // 横屏界面模式系统栏常驻隐藏，本信号不再表示全屏（同音乐挂件实锤）
    final hidden = systemBarHidden.value && !isLandscapeUiForm;
    if (hidden) {
      // 全屏：已展开的日志窗自动收起（避免遮挡视频）；按钮降透明缩小
      if (_winOpen) {
        _fsRestoreWin = true;
        _winOpen = false;
      }
    } else if (_fsRestoreWin) {
      _fsRestoreWin = false;
      _winOpen = true;
    }
    if (mounted) setState(() {});
  }

  /// 菜单项级 UiActions 通用执行器：开窗 → 执行 controller 操作 → 重建
  void _winSet(void Function(LogWindowController c) fn) {
    if (!mounted) return;
    _openWin();
    fn(_win);
    setState(() {});
  }

  void _openWinAndToggle(LogSheet sheet) {
    if (!mounted) return;
    _openWin();
    _toggleSheet(sheet);
  }

  void _applyPreset(LogWinPreset p) {
    if (!mounted) return;
    _openWin();
    _win
      ..applyPreset(p, _screen, _pad)
      ..persist(_screen);
  }

  void _openWin() {
    LogBus.instance.clearUnread();
    if (!_winOpen) {
      _winOpen = true;
      setState(() {});
    }
  }

  void _closeWin() {
    _closeSheet();
    if (_winOpen) {
      _winOpen = false;
      setState(() {});
    }
  }

  void _toggleWin() => _winOpen ? _closeWin() : _openWin();

  /// 切换专业/精简模式入口（二次确认防误触，2026-09-13 用户要求）：仅
  /// 「精简 → 专业」需要确认（误触会把常驻的精简面板换成专业全形态），
  /// 专业 → 精简是收敛方向直接切。弹层走宿主 Stack 状态化——SmartDialog
  /// /showDialog 在悬浮层环境被日志窗盖住（2026-09-10 实锤），不可用
  void _requestModeSwitch() {
    if (!mounted) return;
    if (_win.mode == LogWinMode.simple) {
      _toggleSheet(LogSheet.modeConfirm);
    } else {
      _doSwitchMode();
    }
  }

  /// 确认后的实际切换（确认按钮/UiActions log.mode.confirm.ok 共用）
  void _doSwitchMode() {
    if (!mounted) return;
    _closeSheet();
    _win.switchMode(_screen, _pad);
    setState(() {});
  }

  /// 弹层 toggle（用户拍板：开着就关、关着就开，不允许无限叠加）
  void _toggleSheet(LogSheet sheet) {
    setState(() => _sheet = _sheet == sheet ? LogSheet.none : sheet);
  }

  void _closeSheet() {
    if (_sheet != LogSheet.none) setState(() => _sheet = LogSheet.none);
  }

  @override
  Widget build(BuildContext context) {
    _pad = MediaQuery.paddingOf(context);
    // LayoutBuilder 取真实布局约束供日志窗几何用（fab/窗口同口径；
    // LayoutBuilder 在 Stack 外层，不影响 Positioned 的 ParentData 链）
    return LayoutBuilder(
      builder: (context, cons) {
        _screen = cons.biggest;
        return Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        if (!_winOpen)
          Positioned.fill(
            child: _LogFab(
              onOpen: _openWin,
              onOpenMini: _openMini,
              onMenu: _showFabMenu,
            ),
          ),
        if (_winOpen)
          LogWindow(
            controller: _win,
            screen: _screen,
            pad: _pad,
            onClose: _closeWin,
            onShutdown: () {
              _closeWin();
              LogSettings.setEnabled(false); // 按钮与窗口一并消失、采集停止
            },
            onShowMore: () => _toggleSheet(LogSheet.more),
            onShowTagSheet: () => _toggleSheet(LogSheet.tag),
            onShowExport: () {
              _closeWin(); // 导出操作不需要看日志窗：先关窗，导出弹层与完成 toast 不被挡
              _toggleSheet(LogSheet.export);
            },
            onRequestHide: _closeWin,
            onRowMenu: _showRowMenu,
            onShowCompactFilter: () => _toggleSheet(LogSheet.more),
            onSwitchModeRequest: _requestModeSwitch,
          ),
        // 弹层：宿主 Stack 顶层——天然在日志窗之上（z 序正确），状态化
        // toggle 不叠加；遮罩点击关闭（模态语义，仅弹层打开时存在）
        if (_sheet != LogSheet.none) ...[
          Positioned.fill(
            child: GestureDetector(
              onTap: _closeSheet,
              behavior: HitTestBehavior.opaque,
              child: ColoredBox(
                color: AppColors.text1.withValues(alpha: 0.30),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Material(
              color: AppColors.bgSurface,
              shape: RoundedRectangleBorder(
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(18)),
                side: BorderSide(color: AppColors.border, width: 1),
              ),
              child: SafeArea(
                top: false,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 560),
                  child: SingleChildScrollView(
                    child: _buildSheetBody(_sheet),
                  ),
                ),
              ),
            ),
          ),
          if (_feedback != null)
            Positioned.fill(
              child: IgnorePointer(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: EdgeInsets.only(
                        top: MediaQuery.paddingOf(context).top + 12),
                    child: Material(
                      color: AppColors.text1.withValues(alpha: 0.85),
                      borderRadius: BorderRadius.circular(20),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.check_circle_rounded,
                                size: 16, color: AppColors.bgSurface),
                            const SizedBox(width: 6),
                            Text(_feedback!,
                                style: TextStyle(
                                    fontSize: 12,
                                    color: AppColors.bgSurface)),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
        ],
    );
      },
    );
  }

  void _openMini() {
    _win
      ..applyPreset(LogWinPreset.mini, _screen, _pad)
      ..persist(_screen);
    _openWin();
  }

  /// 悬浮按钮长按快捷菜单（fab onMenu 回调 + UiActions log.fab.menu 共用）
  /// 悬浮按钮长按快捷菜单（fab onMenu 回调 + UiActions log.fab.menu 共用）
  void _showFabMenu() => _toggleSheet(LogSheet.fabMenu);

  /// 行长按菜单：记录目标行并打开 sheet（内容见 _buildSheetBody 的 row 分支）
  void _showRowMenu(LogRecord record) {
    setState(() {
      _menuRow = record;
      _sheet = _sheet == LogSheet.row ? LogSheet.none : LogSheet.row;
    });
  }

  /// 弹层内容（宿主 Stack 顶层渲染）：more=⋮ 菜单 / tag=tag 下拉 /
  /// export=导出选单 / fabMenu=按钮长按菜单。菜单项直接执行动作并关弹层。
  Widget _buildSheetBody(LogSheet sheet) {
    switch (sheet) {
      case LogSheet.more:
        return ListenableBuilder(
          listenable: _win,
          builder: (_, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 8),
              ListTile(
                dense: true,
                leading: Icon(
                    _win.mode == LogWinMode.simple
                        ? Icons.view_module_rounded
                        : Icons.subject_rounded,
                    size: 18,
                    color: AppColors.primary),
                title: Text(
                    _win.mode == LogWinMode.simple
                        ? '切换专业模式'
                        : '切换精简模式（顶栏搜索 + 纯日志）',
                    style: const TextStyle(fontSize: 13)),
                onTap: _requestModeSwitch,
              ),
              _section('形态'),
              _radioTile('迷你条（贴底）', _win.preset == LogWinPreset.mini,
                  () => _presetAction(LogWinPreset.mini)),
              _radioTile('半屏', _win.preset == LogWinPreset.half,
                  () => _presetAction(LogWinPreset.half)),
              _radioTile('大窗', _win.preset == LogWinPreset.large,
                  () => _presetAction(LogWinPreset.large)),
              _radioTile('全屏', _win.preset == LogWinPreset.full,
                  () => _presetAction(LogWinPreset.full)),
              _section('不透明度（仅容器背景）'),
              for (var i = 0; i < LogWindowController.opacityTiers.length; i++)
                _radioTile(
                  '${(LogWindowController.opacityTiers[i] * 100).round()}%',
                  _win.opacityIdx == i,
                  () => _winAction((c) => c.setOpacityIdx(i)),
                ),
              _section('字号'),
              _radioTile('小', _win.fontIdx == 0,
                  () => _winAction((c) => c.setFontIdx(0))),
              _radioTile('中', _win.fontIdx == 1,
                  () => _winAction((c) => c.setFontIdx(1))),
              _radioTile('大', _win.fontIdx == 2,
                  () => _winAction((c) => c.setFontIdx(2))),
              _section('缓冲档位'),
              for (var i = 0; i < LogBus.capacityTiers.length; i++)
                _radioTile('${LogBus.capacityTiers[i]} 条', _win.bufferIdx == i,
                    () => _winAction((c) => c.setBufferIdx(i))),
              _section('操作'),
              ListTile(
                dense: true,
                leading: const Icon(Icons.error_outline_rounded, size: 18),
                title:
                    const Text('只看错误以上', style: TextStyle(fontSize: 13)),
                trailing: _win.levelMask == 8 | 16
                    ? Icon(Icons.check_rounded,
                        size: 16, color: AppColors.primary)
                    : null,
                onTap: () => _winAction((c) {
                  if (c.levelMask == 8 | 16) {
                    c.resetLevels();
                  } else {
                    c.onlyWarnError();
                  }
                }),
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.delete_outline_rounded, size: 18),
                title: const Text('清空日志', style: TextStyle(fontSize: 13)),
                onTap: () {
                  _closeSheet();
                  LogBus.instance.clear();
                  Audit.log('log.clear', after: {'op': 'clear'});
                  _showFeedback('日志已清空');
                },
              ),
              ListTile(
                dense: true,
                leading: Icon(Icons.close_rounded,
                    size: 18, color: AppColors.danger),
                title: Text('关闭悬浮日志',
                    style: TextStyle(fontSize: 13, color: AppColors.danger)),
                onTap: () {
                  _closeWin();
                  LogSettings.setEnabled(false);
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      case LogSheet.tag:
        return _TagSheetBody(
          win: _win,
          onChanged: () => setState(() {}),
        );
      case LogSheet.row:
        final r = _menuRow;
        if (r == null) return const SizedBox.shrink();
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ListTile(
              dense: true,
              leading: const Icon(Icons.copy_rounded, size: 18),
              title: const Text('复制本行', style: TextStyle(fontSize: 13)),
              onTap: () async {
                _closeSheet();
                _closeWin();
                await Clipboard.setData(ClipboardData(text: r.oneLine()));
                SmartDialog.showToast('已复制本行');
              },
            ),
            if (r.detail != null)
              ListTile(
                dense: true,
                leading: const Icon(Icons.copy_all_rounded, size: 18),
                title:
                    const Text('复制详情', style: TextStyle(fontSize: 13)),
                onTap: () {
                  _closeSheet();
                  _closeWin();
                  Clipboard.setData(ClipboardData(text: r.detail!));
                  SmartDialog.showToast('已复制详情');
                },
              ),
            if (r.traceId != null)
              ListTile(
                dense: true,
                leading: const Icon(Icons.link_rounded, size: 18),
                title: const Text('只看本次操作',
                    style: TextStyle(fontSize: 13)),
                onTap: () {
                  _closeSheet();
                  _win
                    ..setTrace(r.traceId)
                    ..setFollowing(true);
                },
              ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.label_rounded, size: 18),
              title: Text('只看该 tag（${r.tag}）',
                  style: const TextStyle(fontSize: 13)),
              onTap: () {
                _closeSheet();
                _win.setTag(r.tag);
              },
            ),
            const SizedBox(height: 8),
          ],
        );
      case LogSheet.export:
        // 语义 id（真机禁坐标盲点）：面板三项可被自动化直触发
        UiActions.bindScope('log_export', {
          'log.export.copy': () async {
            _closeSheet();
            _closeWin();
            final content = LogExporter.buildContent();
            await Clipboard.setData(ClipboardData(text: content));
            SmartDialog.showToast('已复制（${content.length} 字符）');
          },
          'log.export.save': () {
            _closeSheet();
            _closeWin();
            unawaited(LogExporter.saveTxt(LogExporter.buildContent()));
          },
          'log.export.share': () {
            _closeSheet();
            _closeWin();
            unawaited(LogExporter.share(LogExporter.buildContent()));
          },
        });
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ListTile(
              dense: true,
              leading: const Icon(Icons.copy_rounded, size: 18),
              title:
                  const Text('复制到剪贴板', style: TextStyle(fontSize: 13)),
              onTap: () async {
                _closeSheet();
                _closeWin();
                final content = LogExporter.buildContent();
                await Clipboard.setData(ClipboardData(text: content));
                SmartDialog.showToast('已复制（${content.length} 字符）');
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.save_outlined, size: 18),
              title: const Text('保存为 .txt', style: TextStyle(fontSize: 13)),
              onTap: () => UiActions.invoke('log.export.save'),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.share_rounded, size: 18),
              title: const Text('系统分享', style: TextStyle(fontSize: 13)),
              onTap: () => UiActions.invoke('log.export.share'),
            ),
            const SizedBox(height: 8),
          ],
        );
      case LogSheet.fabMenu:
        final paused = LogBus.instance.collectPaused;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ListTile(
              dense: true,
              leading:
                  const Icon(Icons.picture_in_picture_alt_rounded, size: 20),
              title: const Text('常驻小窗（迷你条贴底）',
                  style: TextStyle(fontSize: 13)),
              onTap: () {
                _closeSheet();
                _openMini();
              },
            ),
            ListTile(
              dense: true,
              leading: Icon(
                  paused
                      ? Icons.play_circle_outline_rounded
                      : Icons.pause_circle_outline_rounded,
                  size: 20),
              title: Text(paused ? '恢复采集' : '暂停采集',
                  style: const TextStyle(fontSize: 13)),
              onTap: () {
                _closeSheet();
                LogBus.instance.collectPaused = !paused;
                SmartDialog.showToast(paused ? '已恢复采集' : '已暂停采集');
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.delete_outline_rounded, size: 20),
              title: const Text('清空日志', style: TextStyle(fontSize: 13)),
              onTap: () {
                _closeSheet();
                LogBus.instance.clear();
                Audit.log('log.clear', after: {'op': 'clear'});
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.close_rounded, size: 20),
              title: const Text('关闭悬浮日志', style: TextStyle(fontSize: 13)),
              onTap: () {
                _closeSheet();
                LogSettings.setEnabled(false);
              },
            ),
            const SizedBox(height: 8),
          ],
        );
      case LogSheet.modeConfirm:
        // 二次确认（2026-09-13 用户要求）：精简 → 专业防误触
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.tune_rounded, size: 30, color: AppColors.primary),
              const SizedBox(height: 10),
              Text('切换到专业模式？',
                  style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppColors.text1)),
              const SizedBox(height: 6),
              Text(
                '专业模式为完整日志窗（筛选区 + 状态栏 + 缩放把手），'
                '窗口形态会改变；可随时再切回精简模式。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: AppColors.text2),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: _closeSheet,
                      child: Container(
                        height: 40,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: AppColors.border),
                        ),
                        child: Text('取消',
                            style: TextStyle(
                                fontSize: 13, color: AppColors.text1)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: _doSwitchMode,
                      child: Container(
                        height: 40,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          color: AppColors.primary,
                        ),
                        child: const Text('切换专业模式',
                            style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFFFFFFFF))),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      case LogSheet.none:
        return const SizedBox.shrink();
    }
  }

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(title,
              style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: AppColors.text3)),
        ),
      );

  Widget _radioTile(String label, bool selected, VoidCallback onTap) {
    return ListTile(
      dense: true,
      title: Text(label,
          style: TextStyle(
              fontSize: 13,
              color: selected ? AppColors.primary : AppColors.text1)),
      trailing: selected
          ? Icon(Icons.check_rounded, size: 16, color: AppColors.primary)
          : null,
      onTap: onTap,
    );
  }

  /// ⋮ 菜单内的 controller 操作：执行并重建窗口（菜单由 ListenableBuilder
  /// 自动刷新选中态）
  /// 日志窗几何的真实布局约束（build 顶层 LayoutBuilder 写入）。悬浮件
  /// 口径坑：禁用 MediaQuery.sizeOf（builder 层 uiScale≠1 时把它除回等效
  /// 口径，与本 Stack 的真实约束错位 → 窗口右侧/底部出屏）
  Size _screen = Size.zero;
  EdgeInsets _pad = EdgeInsets.zero;

  void _winAction(void Function(LogWindowController c) fn) {
    fn(_win);
    if (mounted) setState(() {});
  }

  void _presetAction(LogWinPreset p) {
    _win
      ..applyPreset(p, _screen, _pad)
      ..persist(_screen);
    if (mounted) setState(() {});
  }

}

/// 悬浮日志按钮（§4.2）：44 圆钮 + 未读角标，跟手拖动 + 松手吸边，
/// 静置 3s 降透明度；沉浸式全屏直接隐藏（审计第二批 §四.8）。
class _LogFab extends StatefulWidget {
  const _LogFab({
    required this.onOpen,
    required this.onOpenMini,
    required this.onMenu,
  });

  final VoidCallback onOpen;
  final VoidCallback onOpenMini;

  /// 长按快捷菜单（宿主方法：UiActions log.fab.menu 同源）
  final VoidCallback onMenu;

  @override
  State<_LogFab> createState() => _LogFabState();
}

class _LogFabState extends State<_LogFab> {
  static const size = 44.0;
  Offset _center = Offset.zero;
  Size _lastScreen = Size.zero;
  bool _posReady = false;
  bool _dragging = false;
  bool _dimmed = false;
  Timer? _dimTimer;
  // 几何口径注记：build 里用 LayoutBuilder 的真实约束（cons.biggest）做
  // 全部 clamp/定位，禁用 MediaQuery.sizeOf——builder 层在 uiScale≠1 时把
  // size 除回等效口径，而 fab 所在 Stack 的布局约束是缩放后视口，按大
  // 口径定位会把按钮算到真实屏幕之外（「贴边点不到拖不动」实锤根因）

  void _resetDim() {
    _dimTimer?.cancel();
    if (_dimmed) setState(() => _dimmed = false);
    _startDimTimer();
  }

  void _startDimTimer() {
    _dimTimer?.cancel();
    _dimTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !_dragging) setState(() => _dimmed = true);
    });
  }

  @override
  void dispose() {
    _dimTimer?.cancel();
    super.dispose();
  }

  void _ensurePos(Size screen, EdgeInsets pad) {
    if (_posReady) return;
    _posReady = true;
    final ratios = Pref.logFabPos;
    if (ratios != null) {
      _center = Offset(
        ratios[0].clamp(0.0, 1.0) * screen.width,
        ratios[1].clamp(0.0, 1.0) * screen.height,
      );
    } else {
      // 默认右缘中部（吸边态）
      _center = Offset(
          screen.width - pad.right - 8 - size / 2, screen.height * 0.62);
    }
    _center = _clamp(_center, screen, pad);
    _startDimTimer(); // 首帧静置计时（不走 setState，避免 build 期标记）
  }

  static Offset _clamp(Offset c, Size screen, EdgeInsets pad) {
    final dx = c.dx.clamp(pad.left + 8 + size / 2,
        screen.width - pad.right - 8 - size / 2);
    final dy = c.dy.clamp(
        pad.top + 8 + size / 2, screen.height - pad.bottom - 8 - size / 2);
    return Offset(dx, dy);
  }

  void _persist(Size screen) {
    try {
      Pref.logFabPos = [
        (_center.dx / screen.width).clamp(0.0, 1.0),
        (_center.dy / screen.height).clamp(0.0, 1.0),
      ];
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return LayoutBuilder(
      builder: (context, cons) {
        final screen = cons.biggest;
        _ensurePos(screen, pad);
        // 旋转/分屏（§4.7）：按比例重映射并夹回——夹回保证任何屏幕形态下
        // 按钮完整落在屏内（重开/换机后「重生到可点击位置」的兜底）
        if (_lastScreen != Size.zero && _lastScreen != screen) {
          _center = _clamp(
            Offset(
              _center.dx / _lastScreen.width * screen.width,
              _center.dy / _lastScreen.height * screen.height,
            ),
            screen,
            pad,
          );
        }
        _lastScreen = screen;
        return ValueListenableBuilder<bool>(
          valueListenable: systemBarHidden,
          builder: (context, rawFsHidden, _) {
            // 视频全屏（沉浸遮蔽位，审计第二批 §四.8）：fab 直接隐藏，不再
            // 降透明保留——全屏画面上任何常驻悬浮件都是遮挡。
            // 横屏界面模式系统栏常驻隐藏，信号短路（同音乐挂件实锤）
            final fsHidden = rawFsHidden && !isLandscapeUiForm;
            if (fsHidden) return const SizedBox.shrink();
            const btnSize = size;
            final opacity = _dragging
                ? 1.0
                : _dimmed
                    ? 0.35
                    : 0.85;
            final left = _center.dx - btnSize / 2;
            final top = _center.dy - btnSize / 2;
            final dur =
                _dragging ? Duration.zero : const Duration(milliseconds: 180);
            // 内层 Stack：Positioned 需要 Stack 直系（外层 LayoutBuilder
            // 会断 ParentData 链），宿主已用 Positioned.fill 提供全屏约束
            return Stack(
              children: [
                AnimatedPositioned(
                  key: const ValueKey('log.fab'),
                  duration: dur,
                  curve: Curves.easeOutCubic,
                  left: left.isFinite ? left : 0,
                  top: top.isFinite ? top : 0,
            child: GestureDetector(
              // 命中区域只在本钮（外扩 2px 热区 ≥48），不吞页面其它事件
              behavior: HitTestBehavior.deferToChild,
              onPanStart: (_) {
                _dragging = true;
                _resetDim();
              },
              onPanUpdate: (d) {
                setState(() => _center =
                    _clamp(_center + d.delta, screen, pad));
              },
              onPanEnd: (_) {
                _dragging = false;
                _snap(screen, pad);
                _persist(screen);
                _resetDim();
              },
              onTap: _resetDimThen(widget.onOpen),
              onLongPress: widget.onMenu,
              child: Container(
                width: btnSize + 4,
                height: btnSize + 4,
                padding: const EdgeInsets.all(2),
                child: Opacity(
                  opacity: opacity,
                  child: Transform.scale(
                    scale: _dragging ? 1.06 : 1.0,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Container(
                          width: btnSize,
                          height: btnSize,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: AppColors.primary,
                            boxShadow: [
                              BoxShadow(
                                color: AppColors.text1.withValues(alpha: 0.25),
                                blurRadius: _dragging ? 12 : 6,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          alignment: Alignment.center,
                          child: const Icon(Icons.terminal_rounded,
                              size: 20,
                              color: Color(0xFFFFFFFF)),
                        ),
                        // 未读角标：warn+error 计数（>99 显示 99+），有 error 用 danger
                        Positioned(
                          right: -2,
                          top: -2,
                          child: ValueListenableBuilder<int>(
                            valueListenable: LogBus.instance.revision,
                            builder: (_, _, _) {
                              final n = LogBus.instance.unreadWE;
                              if (n == 0) return const SizedBox.shrink();
                              final hasErr = LogBus.instance.unreadError > 0;
                              return Container(
                                constraints: const BoxConstraints(
                                    minWidth: 16, minHeight: 16),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 1),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: hasErr
                                      ? AppColors.danger
                                      : AppColors.warning,
                                  border: Border.all(
                                      color: const Color(0xFFFFFFFF),
                                      width: 1),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  n > 99 ? '99+' : '$n',
                                  style: const TextStyle(
                                    fontSize: 9,
                                    color: Color(0xFFFFFFFF),
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  VoidCallback _resetDimThen(VoidCallback fn) => () {
        _resetDim();
        fn();
      };

  /// 松手吸边（§4.2）：距左/右边 < 40 → 180ms easeOutCubic 动画贴边
  void _snap(Size screen, EdgeInsets pad) {
    var c = _center;
    final leftGap = c.dx - size / 2 - pad.left;
    final rightGap = screen.width - pad.right - (c.dx + size / 2);
    if (leftGap < 40 && leftGap <= rightGap) {
      c = Offset(pad.left + 8 + size / 2, c.dy);
    } else if (rightGap < 40) {
      c = Offset(screen.width - pad.right - 8 - size / 2, c.dy);
    }
    setState(() => _center = _clamp(c, screen, pad));
  }

}

/// tag 下拉面板内容（宿主 sheet 层用；搜索防抖简化为 setState 直刷——
/// 列表来自内存缓冲，无网络开销）
class _TagSheetBody extends StatefulWidget {
  const _TagSheetBody({required this.win, required this.onChanged});

  final LogWindowController win;
  final VoidCallback onChanged;

  @override
  State<_TagSheetBody> createState() => _TagSheetBodyState();
}

class _TagSheetBodyState extends State<_TagSheetBody> {
  final _ctrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  static List<MapEntry<String, int>> _sorted(String query) {
    final counts = LogBus.instance.tagCounts();
    final entries = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    if (query.trim().isEmpty) return entries;
    return entries
        .where((e) => e.key.toLowerCase().contains(query.trim().toLowerCase()))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final win = widget.win;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.all(10),
          child: ClearableTextField(
            controller: _ctrl,
            style: const TextStyle(fontSize: 12),
            enableInteractiveSelection: false,
            decoration: const InputDecoration(
              isDense: true,
              hintText: '搜索 tag…',
              contentPadding:
                  EdgeInsets.symmetric(horizontal: 8, vertical: 8),
              border: OutlineInputBorder(),
            ),
            onChanged: (v) => setState(() => _query = v),
          ),
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 360),
          child: ListView(
            shrinkWrap: true,
            children: [
              ListTile(
                dense: true,
                title: Text('全部',
                    style: TextStyle(
                        fontSize: 13,
                        color: win.tagFilter == null
                            ? AppColors.primary
                            : AppColors.text1)),
                trailing: win.tagFilter == null
                    ? Icon(Icons.check_rounded,
                        size: 16, color: AppColors.primary)
                    : null,
                onTap: () {
                  win.setTag(null);
                  widget.onChanged();
                },
              ),
              for (final e in _sorted(_query))
                ListTile(
                  dense: true,
                  title: Text(e.key,
                      style: TextStyle(
                          fontSize: 13,
                          color: win.tagFilter == e.key
                              ? AppColors.primary
                              : AppColors.text1)),
                  subtitle: Text('${e.value} 条',
                      style:
                          TextStyle(fontSize: 10, color: AppColors.text3)),
                  trailing: win.tagFilter == e.key
                      ? Icon(Icons.check_rounded,
                          size: 16, color: AppColors.primary)
                      : null,
                  onTap: () {
                    win.setTag(e.key);
                    widget.onChanged();
                  },
                ),
            ],
          ),
        ),
      ],
    );
  }
}
