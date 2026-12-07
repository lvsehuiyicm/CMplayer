import 'package:collection/collection.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/source_check/check_grouping.dart';
import 'package:ds_player/pages/source_check/risk_check_body.dart';
import 'package:ds_player/pages/source_check/site_trash_page.dart';
import 'package:ds_player/pages/source_check/source_check_controller.dart';
import 'package:ds_player/services/site/site_checker.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/site_trash.dart' show siteCheckSafeKeyOf;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 批量源检测页（SOURCE-CHECK-DESIGN §4.2，原型 25 屏②③④⑤）：
/// 配置区（范围/模式/参数摘要）→ 进度区（检测中）→ 统计五卡（点击筛选）→
/// 按接口分组的逐源列表（2.2.10：每组一个接口，点组头收起/展开；点行展开
/// 四步明细；2.2.11：组默认收起，点组头展开）+ 多选批量底栏。TV 横屏同页单列适配，
/// 焦点线性遍历（DsFocusable 共享外壳）；行内操作在展开明细区内
///（重测/禁用/启用/删除——线性遍历可达，免弹出菜单）。
class SourceCheckPage extends StatefulWidget {
  const SourceCheckPage({super.key});

  @override
  State<SourceCheckPage> createState() => _SourceCheckPageState();
}

class _SourceCheckPageState extends State<SourceCheckPage> {
  final c = Get.put(SourceCheckController());

  /// 展开的明细 siteKey 集
  final _expanded = <String>{};

  /// 展开的接口分组 key 集（2.2.11；仅内存，默认全收起，点组头展开）
  final _expandedGroups = <String>{};

  /// 配置卡收起态（「直接查看上次结果」进入：收起配置直达结果区，
  /// 2026-10-06 修订——此前按钮只设 filter 无感）
  bool _configCollapsed = false;

  /// 风险检测模式（与有效性检测并列，SOURCE-RISK-CHECK-DESIGN §五：
  /// 页面级切换，两种模式互不影响——有效性 controller 生命周期独立）
  bool _riskMode = false;

  @override
  void initState() {
    super.initState();
    _bindActions();
    // 全量缓存重算（2.2.13：检测页显示全部接口；源增删后重进即新数）。
    c.refreshAllScope();
  }

  /// 开始检测（全部接口）：先把所有分组收起来（2.2.13），再跑。
  void _startAll() {
    setState(_expandedGroups.clear);
    c.start();
  }

  /// 单组检测：先把所有分组收起来，再只测这一组。
  void _startGroup(String key) {
    setState(_expandedGroups.clear);
    c.startGroup(key);
  }

  @override
  void dispose() {
    UiActions.unbindOwner('sitecheck');
    // items 是 build 内覆盖式绑定的独立 owner，残留回调会打到已销毁
    // State 的 setState——必须随页解绑（2026-10-06 审核发现）
    UiActions.unbindOwner('sitecheck.items');
    super.dispose();
  }

  void _bindActions() {
    UiActions.bindScope('sitecheck', {
      'sitecheck.start': _startAll,
      'sitecheck.stop': c.stop,
      for (final s in SiteCheckScope.values)
        'sitecheck.scope.${s.name}': () => c.scope.value = s,
      'sitecheck.mode.quick': () => c.mode.value = SiteCheckMode.quick,
      'sitecheck.mode.full': () => c.mode.value = SiteCheckMode.full,
      for (final f in const [
        'all',
        'healthy',
        'partial',
        'dead',
        'not_supported',
      ])
        'sitecheck.filter.$f': () => c.filter.value = f,
      'sitecheck.more': _showMoreMenu,
      'sitecheck.trash': _openTrash,
      'sitecheck.multiselect': c.multiselect.toggle,
      'sitecheck.selectall.dead': c.selectAllDead,
      'sitecheck.selectall': c.selectAllVisible,
      'sitecheck.invert': c.invertSelection,
      'sitecheck.clearsel': c.clearSelection,
      'sitecheck.config.toggle': () =>
          setState(() => _configCollapsed = !_configCollapsed),
      'sitecheck.bulk.disable': () => c.bulkDisable(c.selected.toList()),
      'sitecheck.bulk.enable': () => c.bulkEnable(c.selected.toList()),
      'sitecheck.bulk.trash': () => c.bulkTrash(c.selected.toList()),
      // 风险检测模式切换（SOURCE-RISK-CHECK-DESIGN §五；automation 通道）
      'sitecheck.tab.validity': () => setState(() => _riskMode = false),
      'sitecheck.tab.risk': () => setState(() => _riskMode = true),
    });
  }

  void _openTrash() {
    Navigator.of(context).push(GetPageRoute(page: () => const SiteTrashPage()));
  }

  /// ⋮ 菜单：检测设置 / 一键禁用全部失效 / 回收站 / 清除报告
  Future<void> _showMoreMenu() async {
    final act = await showMenu<String>(
      context: context,
      position: const RelativeRect.fromLTRB(1000, 80, 16, 0),
      items: const [
        PopupMenuItem(value: 'settings', child: Text('检测设置')),
        PopupMenuItem(value: 'disable_dead', child: Text('一键禁用全部失效源')),
        PopupMenuItem(value: 'trash', child: Text('回收站')),
        PopupMenuItem(value: 'clear', child: Text('清除报告')),
      ],
    );
    if (!mounted) return;
    switch (act) {
      case 'settings':
        _showSettingsSheet();
      case 'disable_dead':
        _disableAllDead();
      case 'trash':
        _openTrash();
      case 'clear':
        final ok = await confirmAction(context, content: '确定清除检测报告？');
        if (ok) c.clearReport();
    }
  }

  /// 一键禁用全部失效源（§4.3 快捷直达，确认弹窗带数量）
  Future<void> _disableAllDead() async {
    final keys = c.displayList
        .where((r) => r.verdict == SiteVerdict.dead)
        .map((r) => r.siteKey)
        .toList();
    if (keys.isEmpty) {
      SmartDialog.showToast('当前没有失效源');
      return;
    }
    await c.bulkDisable(keys);
  }

  /// 检测设置弹层（参数默认折叠进这里，§4.2-2）
  void _showSettingsSheet() {
    final kwCtrl = TextEditingController(text: c.keyword.value);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '检测设置',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 12),
                Obx(
                  () => _sliderRow(
                    sheetContext,
                    label: '并发数（HTTP 桶，1–32）',
                    value: c.concurrency.value.toDouble(),
                    min: 1,
                    max: 32,
                    divisions: 31,
                    fmt: (v) => '${v.round()}',
                    onChanged: (v) => c.concurrency.value = v.round(),
                  ),
                ),
                Obx(
                  () => _sliderRow(
                    sheetContext,
                    label: '每步超时（HTTP 源）',
                    value: c.stepTimeoutSec.value.toDouble(),
                    min: 3,
                    max: 30,
                    divisions: 27,
                    fmt: (v) => '${v.round()}s',
                    onChanged: (v) => c.stepTimeoutSec.value = v.round(),
                  ),
                ),
                // 本地引擎源不走滑杆：统一受「设置-播放器-网络-本地源限速」
                // 三档管辖（2026-10-17 用户拍板全局生效）
                Padding(
                  padding: const EdgeInsets.only(left: 4, bottom: 4),
                  child: Text(
                    'py/qjs/dr3 源按「本地源限速」档位（设置·播放器·网络），'
                    '不受此处滑杆限制',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppColors.text2,
                    ),
                  ),
                ),
                Obx(
                  () => _sliderRow(
                    sheetContext,
                    label: '慢速阈值（仅角标）',
                    value: c.slowMs.value.toDouble(),
                    min: 3000,
                    max: 20000,
                    divisions: 17,
                    fmt: (v) => '${(v.round() / 1000).toStringAsFixed(0)}s',
                    onChanged: (v) => c.slowMs.value = v.round(),
                  ),
                ),
                Row(
                  children: [
                    const Text('搜索关键词', style: TextStyle(fontSize: 13)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: kwCtrl,
                        onChanged: (v) => c.keyword.value = v,
                        decoration: const InputDecoration(
                          isDense: true,
                          hintText: '爱',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Obx(
                  () => SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      '播放验证（不计分，D4）',
                      style: TextStyle(fontSize: 13),
                    ),
                    subtitle: const Text(
                      '详情通过后测第一集直链，只作附加指标',
                      style: TextStyle(fontSize: 11),
                    ),
                    value: c.playCheck.value,
                    onChanged: (v) => c.playCheck.value = v,
                  ),
                ),
                Text(
                  '并发仅作用于 HTTP 源（t4/cms，1–32）；引擎源（py / qjs / dr3 / dr2）恒串行——引擎在进程内为单实例，并行会崩溃，非性能取舍。引擎插件未安装时判「引擎未装」，不参与失效统计。',
                  style: TextStyle(fontSize: 11, color: AppColors.text3),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _sliderRow(
    BuildContext context, {
    required String label,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String Function(double) fmt,
    required ValueChanged<double> onChanged,
  }) {
    return Row(
      children: [
        SizedBox(
          width: 180,
          child: Text(label, style: const TextStyle(fontSize: 13)),
        ),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            label: fmt(value),
            onChanged: onChanged,
          ),
        ),
        SizedBox(
          width: 40,
          child: Text(
            fmt(value),
            textAlign: TextAlign.end,
            style: const TextStyle(fontSize: 12),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: true,
      child: Scaffold(
        appBar: AppBar(
          title: Obx(() {
            final sub = c.isChecking.value
                ? '检测中 ${c.done.value}/${c.total.value}'
                : _lastReportSub();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('源检测', style: TextStyle(fontSize: 17)),
                if (sub.isNotEmpty)
                  Text(
                    sub,
                    style: TextStyle(fontSize: 11, color: AppColors.text2),
                  ),
              ],
            );
          }),
          actions: [
            Obx(
              () => c.multiselect.value
                  ? TextButton(
                      onPressed: c.exitMultiselect,
                      child: Text('已选 ${c.selected.length} · 退出'),
                    )
                  : IconButton(
                      tooltip: '更多',
                      icon: const Icon(Icons.more_vert),
                      onPressed: _showMoreMenu,
                    ),
            ),
          ],
        ),
        body: Column(
          children: [
            _modeSwitch(),
            Expanded(
              child: Obx(() {
                if (_riskMode) return const RiskCheckBody();
                final checking = c.isChecking.value;
                final hasResults =
                    c.results.isNotEmpty || c.lastReport.value != null;
                return Stack(
                  children: [
                    ListView(
                      // 底部 96 预留（多选底栏）+ 系统导航栏 inset（三大金刚
                      // 虚拟键机型，2026-10-17 变体排查：Tab 内嵌滚动区）
                      padding: EdgeInsets.fromLTRB(12, 8, 12,
                          96 + MediaQuery.paddingOf(context).bottom),
                      children: [
                        if (c.crashMark.value != null) ...[
                          _crashBanner(),
                          const SizedBox(height: 8),
                        ],
                        if (checking)
                          _progressCard()
                        else if (_configCollapsed)
                          _showConfigButton()
                        else
                          _configCard(),
                        if (checking || hasResults) ...[
                          const SizedBox(height: 8),
                          _statRow(),
                          if (!checking) _hiddenDeletedHint(),
                          if (!checking) _searchBar(),
                          if (!checking) _deadQuickAction(),
                          if (c.multiselect.value) _multiselectOps(),
                          const SizedBox(height: 8),
                          ..._buildSiteList(),
                        ],
                      ],
                    ),
                    if (c.multiselect.value) _bottomBar(),
                  ],
                );
              }),
            ),
          ],
        ),
      ),
    );
  }

  /// 上次闪退横幅（2.2.15 jar 单源 → 2.2.17 各桶一格 + 起步态）：
  /// - 格子里有源：头条是 jar 格（jar 是唯一能静默杀进程的路径），没
  ///   有 jar 格时取最近开测的那格，写「上次检测到「XXX」（jar 源）时
  ///   闪退」；还有别的格在测时副标题列出来（「同时还在测：py「A」·
  ///   qjs「B」」）。只有一个格在测时副标题还是老文案。
  /// - 格子全空：闪在检测刚开始、还没测到源（起步阶段）。
  /// 点「知道了」清除标记。新一轮开始时 controller 已清掉旧标记，检测中不显示。
  Widget _crashBanner() {
    final m = c.crashMark.value;
    if (m == null) return const SizedBox.shrink();
    final slots = <String, Map<String, dynamic>>{};
    final rawSlots = m['slots'];
    if (rawSlots is Map) {
      for (final e in rawSlots.entries) {
        if (e.value is Map) {
          slots[e.key.toString()] = Map<String, dynamic>.from(e.value as Map);
        }
      }
    }
    String title;
    String sub;
    if (slots.isEmpty) {
      title = '上次检测刚开始就闪退了';
      sub =
          '${_crashTime((m['runStartedAt'] as num?)?.toInt() ?? 0)} · 还没测到源，问题不在某个源身上';
    } else {
      final byRecent = slots.entries.toList()
        ..sort((a, b) =>
            ((b.value['startedAt'] as num?)?.toInt() ?? 0).compareTo(
                (a.value['startedAt'] as num?)?.toInt() ?? 0));
      final headKey =
          slots.containsKey('jar') ? 'jar' : byRecent.first.key;
      final head = slots[headKey]!;
      final headName = (head['siteName'] as String?) ?? '';
      final headType = (head['siteType'] as String?) ?? '';
      title = '上次检测到「$headName」（$headType 源）时闪退';
      final time = _crashTime((head['startedAt'] as num?)?.toInt() ?? 0);
      if (slots.length == 1) {
        sub = '$time · 再测这组如果还闪退，就是这个源的问题';
      } else {
        final others = byRecent
            .where((e) => e.key != headKey)
            .map((e) =>
                '${e.value['siteType'] ?? ''}「${e.value['siteName'] ?? ''}」')
            .join(' · ');
        sub = '$time · 同时还在测：$others';
      }
    }
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.danger.withValues(alpha: .08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.danger.withValues(alpha: .35)),
      ),
      child: Row(
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: AppColors.danger,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppColors.danger,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  sub,
                  style: TextStyle(fontSize: 11, color: AppColors.text2),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: c.dismissCrashMark,
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// 崩溃标记时间（MM-dd HH:mm）。
  String _crashTime(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  /// 顶层模式切换：有效性检测 | 风险检测（SOURCE-RISK-CHECK-DESIGN §五）
  Widget _modeSwitch() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Row(
        children: [
          Expanded(
            child: _seg(
              '⚡ 有效性检测',
              !_riskMode,
              () => setState(() => _riskMode = false),
              'sitecheck.tab.validity',
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: _seg(
              '🛡 风险检测',
              _riskMode,
              () => setState(() => _riskMode = true),
              'sitecheck.tab.risk',
            ),
          ),
        ],
      ),
    );
  }

  String _lastReportSub() {
    final r = c.lastReport.value;
    if (r == null) return '';
    final t = DateTime.fromMillisecondsSinceEpoch(r.checkedAt);
    final mm = t.month.toString().padLeft(2, '0');
    final dd = t.day.toString().padLeft(2, '0');
    final hh = t.hour.toString().padLeft(2, '0');
    final mi = t.minute.toString().padLeft(2, '0');
    return '上次检测 $mm-$dd $hh:$mi · ${r.results.length} 源';
  }

  // ============ 配置卡（屏②） ============

  Widget _configCard() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: _cardDeco(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('检测范围', style: TextStyle(fontSize: 11, color: AppColors.text2)),
          const SizedBox(height: 6),
          Obx(
            () => Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final s in SiteCheckScope.values)
                  _chip(
                    label: _scopeLabel(s),
                    // 数量按全量待测源静态统计（2.2.13：全部接口；2026-10-06 修：此前基于
                    // 当前选中范围的 scopeSites 二次过滤，选中「在线」后
                    // 全部/手动/本地 chip 数字全被带偏——反人类实锤）
                    count: c.allScopeSites
                        .where((x) => scopeMatches(x, s))
                        .length,
                    on: c.scope.value == s,
                    onTap: () => c.scope.value = s,
                    actionId: 'sitecheck.scope.${s.name}',
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Text('检测模式', style: TextStyle(fontSize: 11, color: AppColors.text2)),
          const SizedBox(height: 6),
          Obx(
            () => Row(
              children: [
                Expanded(
                  child: _seg(
                    '全量 · 四步链式',
                    c.mode.value == SiteCheckMode.full,
                    () => c.mode.value = SiteCheckMode.full,
                    'sitecheck.mode.full',
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _seg(
                    '快速 · 仅首页',
                    c.mode.value == SiteCheckMode.quick,
                    () => c.mode.value = SiteCheckMode.quick,
                    'sitecheck.mode.quick',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Obx(
            () => Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                _paramChip('并发 ${c.concurrency.value}（引擎恒串行）'),
                _paramChip('步超时 ${c.stepTimeoutSec.value}s（HTTP 源）'),
                _paramChip('本地引擎按限速档位'),
                _paramChip('搜索词 ${c.keyword.value}'),
                _paramChip('播放验证 ${c.playCheck.value ? '开' : '关'}'),
                _paramChip('慢速阈值 ${c.slowMs.value / 1000}s'),
              ],
            ),
          ),
          const SizedBox(height: 6),
          TextButton(
            onPressed: _showSettingsSheet,
            child: const Text('⚙ 检测设置', style: TextStyle(fontSize: 12)),
          ),
          const SizedBox(height: 4),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _startAll,
              child: const Text('开始检测'),
            ),
          ),
          Obx(
            () => c.lastReport.value == null
                ? const SizedBox.shrink()
                : TextButton(
                    // 直达结果区：收起配置卡（2026-10-06 修：此前只设
                    // filter='all'，列表本就在下方展示，点击完全无感）
                    onPressed: () => setState(() {
                      _configCollapsed = true;
                      c.filter.value = 'all';
                    }),
                    child: const Text(
                      '直接查看上次结果 →',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  String _scopeLabel(SiteCheckScope s) => switch (s) {
    SiteCheckScope.all => '全部',
    SiteCheckScope.online => '在线',
    SiteCheckScope.manual => '手动',
    SiteCheckScope.local => '本地',
  };

  /// 收起态的「显示配置」按钮（与「直接查看上次结果」互为切换）
  Widget _showConfigButton() {
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        onPressed: () => setState(() => _configCollapsed = false),
        icon: const Icon(Icons.tune, size: 15),
        label: Text(
          '显示配置（${_scopeLabel(c.scope.value)} · '
          '${c.mode.value == SiteCheckMode.full ? '全量' : '快速'}）',
          style: const TextStyle(fontSize: 12),
        ),
      ),
    );
  }

  /// 列表搜索框（2026-10-06 增：单源定位 → 行内「重测」；本地过滤零请求，
  /// 统计卡计数不受影响仅收窄列表——含检测中态）
  Widget _searchBar() {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: ClearableTextField(
        onChanged: (v) => c.query.value = v,
        onClear: () => c.query.value = '',
        decoration: const InputDecoration(
          isDense: true,
          prefixIcon: Icon(Icons.search, size: 20),
          hintText: '搜索结果（名称 / key / 类型）',
          hintStyle: TextStyle(fontSize: 12.5),
        ),
      ),
    );
  }

  /// 多选操作行（2026-10-06 修订：批量操作补全——全选可见 / 反选 / 取消全选；
  /// 作用于当前筛选 + 搜索后的可见列表）。
  /// 2026-10-19 小屏适配：三个按钮带动态计数，窄屏 Row 必溢出——改 Wrap
  /// 折行（窄屏两行，宽屏仍一行）
  Widget _multiselectOps() {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Obx(
        () => Wrap(
          spacing: 4,
          runSpacing: 2,
          children: [
            TextButton(
              onPressed: c.selectAllVisible,
              child: Text(
                '全选可见 (${c.displayList.length})',
                style: const TextStyle(fontSize: 12),
              ),
            ),
            TextButton(
              onPressed: c.invertSelection,
              child: const Text('反选', style: TextStyle(fontSize: 12)),
            ),
            TextButton(
              onPressed: c.selected.isEmpty ? null : c.clearSelection,
              child: Text(
                '取消全选 (${c.selected.length})',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ============ 进度卡（屏③） ============

  Widget _progressCard() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: _cardDeco(),
      child: Obx(() {
        final done = c.done.value;
        final total = c.total.value == 0 ? 1 : c.total.value;
        final pct = (done / total * 100).round();
        return Column(
          children: [
            Row(
              children: [
                Text(
                  '$pct%（$done/${c.total.value}）',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                Text(
                  '已耗时 ${c.elapsedSec.value}s',
                  style: TextStyle(fontSize: 12, color: AppColors.text2),
                ),
                const SizedBox(width: 12),
                // TV：检测中停止钮（DsFocusable 补焦点——检测无法停止
                // 是遥控硬伤，2026-10-07 审计）；stopping=收尾过渡态，
                // 提示用户停止已受理（在途步 ≤stepTimeout 内折返）
                DsFocusable(
                  onActivate: c.stop,
                  showBadge: false,
                  autofocus: true,
                  child: GestureDetector(
                    onTap: c.stop,
                    child: Text(
                      c.stopping.value ? '正在停止…' : '■ 停止',
                      style: TextStyle(
                        fontSize: 12,
                        color: c.stopping.value ? AppColors.text2 : AppColors.danger,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: done / total,
                minHeight: 7,
                backgroundColor: AppColors.bgHover,
              ),
            ),
          ],
        );
      }),
    );
  }

  // ============ 统计五卡（点击筛选） ============

  Widget _statRow() {
    Widget stat(String key, String label, int n, Color? color) {
      final on = c.filter.value == key;
      return DsFocusable(
        showBadge: false,
        borderRadius: 14,
        onActivate: () => c.filter.value = key,
        child: GestureDetector(
          onTap: () => c.filter.value = key,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 2),
            decoration: BoxDecoration(
              color: AppColors.bgSurface,
              border: Border.all(
                color: on ? AppColors.primary : AppColors.border,
                width: on ? 1.5 : 1,
              ),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              children: [
                Text(
                  '$n',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: color,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  label,
                  style: TextStyle(fontSize: 10, color: AppColors.text2),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Obx(
      () => Row(
        children: [
          Expanded(child: stat('all', '全部', c.scopeCount, AppColors.text1)),
          Expanded(
            child: stat(
              'healthy',
              '可用',
              c.countOf(SiteVerdict.healthy),
              AppColors.success,
            ),
          ),
          Expanded(
            child: stat(
              'partial',
              '部分',
              c.countOf(SiteVerdict.partial),
              AppColors.warning,
            ),
          ),
          Expanded(
            child: stat(
              'dead',
              '失效',
              c.countOf(SiteVerdict.dead),
              AppColors.danger,
            ),
          ),
          Expanded(
            child: stat(
              'not_supported',
              '未装',
              c.countOf(SiteVerdict.notSupported),
              AppColors.text3,
            ),
          ),
        ],
      ),
    );
  }

  /// 主推动线快捷参数（§4.3：全选失效 N）
  Widget _deadQuickAction() {
    return Obx(() {
      final n = c.displayList
          .where((r) => r.verdict == SiteVerdict.dead)
          .length;
      if (n == 0) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ActionChip(
            avatar: const Icon(Icons.select_all, size: 16),
            label: Text('全选失效 ($n)', style: const TextStyle(fontSize: 12)),
            onPressed: c.selectAllDead,
          ),
        ),
      );
    });
  }

  /// 已删源结果隐藏提示（R4：幽灵行从列表排除后的可见性交代；回收站
  /// 恢复后自动重新对上）
  Widget _hiddenDeletedHint() {
    return Obx(() {
      final n = c.hiddenDeletedCount;
      if (n == 0) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            '$n 条已删除源的结果已隐藏（回收站恢复后重新显示）',
            style: TextStyle(fontSize: 10.5, color: AppColors.text3),
          ),
        ),
      );
    });
  }

  // ============ 源列表（屏③④⑤） ============

  List<Widget> _buildSiteList() {
    final list = c.displayList;
    if (list.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 40),
          child: Center(
            child: Text(
              c.isChecking.value ? '等待检测…' : '暂无结果，先跑一轮检测',
              style: TextStyle(fontSize: 12, color: AppColors.text3),
            ),
          ),
        ),
      ];
    }
    // 按接口分组（2.2.10）：profile 组 / 文件夹组 / 单源组；组顺序 =
    // displayList 里首次出现的顺序。分组是纯展示层，displayList 已含
    // 范围/筛选/搜索过滤。2.2.13：每行按该源自己的所属接口分组（不再用
    // 当前激活接口——全量列表里有多个接口）。2.2.14：闲时 displayList
    // 也含全部接口的未检测行，没结果的组也列出来。
    final groups =
        <String, ({String name, String cat, List<SiteCheckResult> rows})>{};
    for (final r in list) {
      final s = c.allSiteByKey(r.siteKey);
      final folder = s == null ? null : SiteController.folderOfSite(s);
      final g = checkGroupOf(
          folder: folder, profile: c.profileOfSiteKey(r.siteKey));
      final entry = groups[g.key];
      if (entry == null) {
        groups[g.key] = (name: g.name, cat: g.cat, rows: [r]);
      } else {
        entry.rows.add(r);
      }
    }
    // 行级 UiActions id（§七）：item.<safeKey>=展开明细 + recheck/disable/
    // trash 三操作（覆盖式绑定独立 owner，随 build 刷新；禁坐标铁律）
    UiActions.bindScope('sitecheck.items', {
      for (final r in list) ...{
        'sitecheck.item.${siteCheckSafeKeyOf(r.siteKey)}': () => setState(() {
          _expanded.contains(r.siteKey)
              ? _expanded.remove(r.siteKey)
              : _expanded.add(r.siteKey);
        }),
        'sitecheck.recheck.${siteCheckSafeKeyOf(r.siteKey)}': () =>
            c.recheckOne(r.siteKey),
        'sitecheck.disable.${siteCheckSafeKeyOf(r.siteKey)}': () =>
            _toggleOneDisable(r),
        'sitecheck.trash.${siteCheckSafeKeyOf(r.siteKey)}': () =>
            c.bulkTrash([r.siteKey]),
      },
      // 组头收起/展开（2.2.11：默认收起，点按展开；同 owner，随 build 刷新）
      for (final key in groups.keys)
        'sitecheck.group.${siteCheckSafeKeyOf(key)}': () => setState(() {
          _expandedGroups.contains(key)
              ? _expandedGroups.remove(key)
              : _expandedGroups.add(key);
        }),
      // 组头「检测」钮（2.2.13：只测这一组；同 owner，随 build 刷新）
      for (final key in groups.keys)
        'sitecheck.group.check.${siteCheckSafeKeyOf(key)}': () =>
            _startGroup(key),
    });
    return [
      for (final e in groups.entries) ..._buildGroup(e.key, e.value),
    ];
  }

  /// 一组接口的检测行：组头 + 行（收起时只剩组头）。
  List<Widget> _buildGroup(
    String key,
    ({String name, String cat, List<SiteCheckResult> rows}) g,
  ) {
    final expanded = _expandedGroups.contains(key);
    final dead = g.rows.where((r) => r.verdict == SiteVerdict.dead).length;
    final partial =
        g.rows.where((r) => r.verdict == SiteVerdict.partial).length;
    final tested =
        g.rows.where((r) => r.verdict != SiteVerdict.pending).length;
    final label = checkGroupCountLabel(
      total: g.rows.length,
      dead: dead,
      partial: partial,
      tested: tested,
    );
    final out = <Widget>[
      _GroupHeader(
        key: ValueKey('group:$key'),
        name: g.name,
        cat: g.cat,
        count: label,
        expanded: expanded,
        onToggle: () => setState(() {
          expanded
              ? _expandedGroups.remove(key)
              : _expandedGroups.add(key);
        }),
        // 检测中不许另开一轮（2.2.13：组检测钮；开始检测时先收起全部分组，
        // 见 _startGroup）。
        onCheck: c.isChecking.value ? null : () => _startGroup(key),
      ),
    ];
    // 展开时才出里边的行（2.2.14 根因修：2.2.11 写反成 !expanded，组默认
    // 全摊开，点「开始检测」清空展开集反而全展开；收起态只剩组头）。
    if (expanded) {
      for (final r in g.rows) {
        out.add(_siteRow(r));
      }
    }
    return out;
  }

  /// 一行检测结果（原 _buildSiteList 内联体，2.2.10 抽出供分组复用）。
  Widget _siteRow(SiteCheckResult r) {
    return _SiteRow(
      key: ValueKey(r.siteKey),
      result: r,
      expanded: _expanded.contains(r.siteKey),
      selected: c.selected.contains(r.siteKey),
      multiselect: c.multiselect.value,
      disabled: SiteController.to.isSiteDisabled(r.siteKey),
      // 检测中 pending 行写「待检测」，闲时没测过的行写「未检测」（2.2.14）。
      isChecking: c.isChecking.value,
      onToggleExpand: () => setState(() {
        _expanded.contains(r.siteKey)
            ? _expanded.remove(r.siteKey)
            : _expanded.add(r.siteKey);
      }),
      onLongPress: () => setState(() => c.enterMultiselect(r.siteKey)),
      onToggleSelect: () => setState(() => c.toggleSelect(r.siteKey)),
      onRecheck: () => c.recheckOne(r.siteKey),
      onToggleDisable: () => _toggleOneDisable(r),
      onTrash: () => c.bulkTrash([r.siteKey]),
    );
  }

  Future<void> _toggleOneDisable(SiteCheckResult r) async {
    final site = SiteController.to;
    if (site.isSiteDisabled(r.siteKey)) {
      site.enableSites([r.siteKey]);
      SmartDialog.showToast('已启用「${r.siteName}」');
    } else {
      await c.bulkDisable([r.siteKey]);
    }
    setState(() {});
  }

  // ============ 多选底栏（屏④） ============

  Widget _bottomBar() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        // 底部垫系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 用户实锤
        // 操作栏被虚拟键遮挡）：栏体背景仍延伸贴屏底、按钮行垫高到安全区
        padding: EdgeInsets.fromLTRB(
            12, 10, 12, 12 + MediaQuery.paddingOf(context).bottom),
        decoration: BoxDecoration(
          color: AppColors.bgSurface,
          border: Border(top: BorderSide(color: AppColors.border)),
        ),
        child: Obx(() {
          final n = c.selected.length;
          return Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: n == 0
                      ? null
                      : () => c.bulkDisable(c.selected.toList()),
                  child: const Text('禁用所选', style: TextStyle(fontSize: 12.5)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton(
                  onPressed: n == 0
                      ? null
                      : () => c.bulkEnable(c.selected.toList()),
                  child: const Text('启用所选', style: TextStyle(fontSize: 12.5)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.tonal(
                  style: FilledButton.styleFrom(
                    foregroundColor: AppColors.danger,
                    backgroundColor: AppColors.danger.withValues(alpha: 0.10),
                  ),
                  onPressed: n == 0
                      ? null
                      : () => c.bulkTrash(c.selected.toList()),
                  child: const Text(
                    '删除 · 进回收站',
                    style: TextStyle(fontSize: 12.5),
                  ),
                ),
              ),
            ],
          );
        }),
      ),
    );
  }

  BoxDecoration _cardDeco() => BoxDecoration(
    color: AppColors.bgSurface,
    border: Border.all(color: AppColors.border),
    borderRadius: BorderRadius.circular(14),
  );

  Widget _chip({
    required String label,
    required int count,
    required bool on,
    required VoidCallback onTap,
    required String actionId,
  }) => DsFocusable(
    showBadge: false,
    borderRadius: 17,
    onActivate: onTap,
    child: GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
        decoration: BoxDecoration(
          color: on ? AppColors.primary : AppColors.bgSurface,
          border: Border.all(color: on ? AppColors.primary : AppColors.border),
          borderRadius: BorderRadius.circular(17),
        ),
        child: Text(
          '$label $count',
          style: TextStyle(
            fontSize: 12.5,
            color: on ? Colors.white : AppColors.text2,
            fontWeight: on ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    ),
  );

  Widget _seg(String label, bool on, VoidCallback onTap, String actionId) =>
      DsFocusable(
        showBadge: false,
        borderRadius: 9,
        onActivate: onTap,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 7),
            decoration: BoxDecoration(
              color: on ? AppColors.bgSurface : AppColors.bgHover,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                color: on ? AppColors.text1 : AppColors.text2,
                fontWeight: on ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      );

  Widget _paramChip(String label) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
    decoration: BoxDecoration(
      color: AppColors.bgSurface,
      border: Border.all(color: AppColors.border),
      borderRadius: BorderRadius.circular(9),
    ),
    child: Text(label, style: TextStyle(fontSize: 11, color: AppColors.text2)),
  );
}

// ============ 单源行 ============

/// 接口分组头（2.2.10）：组标题样式（绿条 + 12px 加粗绿字）+ 分类小字 +
/// 右侧计数（失效数标红 / 部分标 amber）+ 收起/展开 chevron；点按收起/展开本组。
class _GroupHeader extends StatelessWidget {
  const _GroupHeader({
    super.key,
    required this.name,
    required this.cat,
    required this.count,
    required this.expanded,
    required this.onToggle,
    required this.onCheck,
  });

  final String name;
  final String cat;
  final ({String head, String tail, String tailKind}) count;
  final bool expanded;
  final VoidCallback onToggle;

  /// 组检测回调（2.2.13：只测这一组；检测中为 null——钮置灰不可点，
  /// 占位不变，布局不跳）。
  final VoidCallback? onCheck;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tailColor = switch (count.tailKind) {
      'dead' => AppColors.danger,
      'partial' => AppColors.warning,
      _ => AppColors.text3,
    };
    return DsFocusable(
      showBadge: false,
      borderRadius: 8,
      onActivate: onToggle,
      child: InkWell(
        onTap: onToggle,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
          child: Row(
            children: [
              Container(
                width: 4,
                height: 14,
                decoration: BoxDecoration(
                  color: cs.primary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  name,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (cat.isNotEmpty) ...[
                const SizedBox(width: 5),
                Text(
                  '· $cat',
                  style: TextStyle(fontSize: 13, color: AppColors.text3),
                ),
              ],
              const Spacer(),
              Text.rich(
                TextSpan(
                  style: TextStyle(fontSize: 13, color: AppColors.text3),
                  children: [
                    TextSpan(text: count.head),
                    TextSpan(
                      text: count.tail,
                      style: TextStyle(
                        color: tailColor,
                        fontWeight: count.tailKind == 'ok'
                            ? null
                            : FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 组检测钮（2.2.13）：内层手势优先于外层 InkWell 的展开/收起，
              // 点钮只测组、不展开组；检测中置灰占位，布局不跳。
              GestureDetector(
                onTap: onCheck,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: onCheck == null ? AppColors.text3 : cs.primary,
                    ),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Text(
                    '检测',
                    style: TextStyle(
                      fontSize: 11,
                      color:
                          onCheck == null ? AppColors.text3 : cs.primary,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                expanded
                    ? Icons.keyboard_arrow_down
                    : Icons.chevron_right,
                size: 16,
                color: AppColors.text3,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SiteRow extends StatelessWidget {
  const _SiteRow({
    super.key,
    required this.result,
    required this.expanded,
    required this.selected,
    required this.multiselect,
    required this.disabled,
    required this.isChecking,
    required this.onToggleExpand,
    required this.onLongPress,
    required this.onToggleSelect,
    required this.onRecheck,
    required this.onToggleDisable,
    required this.onTrash,
  });

  final SiteCheckResult result;
  final bool expanded;
  final bool selected;
  final bool multiselect;
  final bool disabled;

  /// 检测进行中（2.2.14：pending 行据此写「待检测」或「未检测」）。
  final bool isChecking;
  final VoidCallback onToggleExpand;
  final VoidCallback onLongPress;
  final VoidCallback onToggleSelect;
  final VoidCallback onRecheck;
  final VoidCallback onToggleDisable;
  final VoidCallback onTrash;

  (String, Color) _markOf(
    String v,
    Color ok,
    Color warn,
    Color bad,
    Color na,
    Color text3,
  ) => switch (v) {
    SiteVerdict.healthy => ('✓', ok),
    SiteVerdict.partial => ('!', warn),
    SiteVerdict.dead => ('✗', bad),
    SiteVerdict.notSupported => ('–', na),
    SiteVerdict.checking => ('…', text3),
    _ => ('', text3),
  };

  @override
  Widget build(BuildContext context) {
    final checking =
        result.verdict == SiteVerdict.pending ||
        result.verdict == SiteVerdict.checking;
    final mark = _markOf(
      result.verdict,
      AppColors.success,
      AppColors.warning,
      AppColors.danger,
      AppColors.text3,
      AppColors.text3,
    );
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        border: Border.all(
          color: selected ? AppColors.primary : AppColors.border,
          width: selected ? 1.5 : 1,
        ),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        children: [
          DsFocusable(
            showBadge: false,
            borderRadius: 14,
            onActivate: multiselect
                ? onToggleSelect
                : (checking ? onToggleExpand : onToggleExpand),
            onLongPressActivate: onLongPress,
            child: InkWell(
              onLongPress: onLongPress,
              onTap: onToggleExpand,
              borderRadius: BorderRadius.circular(14),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    if (multiselect)
                      GestureDetector(
                        onTap: onToggleSelect,
                        child: Icon(
                          selected
                              ? Icons.check_box
                              : Icons.check_box_outline_blank,
                          size: 20,
                          color: selected ? AppColors.primary : AppColors.text3,
                        ),
                      )
                    else if (checking)
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    else
                      Text(
                        mark.$1,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: mark.$2,
                        ),
                      ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  result.siteName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: disabled
                                        ? AppColors.text3
                                        : AppColors.text1,
                                    decoration: disabled
                                        ? TextDecoration.lineThrough
                                        : null,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              _badge(
                                result.siteType,
                                _badgeColor(result.siteType),
                              ),
                              if (result.slow) _badge('慢', AppColors.warning),
                              if (disabled) _badge('已禁用', AppColors.text3),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _subtitle(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: AppColors.text3,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (result.costMs > 0)
                      Text(
                        '${(result.costMs / 1000).toStringAsFixed(1)}s',
                        style: TextStyle(fontSize: 11, color: AppColors.text2),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (expanded) _stepsPanel(),
        ],
      ),
    );
  }

  String _subtitle() {
    // pending 行：检测中是「待检测」，闲时没测过是「未检测」（2.2.14）。
    if (result.verdict == SiteVerdict.pending) {
      return isChecking ? '待检测' : '未检测';
    }
    if (result.verdict == SiteVerdict.checking) return '检测中…';
    if (result.verdict == SiteVerdict.notSupported) return '引擎未装 · 秒回不烧超时';
    final firstError = result.steps
        .firstWhereOrNull((s) => s.error != null)
        ?.error;
    final summary =
        '${result.okSteps}/${result.totalSteps} · ${_verdictText(result.verdict)}';
    return firstError == null ? summary : '$summary · $firstError';
  }

  String _verdictText(String v) => switch (v) {
    SiteVerdict.healthy => '可用',
    SiteVerdict.partial => '部分可用',
    SiteVerdict.dead => '失效',
    SiteVerdict.notSupported => '引擎未装',
    _ => '',
  };

  Color _badgeColor(String type) => switch (type) {
    't4' => AppColors.primary,
    'cms0' || 'cms1' => AppColors.success,
    'py' || 'qjs' || 'dr3' || 'dr2' => const Color(0xFF8A4FBF),
    _ => AppColors.text2,
  };

  Widget _badge(String text, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(5),
    ),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 9.5,
        fontWeight: FontWeight.w600,
        color: color,
      ),
    ),
  );

  /// 四步明细面板（每步 ok/耗时/条数/错误/跳过/playable）+ 行内操作
  Widget _stepsPanel() {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.bgApp,
        border: Border(
          top: BorderSide(color: AppColors.border, style: BorderStyle.solid),
        ),
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(14)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (result.steps.isEmpty)
            Text(
              '无步骤数据',
              style: TextStyle(fontSize: 11.5, color: AppColors.text3),
            )
          else
            for (final s in result.steps)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: [
                    SizedBox(
                      width: 38,
                      child: Text(
                        _stepName(s.step),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text1,
                        ),
                      ),
                    ),
                    if (s.skipped != null)
                      Expanded(
                        child: Text(
                          s.skipped == '容错通过' ? '✓ 容错通过' : '－ 跳过：${s.skipped}',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: s.skipped == '容错通过'
                                ? AppColors.success
                                : AppColors.text3,
                          ),
                        ),
                      )
                    else ...[
                      Text(
                        s.ok ? '✓' : '✗',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: s.ok ? AppColors.success : AppColors.danger,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          [
                            if (s.step == 'home') '${s.items} 个分类',
                            if (s.step == 'category') '${s.items} 条',
                            if (s.step == 'detail')
                              '${s.items} 集${s.playable == true ? ' · 可播✓（不计分）' : ''}',
                            if (s.step == 'search') '${s.items} 条',
                            if (s.step == 'play') s.ok ? '返回直链（不计分）' : '无直链',
                            if (s.error != null) s.error!,
                          ].join(' '),
                          style: TextStyle(
                            fontSize: 11.5,
                            color: s.ok ? AppColors.text2 : AppColors.danger,
                          ),
                        ),
                      ),
                    ],
                    if (s.costMs > 0)
                      Text(
                        '${(s.costMs / 1000).toStringAsFixed(1)}s',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: AppColors.text3,
                        ),
                      ),
                  ],
                ),
              ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            children: [
              ActionChip(
                visualDensity: VisualDensity.compact,
                label: const Text('重测', style: TextStyle(fontSize: 11.5)),
                onPressed: onRecheck,
              ),
              ActionChip(
                visualDensity: VisualDensity.compact,
                label: Text(
                  disabled ? '启用' : '禁用',
                  style: const TextStyle(fontSize: 11.5),
                ),
                onPressed: onToggleDisable,
              ),
              ActionChip(
                visualDensity: VisualDensity.compact,
                label: const Text('删除', style: TextStyle(fontSize: 11.5)),
                onPressed: onTrash,
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _stepName(String s) => switch (s) {
    'home' => '首页',
    'category' => '分类',
    'detail' => '详情',
    'search' => '搜索',
    'play' => '播放',
    _ => s,
  };
}
