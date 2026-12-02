import 'package:ds_player/common/density.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/live/live_page.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/t4/epg_service.dart';
import 'package:ds_player/services/t4/live_profiles.dart';
import 'package:ds_player/services/t4/live_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

// 审计 A 范式（queue_sheet）：函数体守卫覆盖 UI 手势/UiActions/adb
// 三条通道防重复叠加（悬浮层/barrier 挡不住重复入口）
bool _showing = false;

/// 电视设置弹窗（2026-10-16 用户需求：免于「跑设置页改源再回来」）：
/// 切源（手动地址 + 接口 lives 全列表，选中即切）+ 管理入口（增删改/排序/
/// EPG 地址仍在设置页源管理，深链兜底）
Future<void> showLiveSettingsSheet(BuildContext context) {
  if (_showing) return Future.value();
  _showing = true;
  return showAppSheetBox<void>(
    context,
    backgroundColor: AppColors.bgSurface,
    builder: (context) => const _LiveSettingsSheet(),
  ).whenComplete(() => _showing = false);
}

class _LiveSettingsSheet extends StatefulWidget {
  const _LiveSettingsSheet();

  @override
  State<_LiveSettingsSheet> createState() => _LiveSettingsSheetState();
}

class _LiveSettingsSheetState extends State<_LiveSettingsSheet> {
  int _tab = 0; // 0=切换电视源 1=EPG 设置

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('live_settings', {
      'live_settings.tab.0': () => setState(() => _tab = 0),
      'live_settings.tab.1': () => setState(() => _tab = 1),
      'live_settings.manage': _openManage,
      'live_settings.refresh': _refreshSource,
      'live_settings.follow.default': _followDefault,
      'live_settings.epg.preset.0': () => _pickEpgPreset(0),
      'live_settings.epg.preset.1': () => _pickEpgPreset(1),
      'live_settings.epg.preset.2': () => _pickEpgPreset(2),
      'live_settings.epg.preset.3': () => _pickEpgPreset(3),
      'live_settings.epg.custom': _editCustomEpg,
      'live_settings.epg.follow': () =>
          setState(() => _toggleFollow(!Pref.epgFollowInterface)),
      for (var i = 0; i < 8; i++)
        'live_settings.epg.apply.$i': () => _applyAt(i),
      for (var i = 0; i < 16; i++)
        'live_settings.source.$i': () => _pickAt(i),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('live_settings');
    super.dispose();
  }

  LiveController get c => LiveController.to;

  /// EPG 预置源（0=51zmt 逐频道[默认] / 1=51zmt 全量 / 2=112114[备选] /
  /// 3=本机自建服务[epg-tool 插件包，装后自动起 php -S]）
  static const _epgPresets = <({String label, String desc, String url})>[
    (
      label: '老张EPG 逐频道（推荐）',
      desc: '51zmt DIYP 接口，实测直连稳定；带后缀频道名自动清名重试兼容',
      url: Pref.kEpg51zmtDiyp,
    ),
    (
      label: '老张EPG 全量',
      desc: '51zmt 全量 XMLTV（gzip，101 频道央视/卫视，三级匹配对表）',
      url: Pref.kEpg51zmtFull,
    ),
    (
      label: '本机自建服务',
      desc: '本机自建「EPG 节目单服务」（iptv-tool 裁剪版，需 php 运行时）：'
          '本地 SQLite 缓存 6 小时自刷新，不依赖外部站点',
      url: Pref.kEpgLocalService,
    ),
    (
      label: '112114 逐频道',
      desc: 'TVBox 生态最常用；部分网络直连不通（实测当贝盒子超时），备选',
      url: Pref.kEpg112114,
    ),
  ];

  /// 切换全局 EPG 兜底源（写 Pref.epgGlobalUrl）→ 清当前频道 EPG 重载
  Future<void> _pickEpgPreset(int i) async {
    if (i >= _epgPresets.length) return;
    Pref.epgGlobalUrl = _epgPresets[i].url;
    Get.back<void>();
    await c.reloadSourceSelection(); // 清源重载 → EPG 按新兜底重拉
    SmartDialog.showToast('已切换 EPG 源：${_epgPresets[i].label}');
  }

  /// 选手动/接口源：写对应存储键（手动→customLiveUrl；接口→defaultLiveUrl
  /// 且清自定义启用）→ 关弹窗 → 重选源重载（_init 按优先级重选，语义与
  /// 设置页源管理的两个键一一对应）
  Future<void> _pickAt(int i) async {
    final sources = c.allSources();
    if (i >= sources.length) return;
    final src = sources[i];
    final isManual = LiveProfiles.list().any((p) => p.url == src.url);
    if (isManual) {
      LiveProfiles.activate(src.url);
    } else {
      LiveProfiles.setDefaultUrl(src.url);
      LiveProfiles.activate('');
    }
    Get.back<void>();
    await c.reloadSourceSelection();
    SmartDialog.showToast(
        c.error.value.isEmpty ? '已切换电视源：${src.name}' : c.error.value);
  }

  /// 切回「接口默认」（清自定义启用；defaultLiveUrl 保持原选择）
  Future<void> _followDefault() async {
    LiveProfiles.activate('');
    Get.back<void>();
    await c.reloadSourceSelection();
    SmartDialog.showToast('已切回接口默认电视源');
  }

  Future<void> _refreshSource() async {
    Get.back<void>();
    await c.reload();
    SmartDialog.showToast(c.error.value.isEmpty ? '电视源已刷新' : c.error.value);
  }

  void _openManage() {
    Get
      ..back<void>()
      ..toNamed(Routes.settings, arguments: 0); // 源管理 tab
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.66,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
              child: Row(
                children: [
                  Text('电视设置',
                      style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface)),
                  const Spacer(),
                  // TV 焦点（2026-10-16 弹层焦点审计）：裸 IconButton 不在
                  // DsFocusable 体系内，遥控遍历会跳过——同上包宿主
                  DsFocusable(
                    showBadge: false,
                    borderRadius: 10,
                    onActivate: _refreshSource,
                    child: IconButton(
                      tooltip: '刷新电视源',
                      icon: const Icon(Icons.refresh, size: 20),
                      onPressed: _refreshSource,
                    ),
                  ),
                ],
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('切换生效电视源 / 配置 EPG 节目单兜底源',
                    style: TextStyle(fontSize: 11)),
              ),
            ),
            // 分段：切换电视源 / EPG 设置
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: [
                  for (final (i, label) in const [
                    (0, '切换电视源'),
                    (1, 'EPG 设置'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      // TV 焦点（2026-10-16 审计）：裸 ChoiceChip 无焦点视觉
                      // 且被遥控遍历跳过——DsFocusable 宿主 + OK 切 tab
                      child: DsFocusable(
                        showBadge: false,
                        borderRadius: 10,
                        onActivate: () => setState(() => _tab = i),
                        child: ChoiceChip(
                          label: Text(label,
                              style: const TextStyle(fontSize: 12)),
                          selected: _tab == i,
                          onSelected: (_) => setState(() => _tab = i),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(child: _tab == 0 ? _sourceList() : _epgList()),
          ],
        ),
      ),
    );
  }

  /// EPG 设置页（2026-10-16 批次；2026-10-16 第二批补接口 EPG 可见性）：
  /// ①「当前接口的 EPG」卡——直显电视源自带的 epg 地址（点播接口下发 /
  /// 手动地址表单所配）与 m3u url-tvg 提取值，可一键切换「用接口的」；
  /// ②跟随开关——关 = 忽略接口自带 EPG 仅用所选源；
  /// ③全局兜底源预置（含自定义输入）
  Widget _epgList() {
    final current = Pref.epgGlobalUrl;
    final isPreset = _epgPresets.any((p) => p.url == current);
    final srcEpg = c.activeSource?.epg ?? '';
    final m3uEpg = c.m3uEpgUrl;
    final follow = Pref.epgFollowInterface;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        // ① 当前接口的 EPG（Q2 核心：接口下发地址可见可切）
        _interfaceEpgCard(srcEpg: srcEpg, m3uEpg: m3uEpg, follow: follow),
        const SizedBox(height: 10),
        // ② 跟随开关
        _followToggle(follow),
        const SizedBox(height: 12),
        Text('全局兜底源（接口 EPG 缺失/失效时自动使用）',
            style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Theme.of(context).colorScheme.onSurface)),
        const SizedBox(height: 6),
        for (var i = 0; i < _epgPresets.length; i++)
          _epgTile(_epgPresets[i], i,
              selected: current == _epgPresets[i].url),
        if (!isPreset && current.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('当前：自定义源（$current）',
                style: TextStyle(fontSize: 11, color: AppColors.text3)),
          ),
        if (current.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('当前：已关闭全局兜底（仅用接口/url-tvg 的 EPG）',
                style: TextStyle(fontSize: 11, color: AppColors.warning)),
          ),
        const SizedBox(height: 4),
        _customEpgTile(current),
        const SizedBox(height: 6),
        const Text(
          '说明：逐频道接口按需拉取（打开频道时才请求，省流量）；全量表一次拉全'
          '后本地对表。本地缓存当日有效、6 小时自动刷新；某地址连续失败会自动'
          '熔断 30 分钟（期间用旧缓存兜底，不再拖慢切台），到期自动重试。',
          style: TextStyle(fontSize: 11, height: 1.6),
        ),
        const SizedBox(height: 6),
        _manageTile(),
      ],
    );
  }

  /// ① 接口 EPG 卡：显真相 + 失效警示（Q2 + Q3 的可观测面）。
  /// 2026-10-16 第二批修订（用户实锤）：准确区分来源——当前源是**手动地址**
  /// 时明确「手动源未配 epg」，不能笼统说「接口未提供」（点播接口的 lives
  /// 里可能有 epg，只是当前没用它）；并列出台面上「接口 lives 下发的 EPG
  /// 地址」清单（可一键套用到当前手动源）
  Widget _interfaceEpgCard(
      {required String srcEpg,
      required String m3uEpg,
      required bool follow}) {
    final cs = Theme.of(context).colorScheme;
    final hasAny = srcEpg.isNotEmpty || m3uEpg.isNotEmpty;
    final cooling = (srcEpg.isNotEmpty && EpgService.isCoolingUrl(srcEpg)) ||
        (m3uEpg.isNotEmpty && EpgService.isCoolingUrl(m3uEpg));
    final isManual = LiveProfiles.list().any((p) => p.url == c.activeSource?.url);
    // 接口 lives 清单（含 epg 的条目；手动源场景的「套用」数据源）
    final interfaceLives = LiveSource.allFromConfig()
        .where((s) => s.epg.isNotEmpty)
        .toList();
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(Ds.r3),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.cloud_outlined, size: 16, color: cs.primary),
              const SizedBox(width: 6),
              Text('当前生效源的 EPG',
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface)),
              const Spacer(),
              if (cooling)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: AppColors.warning.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text('已熔断·用兜底',
                      style: TextStyle(
                          fontSize: 10, color: AppColors.warning)),
                )
              else if (hasAny)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: AppColors.success.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text('已检测到',
                      style: TextStyle(
                          fontSize: 10, color: AppColors.success)),
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (srcEpg.isNotEmpty)
            _kvLine(isManual ? '手动地址所配 EPG' : '接口下发 EPG', srcEpg)
          else
            _kvLine(
                isManual ? '手动地址所配 EPG' : '接口下发 EPG',
                isManual
                    ? '未配置（可在 设置→源管理 编辑该地址补填，'
                        '或点下方接口地址一键套用）'
                    : '未提供（该接口的 lives 未带 epg 字段）'),
          if (m3uEpg.isNotEmpty) _kvLine('m3u 头 url-tvg', m3uEpg),
          if (!hasAny)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('将直接使用下方全局兜底源',
                  style: TextStyle(fontSize: 11, color: AppColors.text3)),
            ),
          if (hasAny && follow)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '当前生效顺序：本源 EPG → 全局兜底（本源失效自动降级）',
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
            ),
          // 接口 lives 下发的 EPG 清单（手动源场景的一键套用来源）
          if (isManual && interfaceLives.isNotEmpty) ...[
            const Divider(height: 16),
            Text('点播接口的电视源（lives）下发的 EPG：',
                style: TextStyle(fontSize: 11, color: AppColors.text3)),
            const SizedBox(height: 4),
            for (final s in interfaceLives)
              _applyEpgTile(s, c.activeSource?.url ?? ''),
          ],
        ],
      ),
    );
  }

  /// 「套用该接口 EPG 到当前手动源」行（点按写入手动条目 epg 并重载）
  Widget _applyEpgTile(LiveSource s, String manualUrl) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 10,
        onActivate: () => _applyEpg(s),
        child: Material(
          color: cs.primary.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(Ds.r3),
          child: InkWell(
            borderRadius: BorderRadius.circular(Ds.r3),
            onTap: () => _applyEpg(s),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                children: [
                  Icon(Icons.content_copy, size: 14, color: cs.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('套用「${s.name}」的 EPG',
                            style: TextStyle(
                                fontSize: 11.5, color: cs.primary)),
                        Text(s.epg,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 10, color: AppColors.text3)),
                      ],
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

  /// 套用接口 lives 的 EPG 到当前手动源条目（LiveProfiles.updateEpg →
  /// refreshActiveSourceConfig 重读内存源 + 重挂 EPG；_source 是启动副本，
  /// 只改存储不重读卡片不会变——真机实锤）
  void _applyEpg(LiveSource s) {
    final url = c.activeSource?.url ?? '';
    if (url.isEmpty) return;
    LiveProfiles.updateEpg(url, s.epg);
    c.refreshActiveSourceConfig();
    setState(() {});
    SmartDialog.showToast('已套用「${s.name}」的 EPG 到当前电视源');
  }

  /// 套用第 i 个接口 lives 的 EPG（UiActions 直驱口，与 [_applyEpg] 同实现）
  void _applyAt(int i) {
    final list = LiveSource.allFromConfig()
        .where((s) => s.epg.isNotEmpty)
        .toList();
    if (i >= list.length) return;
    _applyEpg(list[i]);
  }

  /// 跟随开关切换（UiActions 直驱口）
  void _toggleFollow(bool v) {
    Pref.epgFollowInterface = v;
    c.reloadEpg();
    setState(() {});
    SmartDialog.showToast(v ? '已开启跟随电视源 EPG' : '已改用所选源');
  }

  Widget _kvLine(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$label：',
              style: TextStyle(fontSize: 11, color: AppColors.text3)),
          Expanded(
            child: Text(value,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11)),
          ),
        ],
      ),
    );
  }

  /// ② 跟随开关：关 = 忽略电视源自带 EPG（用户显式只用下方源）。
  /// **焦点宿主必须是 DsFocusable**（2026-10-16 真机实锤：裸 SwitchListTile
  /// 不在本体系内——D-pad 遍历直接跳过它、焦点链无描边无徽标，遥控拿不到）；
  /// 开关本体走装饰显示（真 Switch 置 onChanged:null 会整枚置灰误导，
  /// 阅读器设置面板 _ToggleRow 同款范式）；OK/点击 = 整行切换
  Widget _followToggle(bool follow) {
    final cs = Theme.of(context).colorScheme;
    return DsFocusable(
      showBadge: false,
      borderRadius: 10,
      onActivate: () => _toggleFollow(!follow),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(Ds.r3),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('跟随电视源的 EPG',
                      style: TextStyle(fontSize: 12.5)),
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      follow
                          ? '优先用电视源自带的 EPG（接口下发 / 手动地址所配），失效自动降级到全局兜底'
                          : '忽略电视源自带地址，只用下方所选源',
                      style: const TextStyle(fontSize: 10.5, height: 1.4),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            // 装饰开关（自绘两态；不参与焦点，触点归整行）
            Container(
              width: 40,
              height: 22,
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                color: follow ? cs.primary : cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(11),
              ),
              child: AnimatedAlign(
                duration: const Duration(milliseconds: 150),
                alignment:
                    follow ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    color: follow ? cs.onPrimary : cs.onSurfaceVariant,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 自定义 EPG 源（Q2：用户可填任意与接口一致的地址或别的服务）
  Widget _customEpgTile(String current) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 10,
        onActivate: _editCustomEpg,
        child: Material(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(Ds.r3),
          child: InkWell(
            borderRadius: BorderRadius.circular(Ds.r3),
            onTap: _editCustomEpg,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              child: Row(
                children: [
                  Icon(Icons.edit_note, size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '自定义 EPG 地址…',
                      style: TextStyle(fontSize: 13, color: cs.primary),
                    ),
                  ),
                  Icon(Icons.chevron_right, size: 18, color: cs.primary),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 自定义地址编辑（对话框输入；支持 `{name}`/`{id}`/`{date}` 占位符；
  /// 空串 = 可保存为「关闭兜底」）
  Future<void> _editCustomEpg() async {
    final ctrl = TextEditingController(text: Pref.epgGlobalUrl);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('自定义 EPG 地址', style: TextStyle(fontSize: 15)),
        content: sheetScrollBody(
          ctx,
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                maxLines: 2,
                minLines: 1,
                style: const TextStyle(fontSize: 12.5),
                decoration: const InputDecoration(
                  hintText: 'https://…/epg?ch={name}&date={date}\n'
                      '或全量 XMLTV：https://…/e.xml.gz',
                  hintStyle: TextStyle(fontSize: 11.5),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '支持占位符：{name}/{id}=频道名或 tvg 标识、{date}=当天日期。'
                '留空保存 = 关闭全局兜底源。',
                style: TextStyle(fontSize: 10.5, height: 1.5),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (v == null) return;
    Pref.epgGlobalUrl = v;
    c.reloadEpg();
    setState(() {});
    SmartDialog.showToast(v.trim().isEmpty ? '已关闭全局兜底源' : '已更新 EPG 源');
  }

  Widget _epgTile(
      ({String label, String desc, String url}) p, int i,
      {required bool selected}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 10,
        onActivate: () => _pickEpgPreset(i),
        child: Material(
          color: selected ? cs.primary.withValues(alpha: 0.10) : cs.surface,
          borderRadius: BorderRadius.circular(Ds.r3),
          child: InkWell(
            borderRadius: BorderRadius.circular(Ds.r3),
            onTap: () => _pickEpgPreset(i),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              child: Row(
                children: [
                  Icon(
                    selected
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                    size: 18,
                    color: selected ? cs.primary : AppColors.text3,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          p.label,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight:
                                selected ? FontWeight.w600 : FontWeight.w400,
                            color: selected ? cs.primary : cs.onSurface,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(p.desc,
                              style: const TextStyle(fontSize: 10.5)),
                        ),
                      ],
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

  Widget _sourceList() {
    final sources = c.allSources();
    if (sources.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('当前接口未提供电视源',
                style: TextStyle(fontSize: 12, color: AppColors.text3)),
            const SizedBox(height: 10),
            _manageTile(),
          ],
        ),
      );
    }
    final activeUrl = LiveProfiles.activeUrl.trim();
    final defaultUrl = LiveProfiles.defaultUrl;
    final manualCount = LiveProfiles.list().length;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        // 手动地址启用中 → 提供「切回接口默认」项
        if (activeUrl.isNotEmpty) _followDefaultTile(),
        for (var i = 0; i < sources.length; i++)
          _sourceTile(sources[i], i, activeUrl, defaultUrl, manualCount),
        const SizedBox(height: 6),
        _manageTile(),
      ],
    );
  }

  Widget _followDefaultTile() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 10,
        onActivate: _followDefault,
        child: Material(
          color: AppColors.bgSurface,
          borderRadius: BorderRadius.circular(Ds.r3),
          child: InkWell(
            borderRadius: BorderRadius.circular(Ds.r3),
            onTap: _followDefault,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              child: Row(
                children: [
                  // AppColors 令牌非 const getter，不能进 const 构造
                  // ignore: prefer_const_constructors
                  Icon(Icons.settings_remote,
                      size: 18, color: AppColors.text3),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text('切回接口默认电视源',
                        style: TextStyle(fontSize: 13)),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _sourceTile(LiveSource src, int i, String activeUrl, String defaultUrl,
      int manualCount) {
    final isManual = i < manualCount;
    // 选中态：手动条目 = customLiveUrl 命中；接口条目 = 无手动启用 且
    // （defaultLiveUrl 命中；空 = 第一条接口源）
    final selected = isManual
        ? activeUrl == src.url
        : activeUrl.isEmpty &&
            (defaultUrl == src.url ||
                (defaultUrl.isEmpty && i == manualCount));
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 10,
        onActivate: () => _pickAt(i),
        child: Material(
          color: selected ? cs.primary.withValues(alpha: 0.10) : cs.surface,
          borderRadius: BorderRadius.circular(Ds.r3),
          child: InkWell(
            borderRadius: BorderRadius.circular(Ds.r3),
            onTap: () => _pickAt(i),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              child: Row(
                children: [
                  Icon(
                    selected
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                    size: 18,
                    color: selected ? cs.primary : AppColors.text3,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          src.name.isEmpty ? src.url : src.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight:
                                selected ? FontWeight.w600 : FontWeight.w400,
                            color: selected ? cs.primary : cs.onSurface,
                          ),
                        ),
                        if (src.epg.isNotEmpty)
                          Text('EPG ✓',
                              style: TextStyle(
                                  fontSize: 10, color: AppColors.text3)),
                      ],
                    ),
                  ),
                  Text(isManual ? '手动' : '接口',
                      style:
                          TextStyle(fontSize: 10, color: AppColors.text3)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _manageTile() {
    final cs = Theme.of(context).colorScheme;
    return DsFocusable(
      showBadge: false,
      borderRadius: 10,
      onActivate: _openManage,
      child: Material(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(Ds.r3),
        child: InkWell(
          borderRadius: BorderRadius.circular(Ds.r3),
          onTap: _openManage,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              children: [
                Icon(Icons.tune, size: 18, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('管理电视源（增删改 / 排序 / EPG 地址）',
                      style: TextStyle(fontSize: 13, color: cs.primary)),
                ),
                Icon(Icons.chevron_right, size: 18, color: cs.primary),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
