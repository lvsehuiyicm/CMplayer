import 'dart:convert' show utf8;
import 'dart:io' show Directory, File;

import 'package:collection/collection.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/common/focus/tv_menu_anchor.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;
import 'package:ds_player/pages/shared/home_site_feed.dart';
import 'package:ds_player/pages/shared/site_picker_sheet.dart';
import 'package:ds_player/utils/storage_pref.dart' show Pref;
import 'package:ds_player/pages/live/live_page.dart';
import 'package:ds_player/services/drpy3/drpy3_source_store.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/pages/settings/manual_source_dialog.dart'
    show showManualSourceDialog;
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/site/zip_pack_import.dart';
import 'package:ds_player/services/py_plugin/folder_import.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/qjs_plugin/qjs_source_store.dart';
import 'package:ds_player/services/gateway/push_inbox.dart'
    show PendingSitePreset;
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/cms_client.dart';
import 'package:ds_player/services/t4/live_profiles.dart';
import 'package:ds_player/services/t4/live_service.dart' show LiveSource;
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/drpy3/drpy3_service.dart' show Drpy3Service;
import 'package:ds_player/services/site/site_checker.dart' show SiteCheckReport;
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/site_backup.dart';
import 'package:ds_player/utils/site_trash.dart' show SiteTrash;
import 'package:ds_player/utils/storage_key.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:flutter/services.dart'
    show rootBundle, Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';

/// 源管理（含「接口配置」多 profile 分组）
class SiteManageTab extends StatefulWidget {
  const SiteManageTab({super.key});

  @override
  State<SiteManageTab> createState() => _SiteManageTabState();
}

class _SiteManageTabState extends State<SiteManageTab> {
  final SiteController site = SiteController.to;

  /// 站点列表懒加载开关：进入源管理默认不渲染全量源列表（两百余个
  /// Card+ListTile 一次性构建卡 UI，且大部分时候不查看），点「源列表」
  /// 按钮才挂载（docs/infra/IMAGE-PY-PERF-DEV-PLAN.md 同源性能思路：重活压到
  /// 用户真正需要时才发生）
  bool _showSiteList = false;

  /// 手动源列表折叠开关（2026-09-20 用户拍板：同接口源懒加载语义，默认
  /// 折叠——源多了打开页即全量 build 卡）
  bool _showManualList = false;

  /// 接口默认电视源的 lives 子列表展开开关（multi 才显示切换钮）
  bool _showDefaultLiveList = false;

  /// 在线接口卡展开/收起（2.1.34）：默认展开
  bool _onlineExpanded = false;

  /// 本地包接口卡展开/收起（2.2.2）：默认展开
  bool _localExpanded = false;

  /// 文件夹接口卡展开/收起（2.2.3）：默认展开
  bool _folderExpanded = false;

  /// 单源接口卡展开/收起（2.2.4）：默认展开
  bool _singleExpanded = false;

  /// 回收站条目数（「回收站 N」入口角标，SOURCE-CHECK-DESIGN §4.1；
  /// 删除/恢复动作后随 setState 重拉）
  int _trashCount = 0;

  Future<void> _reloadTrashCount() async {
    try {
      final n = await SiteTrash.count();
      if (mounted) setState(() => _trashCount = n);
    } catch (_) {}
  }

  Future<void> _openSourceCheck() async {
    await Get.toNamed(Routes.sourceCheck);
    _reloadTrashCount();
  }

  Future<void> _openTrash() async {
    await Get.toNamed(Routes.siteTrash);
    _reloadTrashCount();
  }

  /// 报告时间摘要（MM-DD HH:MM）
  static String _fmtReportTime(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    String p(int n) => n.toString().padLeft(2, '0');
    return '${p(t.month)}-${p(t.day)} ${p(t.hour)}:${p(t.minute)}';
  }

  /// 手动源区块搜索（docs/ui/SITE-MANUAL-SPLIT-DESIGN.md §4.4）：条目数
  /// 超过阈值才显示搜索框；名称/地址本地过滤，零请求
  static const int _manualSearchThreshold = 8;
  final _manualSearchCtrl = TextEditingController();
  String _manualQuery = '';

  /// 接口源区块搜索（2026-09-20 用户需求：同手动源同款搜索框；接口源
  /// 数量大，展开即常显）
  final _siteSearchCtrl = TextEditingController();
  String _siteQuery = '';

  @override
  void initState() {
    super.initState();
    // 真机自动化：手动添加对话框无坐标可点（自动化禁坐标铁律），按 id 注册
    UiActions.bindScope('site', {
      'site.add.manual': _showManualDialog,
      // TV 遥控确定性驱动（自动化禁坐标铁律）：列表展开/收起 + 电视默认
      // 源子列表展开（菜单键语义的自动化入口）
      'site.manual.toggle': () =>
          setState(() => _showManualList = !_showManualList),
      'site.site.toggle': () => setState(() => _showSiteList = !_showSiteList),
      'site.lives.default.expand': () =>
          setState(() => _showDefaultLiveList = !_showDefaultLiveList),
      // DR3 示例源一键释放（docs/DR3-PROBE-DESIGN.md 真机验收入口）
      'site.seed.dr3': _seedDr3Sample,
      // 源检测功能卡 + 回收站入口（SOURCE-CHECK-DESIGN §七）
      'siteman.check.entry': _openSourceCheck,
      'siteman.trash': _openTrash,
      // 在线接口卡（2.1.34）：+ 添加在线接口、展开/收起
      'site.online.add': _addProfile,
      'site.online.toggle': () =>
          setState(() => _onlineExpanded = !_onlineExpanded),
      // 本地包接口卡（2.2.2）：+ 从 sdcard 选本地配置、展开/收起
      'site.local.add': _addLocalProfile,
      'site.local.toggle': () =>
          setState(() => _localExpanded = !_localExpanded),
      // 文件夹接口卡（2.2.3）：+ 导入文件夹、展开/收起
      'site.folder.add': _addFolder,
      'site.folder.toggle': () =>
          setState(() => _folderExpanded = !_folderExpanded),
      // 单源接口卡（2.2.4）：+ 从手机任意位置导入单个源文件、展开/收起
      'site.single.add': _addSingleSource,
      'site.single.toggle': () =>
          setState(() => _singleExpanded = !_singleExpanded),
      // 电视源卡（2.2.31）：+ 添加电视文件（选 .m3u/.txt）
      'site.live.addfile': _addLiveProfileFromFile,
    });
    // 回收站角标（删除/恢复后随 setState 重拉）
    _reloadTrashCount();
    // 手机推送 do=setting 预填（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md §5.3）：
    // PushInbox 写入待填后跳本 tab，首帧后自动弹「接口配置·添加在线接口」
    // 对话框预填（2026-09-27 需求纠偏：推送的是整个接口配置而非单条手动源）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final preset = PendingSitePreset.consume();
      if (preset != null) _addProfile(preset);
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('site');
    _manualSearchCtrl.dispose();
    _siteSearchCtrl.dispose();
    super.dispose();
  }

  /// sourceType → 徽标文案（手动源卡，docs/ui/SITE-MANUAL-SPLIT-DESIGN.md §4.2）
  String _badgeOf(T4Site s) {
    switch (s.sourceType) {
      case 't4':
        return 'T4';
      case 'cms0':
        return 'CMS XML';
      case 'cms1':
        return 'CMS JSON';
      case 'py-online':
        return 'PY';
      case 'py-local':
        return 'PY·本地';
      case 'qjs-online':
        return 'QJS';
      case 'qjs-local':
        return 'JS·本地';
      case 'drpy3-online':
        return 'DR3';
      case 'drpy3-local':
        return 'DR3·本地';
      case 'jar-online':
        return 'JAR';
    }
    if (s.key.startsWith('dr2local_')) return 'DR2·本地';
    return s.sourceType.toUpperCase();
  }

  /// 保存的电视地址列表（共享层 LiveProfiles 单源，与电视页设置弹窗
  /// 同读写实现——2026-10-16 收敛防双源漂移）
  List<({String name, String url, String ua, String epg})> _liveProfiles() =>
      LiveProfiles.list();

  void _saveLiveProfiles(
    List<({String name, String url, String ua, String epg})> list,
  ) {
    LiveProfiles.save(list);
    _notifyLiveSourceChanged();
  }

  /// 当前启用的电视地址（空 = 接口默认）
  String get _activeLiveUrl => LiveProfiles.activeUrl;

  /// 首页内容源当前生效模式
  String get _homeModeEffective =>
      ProCatalog.homeSourceModeEffective(Pref.homeSourceMode);

  String _modeTitle(String mode) => switch (mode) {
        ProCatalog.homeSourceModeFollow => '跟随点播源',
        ProCatalog.homeSourceModeCustom => '自定义源',
        _ => mode,
      };

  String _modeSubtitle(String mode,
      {required T4Site? home, required bool fixed}) {
    switch (mode) {
      case ProCatalog.homeSourceModeFollow:
        return home == null
            ? '跟随点播当前源（当前未配置点播源）'
            : '跟随点播源（${home.name}），点播换源时首页同步切';
      case ProCatalog.homeSourceModeCustom:
        return fixed
            ? '固定为「${home?.name ?? '未配置'}」，点播换源不影响首页'
            : '选一个固定源（当前未指定，暂按跟随点播处理）';
      default:
        return '';
    }
  }

  /// 切换首页源模式。只在授权范围内可切（未授权时 UI 只有浏览器一项，
  /// 这里再兜一层防自动化/异常路径写入）
  void _setHomeMode(String? mode) {
    if (mode == null) return;
    if (!ProCatalog.homeSourceModes.contains(mode)) return;
    // 模式变了 = 首页语境变了：单一写入口（内部含 revision bump），
    // 再清首页快照让 HomeController 重判/重拉
    ProCatalog.setHomeSourceMode(mode);
    HomeSiteFeed.instance.invalidate();
    setState(() {});
    SmartDialog.showToast('首页源已切换为「${_modeTitle(mode)}」');
  }

  /// 接口默认电视源选择（接口 lives 多条时可选具体某条；空 = 第一条）
  String get _defaultLiveUrl => LiveProfiles.defaultUrl;

  /// 切换接口默认电视源（lives 子列表单选）
  void _pickDefaultLive(String url) {
    LiveProfiles.setDefaultUrl(url);
    if (_activeLiveUrl.isEmpty) {
      // 正在用接口默认：立即通知电视页重载
      _notifyLiveSourceChanged();
    }
    setState(() {});
    SmartDialog.showToast('接口默认电视源已切换，切到电视页生效');
  }

  /// 接口 lives 本地覆盖层读写（服务端下发的 ua/epg 不对时本地调整；
  /// 按 url 键控 {url:{ua,epg}}，ua/epg 清空 = 恢复下发值）
  Map<String, dynamic> _livesOverrides() => LiveProfiles.overrides();

  void _saveLivesOverride(String url, String ua, String epg) {
    LiveProfiles.saveOverride(url, ua, epg);
    _notifyLiveSourceChanged();
    setState(() {});
  }

  bool _livesOverridden(String url) => LiveProfiles.isOverridden(url);

  /// TV 遥控三点菜单统一形态（2026-09-27 用户 8 项反馈的 4/5/7 汇总修）。
  /// [anchor] = 三点钮/列表行（调用方接 OK 与菜单键到 toggle）
  Widget _tvMenuAnchor({
    required List<({String label, VoidCallback? onPressed})> menuChildren,
    required Widget Function(BuildContext, VoidCallback toggle) anchor,
    String? menuActionId,
  }) {
    return TvMenuAnchor(
      menuChildren: menuChildren,
      anchor: anchor,
      menuActionId: menuActionId,
    );
  }

  /// 接口电视源的 ⋮ 菜单（编辑本地调整 / 复制链接）
  Widget _livesMenuAnchor(
    BuildContext context,
    LiveSource s, {
    String? menuActionId,
  }) {
    return _tvMenuAnchor(
      menuActionId: menuActionId,
      menuChildren: [
        (
          label: '编辑（UA/EPG 本地调整）',
          onPressed: () => _livesOverrideDialog(s),
        ),
        (
          label: '复制链接',
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: s.url));
            SmartDialog.showToast('已复制链接');
          },
        ),
      ],
      anchor: (context, toggle) => IconButton(
        tooltip: '更多操作',
        icon: const Icon(Icons.more_vert, size: 18),
        onPressed: toggle,
      ),
    );
  }

  /// 接口电视源本地调整弹窗：名称/链接只读（服务端下发），ua/epg 可改
  Future<void> _livesOverrideDialog(LiveSource s) async {
    final ov = _livesOverrides()[s.url];
    final uaCtrl = TextEditingController(text: (ov?['ua'] ?? s.ua).toString());
    final epgCtrl = TextEditingController(
      text: (ov?['epg'] ?? s.epg).toString(),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final cs = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: Text(
            '调整电视源 · ${s.name.isEmpty ? '默认' : s.name}',
            style: const TextStyle(fontSize: 16),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 名称/链接服务端下发只读；链接带复制
                Row(
                  children: [
                    Text(
                      '名称',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        s.name.isEmpty ? '（未命名）' : s.name,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        '链接',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: GestureDetector(
                        onTap: () async {
                          await Clipboard.setData(ClipboardData(text: s.url));
                          SmartDialog.showToast('已复制链接');
                        },
                        child: Text(
                          s.url,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.primary,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '复制链接',
                      icon: const Icon(Icons.copy, size: 16),
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: s.url));
                        SmartDialog.showToast('已复制链接');
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                ClearableTextField(
                  controller: uaCtrl,
                  // TV 语义下才 autofocus（readOnly 接管后不弹 IME，触摸零回归）
                  autofocus: isTvKeyboardSemantics,
                  decoration: const InputDecoration(
                    labelText: 'User-Agent（本地覆盖）',
                    hintText: '留空 = 用服务端下发的 UA',
                  ),
                ),
                const SizedBox(height: 10),
                ClearableTextField(
                  controller: epgCtrl,
                  decoration: const InputDecoration(
                    labelText: 'EPG 地址（本地覆盖）',
                    hintText: '留空 = 用服务端下发的 EPG',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Get.back<bool>(result: false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Get.back<bool>(result: true),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    if (ok != true) return;
    _saveLivesOverride(s.url, uaCtrl.text.trim(), epgCtrl.text.trim());
    SmartDialog.showToast('已保存本地调整，切到电视页生效');
  }

  /// 电视地址变更后通知电视页失效重载（IndexedStack 常驻，不通知则
  /// 电视页一直用旧源，需退出壳子重进——实测坑）
  void _notifyLiveSourceChanged() {
    if (Get.isRegistered<LiveController>()) {
      LiveController.to.invalidateSource();
    }
  }

  void _activateLiveUrl(String url) {
    Audit.log(
      'pref.set',
      target: '电视地址',
      before: {'len': '${_activeLiveUrl.length}'},
      after: {'len': '${url.length}'},
    );
    LiveProfiles.activate(url);
    _notifyLiveSourceChanged();
    setState(() {});
    SmartDialog.showToast(
      url.isEmpty ? '已切回接口默认电视源' : '已启用，切到电视页即生效',
    );
  }

  /// 手动电视地址条目（TV 遥控：OK 启用 + 菜单键开菜单；排序在菜单内）
  Widget _liveProfileTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    ({String name, String url, String ua, String epg}) p,
  ) {
    final active = p.url == _activeLiveUrl;
    return _tvMenuAnchor(
      menuActionId: 'sites.liveprofile.$i.menu',
      menuChildren: [
        (label: '编辑', onPressed: () => _renameLive(p)),
        if (i > 0) (label: '上移', onPressed: () => _moveLiveProfile(p, -1)),
        if (i < _liveProfiles().length - 1)
          (label: '下移', onPressed: () => _moveLiveProfile(p, 1)),
        (
          label: '删除',
          onPressed: () {
            final list = _liveProfiles()..removeWhere((e) => e.url == p.url);
            _saveLiveProfiles(list);
            if (active) {
              GStorage.setting.put(SettingBoxKey.customLiveUrl, '');
            }
            setState(() {});
          },
        ),
      ],
      anchor: (menuContext, toggle) => Card(
        key: ValueKey(p.url),
        margin: const EdgeInsets.only(bottom: 6),
        child: DsFocusable(
          showBadge: false,
          borderRadius: 12,
          onActivate: () => _activateLiveUrl(p.url),
          onMenu: toggle,
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.drag_indicator, size: 18),
            title: Row(
              children: [
                Flexible(
                  child: Text(
                    p.name.isEmpty ? p.url : p.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (active) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '当前使用',
                      style: TextStyle(fontSize: 10, color: cs.primary),
                    ),
                  ),
                ],
              ],
            ),
            subtitle: p.name.isEmpty
                ? null
                : Text(
                    p.url,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Radio<String>(
                  value: p.url,
                  // ignore: deprecated_member_use
                  groupValue: _activeLiveUrl,
                  // ignore: deprecated_member_use
                  onChanged: (_) => _activateLiveUrl(p.url),
                ),
                IconButton(
                  tooltip: '更多操作',
                  icon: const Icon(Icons.more_vert, size: 18),
                  onPressed: toggle,
                ),
              ],
            ),
            onTap: () => _activateLiveUrl(p.url),
          ),
        ),
      ),
    );
  }

  /// 手动电视地址排序（TV 遥控菜单「上移/下移」）
  void _moveLiveProfile(
    ({String name, String url, String ua, String epg}) p,
    int delta,
  ) {
    final list = _liveProfiles();
    final i = list.indexWhere((e) => e.url == p.url);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= list.length) return;
    final moved = list.removeAt(i);
    list.insert(j, moved);
    _saveLiveProfiles(list);
    setState(() {});
  }

  /// 未授权态的源管理页（2026-10-20）：说明 + 不构建任何源列表。
  /// 用户拍板：没授权的功能连入口都不给看，而不是「看得见但点不了」。
  Widget _lockedView(ColorScheme cs) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock_outline, size: 48, color: cs.outline),
            const SizedBox(height: 12),
            const Text('自定义规则功能需要 Pro 授权',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(
              '接口配置 / 电视源 / 手动源 / 首页源 / 源检测 属于自定义规则功能，'
              '激活后可用。',
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 12, color: cs.onSurfaceVariant, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 授权门（2026-10-20 用户拍板）：源管理页**整页都是影视功能**——
    // 四张接口卡、源检测、电视源、首页源、手动源、接口源、「不使用接口」。
    // 顺序（2.2.9，xu 2026-12-07 拍板）：四张卡 → 源检测 → 电视源 →
    // 首页源 → 手动源 → 接口源 → 「不使用接口」放最下面；「接口配置」
    // 这个分组标题拿掉，源检测与「不使用接口」拆开各放一边。
    // 未授权时整页不构建任何列表，只给一个未授权说明，
    // 不给「看得见但点不了」的入口。
    // 例外：浏览器是未授权用户唯一可用的首页形态（中立门面），其设置组
    // 不属于影视功能，未授权也保留。
    if (!ProCatalog.mediaVisible) {
      return ListView(
        padding: const EdgeInsets.all(12),
        children: [
          SizedBox(height: 260, child: _lockedView(cs)),
          const Divider(height: 8),
        ],
      );
    }
    final pendingPrune = site.prunedSitesPending;
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        // G4 延迟剪枝横幅：本地源文件缺失已标记，下次启动确认仍缺才移除；
        // 「全部保留」清除标记（用户反悔通道，或文件在别的挂载点等恢复）
        if (pendingPrune.isNotEmpty)
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            color: AppColors.warning.withValues(alpha: 0.10),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.warning_amber_outlined, size: 18),
              title: Text(
                '检测到 ${pendingPrune.length} 个本地源文件缺失',
                style: const TextStyle(fontSize: 13),
              ),
              subtitle: const Text(
                '重启后仍缺失将自动移除；文件放回即自动恢复',
                style: TextStyle(fontSize: 11),
              ),
              trailing: TextButton(
                onPressed: () {
                  site.retainPendingPrunedSites();
                  setState(() {});
                  SmartDialog.showToast('已保留全部待移除的本地源');
                },
                child: const Text('全部保留'),
              ),
            ),
          ),
        // 在线接口卡（2.1.34）：在线 profile 集中到此卡，+ 添加、展开/收起、
        // 行内编辑/刷新/删除、长按拖拽换位置；本地包接口卡在下面（2.2.2），
        // 文件夹接口卡再下面（2.2.3），单源接口卡最下面（2.2.4）
        _onlineProfilesCard(context, cs),
        _localProfilesCard(context, cs),
        _folderProfilesCard(context, cs),
        _singleProfilesCard(context, cs),
        // 源检测（2.2.10，xu 2026-12-07 拍板）：和电视源一样的组标题 +
        // 下面一张入口卡（只留上次检测摘要，点卡进检测页）
        _groupTitle(context, '源检测'),
        Card(
          margin: const EdgeInsets.only(bottom: 6),
          child: Builder(
            builder: (context) {
              final report = SiteCheckReport.load();
              final last = report == null
                  ? '未检测过，跑一轮看看哪些源还活着'
                  : '上次检测 ${_fmtReportTime(report.checkedAt)} · ${report.results.length} 源';
              return DsFocusable(
                showBadge: false,
                borderRadius: 12,
                onActivate: _openSourceCheck,
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.bolt, size: 20, color: cs.primary),
                  title: Text(last, style: const TextStyle(fontSize: 13)),
                  trailing: const Icon(Icons.chevron_right, size: 18),
                  onTap: _openSourceCheck,
                ),
              );
            },
          ),
        ),
        _groupTitle(context, '电视源'),
        Card(
          margin: const EdgeInsets.only(bottom: 6),
          child: Builder(
            builder: (context) {
              // 接口默认电视源（2026-09-20 用户需求）：接口 lives 多条时可选
              // 具体某条（defaultLiveUrl 持久化），空 = 第一条；单条保持原样
              final lives = LiveSource.allFromConfig();
              final defaultSrc = lives.firstOrNull;
              final picked = lives
                  .where((s) => s.url == _defaultLiveUrl)
                  .firstOrNull;
              final effective = picked ?? defaultSrc;
              final defaultActive = _activeLiveUrl.isEmpty && effective != null;
              final multi = lives.length > 1;
              return Column(
                children: [
                  // TV 遥控（2026-09-27 用户拍板二次修订）：**菜单键**
                  // 展开/收起接口电视配置子列表（multi 时；长按机制与单击
                  // 冲突已废弃）；OK = 启用默认源
                  DsFocusable(
                    showBadge: false,
                    borderRadius: 12,
                    onActivate: effective == null
                        ? null
                        : () => _activateLiveUrl(''),
                    onMenu: multi
                        ? () => setState(
                            () => _showDefaultLiveList = !_showDefaultLiveList,
                          )
                        : null,
                    child: ListTile(
                      dense: true,
                      leading: const Icon(Icons.live_tv, size: 18),
                      title: Row(
                        children: [
                          const Flexible(
                            child: Text(
                              '默认',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (defaultActive) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: cs.primary.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '当前使用',
                                style: TextStyle(
                                  fontSize: 10,
                                  color: cs.primary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      subtitle: Text(
                        effective == null
                            ? '接口未提供电视源'
                            : '${effective.name} · ${effective.url}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      onTap: effective == null
                          ? null
                          : () => _activateLiveUrl(''),
                      trailing: multi
                          ? IconButton(
                              tooltip: '切换接口电视配置',
                              icon: Icon(
                                _showDefaultLiveList
                                    ? Icons.expand_less
                                    : Icons.expand_more,
                                size: 20,
                              ),
                              onPressed: () => setState(
                                () => _showDefaultLiveList =
                                    !_showDefaultLiveList,
                              ),
                            )
                          : (defaultSrc != null
                                ? _livesMenuAnchor(
                                    context,
                                    defaultSrc,
                                    menuActionId: 'sites.lives.default.menu',
                                  )
                                : null),
                    ),
                  ),
                  // 接口 lives 子列表（multi 才有）：单选具体某条作为默认源
                  if (multi && _showDefaultLiveList)
                    for (final (i, s) in lives.indexed)
                      _livesSubTile(context, cs, i, s, lives),
                ],
              );
            },
          ),
        ),
        // 手动电视地址（TV 遥控：同接口配置——ReorderableListView 独立
        // Scrollable 被方向遍历过滤，排序收进菜单、列表融入外层遍历域）
        Column(
          children: [
            for (var i = 0; i < _liveProfiles().length; i++)
              _liveProfileTile(context, cs, i, _liveProfiles()[i]),
          ],
        ),
        Card(
          margin: EdgeInsets.zero,
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.add, size: 18),
            title: const Text('添加电视地址', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '保存多个电视地址随时单选切换；重新进入电视页生效',
              style: TextStyle(fontSize: 11),
            ),
            onTap: _addLiveProfile,
          ),
        ),
        Card(
          margin: EdgeInsets.zero,
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.add, size: 18),
            title: const Text('添加电视文件', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '.m3u / .txt，选完直接加进列表，点一下就能切',
              style: TextStyle(fontSize: 11),
            ),
            onTap: _addLiveProfileFromFile,
          ),
        ),
        // 首页内容源（2026-10-20 用户需求）：三选一——浏览器（默认）/
        // 跟随点播源 / 自定义源。
        //
        // 授权门：未授权时**只有浏览器一项可见**（另两项依赖影视源，
        // 连选项都不渲染；见 ProCatalog.homeSourceModes）
        _groupTitle(context, '首页源'),
        Card(
          margin: const EdgeInsets.only(bottom: 6),
          child: Obx(() {
            final mode = _homeModeEffective;
            final home = site.homeSite;
            final fixed = (site.homeSiteKey.value ?? '').isNotEmpty;
            return Column(
              children: [
                for (final m in ProCatalog.homeSourceModes)
                  RadioListTile<String>(
                    dense: true,
                    value: m,
                    // ignore: deprecated_member_use
                    groupValue: mode,
                    title: Text(_modeTitle(m), style: const TextStyle(fontSize: 13)),
                    subtitle: Text(
                      _modeSubtitle(m, home: home, fixed: fixed),
                      style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                    ),
                    // ignore: deprecated_member_use
                    onChanged: _setHomeMode,
                  ),
                // 自定义模式：点选具体源（仅在自定义模式下出现）
                if (mode == ProCatalog.homeSourceModeCustom)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.playlist_add_check, size: 18),
                    title: const Text('选择自定义源', style: TextStyle(fontSize: 13)),
                    subtitle: Text(
                      home == null
                          ? '未配置源'
                          : '当前：${home.name}',
                      style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                    ),
                    trailing: const Icon(Icons.chevron_right, size: 18),
                    onTap: () async {
                      final picked = await showSitePicker(
                        context,
                        applyCurrent: false,
                        title: '选择首页源',
                      );
                      if (picked == null) return;
                      site.setHomeSiteKey(picked.key);
                      SmartDialog.showToast('首页源已切换为「${picked.name}」');
                    },
                  ),
              ],
            );
          }),
        ),
        const SizedBox(height: 8),
        const Divider(height: 8),
        // 手动源区块（docs/ui/SITE-MANUAL-SPLIT-DESIGN.md §四）：条目常驻 +
        // 测活/编辑/删除就地操作，不再依赖下方接口源列表。
        // 操作按钮在列表上方（2026-09-20 用户拍板：源多了滚到底才够得着），
        // label 精简保一行放下
        _groupTitle(context, '手动源'),
        // Wrap 而非 Row：操作按钮窄屏放不下会 RenderFlex overflow
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            TextButton.icon(
              onPressed: _showManualDialog,
              icon: const Icon(Icons.add, size: 16),
              label: const Text('添加'),
            ),
            TextButton.icon(
              onPressed: _exportSites,
              icon: const Icon(Icons.ios_share, size: 16),
              label: const Text('导出'),
            ),
            TextButton.icon(
              onPressed: _importSites,
              icon: const Icon(Icons.download, size: 16),
              label: const Text('导入'),
            ),
            // 放入 dr3 示例源（todo4#6）：百忙无果 → spider/dr3/ 一键入库
            TextButton.icon(
              onPressed: _seedDr3Sample,
              icon: const Icon(Icons.science_outlined, size: 16),
              label: const Text('DR3'),
            ),
            // 回收站入口（SOURCE-CHECK-DESIGN §4.1：手动源区操作行，
            // Wrap 自然换行放下；角标 = 待恢复条目数）
            TextButton.icon(
              onPressed: _openTrash,
              icon: Icon(
                Icons.delete_outline,
                size: 16,
                color: _trashCount > 0 ? AppColors.danger : null,
              ),
              label: Text(
                _trashCount > 0 ? '回收站 $_trashCount' : '回收站',
                style: TextStyle(
                  fontSize: 13,
                  color: _trashCount > 0 ? AppColors.danger : null,
                ),
              ),
            ),
            // 导入文件夹已挪到上方文件夹接口卡头的 + 号上（2.2.3），此处不再放
            // py 源文件入口（在线源缓存/本地源在 py 源管理页）
            TextButton.icon(
              onPressed: () => Get.toNamed(Routes.pySources),
              icon: const Icon(Icons.code, size: 16),
              label: const Text('py 源文件'),
            ),
          ],
        ),
        // 折叠开关行（同接口源懒加载语义，默认折叠）
        Obx(() {
          final manualCount = site.sites
              .where(SiteController.isManualOrLocalSite)
              .length;
          return Card(
            margin: EdgeInsets.zero,
            child: ListTile(
              dense: true,
              leading: Icon(
                _showManualList ? Icons.visibility_off : Icons.visibility,
                size: 19,
              ),
              title: Text(
                _showManualList ? '收起列表' : '手动源列表',
                style: const TextStyle(fontSize: 13),
              ),
              subtitle: const Text(
                '手动添加 / 本地扫描源 · 操作按钮见上方',
                style: TextStyle(fontSize: 10.5),
              ),
              trailing: Text(
                '$manualCount',
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
              onTap: () => setState(() => _showManualList = !_showManualList),
            ),
          );
        }),
        if (_showManualList)
          Obx(() {
            final manual =
                site.sites.where(SiteController.isManualOrLocalSite).toList()
                  ..sort((a, b) {
                    final aM = a.key.startsWith('manual_');
                    final bM = b.key.startsWith('manual_');
                    if (aM != bM) return aM ? -1 : 1; // 手动添加在前
                    if (aM && bM) return b.key.compareTo(a.key); // 新加在最上
                    return 0;
                  });
            final q = _manualQuery.trim().toLowerCase();
            final filtered = q.isEmpty
                ? manual
                : manual
                      .where(
                        (s) =>
                            s.name.toLowerCase().contains(q) ||
                            s.api.toLowerCase().contains(q),
                      )
                      .toList();
            return Column(
              children: [
                if (manual.length > _manualSearchThreshold)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: ClearableTextField(
                      controller: _manualSearchCtrl,
                      onChanged: (v) => setState(() => _manualQuery = v),
                      onClear: () => setState(() => _manualQuery = ''),
                      decoration: const InputDecoration(
                        isDense: true,
                        prefixIcon: Icon(Icons.search, size: 20),
                        hintText: '搜索手动源（名称 / 地址）',
                        hintStyle: TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ),
                if (manual.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 22),
                    child: Text(
                      '暂无手动源，点上方「添加」创建，或导入含 type=0/1 的接口配置',
                      style: TextStyle(fontSize: 12, color: cs.outline),
                    ),
                  )
                else if (filtered.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 22),
                    child: Text(
                      '无匹配的手动源',
                      style: TextStyle(fontSize: 12, color: cs.outline),
                    ),
                  )
                else
                  for (final s in filtered)
                    _ManualSourceCard(
                      site: s,
                      isCurrent: site.current.value?.key == s.key,
                      badge: _badgeOf(s),
                      disabled: site.isSiteDisabled(s.key),
                      onPing: () => _pingSite(s),
                      onEdit: s.key.startsWith('manual_')
                          ? () => _showManualDialog(s)
                          : null,
                      onToggleDisable: () => _toggleSiteDisabled(s),
                      onDelete: () => _deleteManualSite(context, s),
                      onToggleWebFullscreen:
                          s.isWeb ? () => _toggleWebDefaultFullscreen(s) : null,
                      menuActionId: 'sites.manual.${filtered.indexOf(s)}.menu',
                    ),
              ],
            );
          }),
        // 接口源分组（docs/ui/SITE-MANUAL-SPLIT-DESIGN.md §六）：过滤手动源，
        // 懒加载开关保留，展开后 ListView.builder 惰性构建治「打开即卡」
        _groupTitle(context, '接口源'),
        Obx(
          () => Card(
            margin: EdgeInsets.zero,
            child: ListTile(
              dense: true,
              leading: Icon(
                _showSiteList ? Icons.visibility_off : Icons.visibility,
                size: 19,
              ),
              title: Text(
                _showSiteList ? '收起列表' : '接口源列表',
                style: const TextStyle(fontSize: 13),
              ),
              subtitle: const Text(
                '仅接口配置源 · 手动源见上方区块',
                style: TextStyle(fontSize: 10.5),
              ),
              trailing: Text(
                '${site.sites.where((s) => !SiteController.isManualOrLocalSite(s)).length}',
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
              onTap: () => setState(() => _showSiteList = !_showSiteList),
            ),
          ),
        ),
        const SizedBox(height: 8),
        // 展开后惰性构建：builder 只建屏幕内条目，几百条滚动即建即收
        if (_showSiteList)
          Obx(() {
            final sites = site.sites
                .where((s) => !SiteController.isManualOrLocalSite(s))
                .toList();
            // current 必须在 Obx 同步段读取注册依赖——itemBuilder 惰性执行
            // 阶段读 Rx 不订阅（电视换台选中态不刷新同款坑）
            final curKey = site.current.value?.key;
            final q = _siteQuery.trim().toLowerCase();
            final filtered = q.isEmpty
                ? sites
                : sites
                      .where(
                        (s) =>
                            s.name.toLowerCase().contains(q) ||
                            s.api.toLowerCase().contains(q),
                      )
                      .toList();
            if (sites.isEmpty) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 40),
                child: Center(
                  child: Text(
                    '暂无接口源，请添加接口配置',
                    style: TextStyle(color: cs.outline),
                  ),
                ),
              );
            }
            return Column(
              children: [
                // 接口源搜索（2026-09-20 用户需求：同手动源同款；源数量大，
                // 展开即常显，名称/地址本地过滤零请求）
                ClearableTextField(
                  controller: _siteSearchCtrl,
                  onChanged: (v) => setState(() => _siteQuery = v),
                  onClear: () => setState(() => _siteQuery = ''),
                  decoration: const InputDecoration(
                    isDense: true,
                    prefixIcon: Icon(Icons.search, size: 20),
                    hintText: '搜索接口源（名称 / 地址）',
                    hintStyle: TextStyle(fontSize: 12.5),
                  ),
                ),
                const SizedBox(height: 8),
                if (filtered.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 40),
                    child: Center(
                      child: Text(
                        '无匹配的接口源',
                        style: TextStyle(color: cs.outline),
                      ),
                    ),
                  )
                else
                  // TV 遥控收纳（2026-09-27 用户拍板）：测活/删除收进三点
                  // 菜单；条目 DsFocusable 可聚焦——OK 切换、菜单键开菜单。
                  // 列表去内嵌 Scrollable（shrinkWrap 无滚动融入外层）——
                  // 嵌套 Scrollable 被方向遍历 same-scrollable 过滤，搜索框
                  // 无法聚焦（2026-09-27 实锤）；条目量 80 封顶防「展开即
                  // 卡」（几百源请用搜索缩小范围，遥控场景本就以搜索为主）
                  Column(
                    children: [
                      // 80 条封顶：防「展开即卡」（几百源遥控本就以搜索为
                      // 主，超出提示用上方搜索缩小范围）
                      for (final (i, s) in filtered.take(80).indexed)
                        _tvMenuAnchor(
                          menuActionId: 'sites.site.$i.menu',
                          menuChildren: [
                            (label: '测活', onPressed: () => _pingSite(s)),
                            (
                              label: site.isSiteDisabled(s.key) ? '启用' : '禁用',
                              onPressed: () => _toggleSiteDisabled(s),
                            ),
                            // Web 源专属（2026-10-19）：切到它自动进全屏
                            if (s.isWeb)
                              (
                                label: site.isWebFullscreenDefault(s.key)
                                    ? '关闭默认全屏'
                                    : '默认全屏打开',
                                onPressed: () => _toggleWebDefaultFullscreen(s),
                              ),
                            (
                              label: '删除',
                              onPressed: () => _deleteSite(context, s),
                            ),
                          ],
                          anchor: (menuContext, toggle) => Card(
                            margin: const EdgeInsets.only(bottom: 8),
                            child: DsFocusable(
                              showBadge: false,
                              borderRadius: 12,
                              onActivate: () {
                                site.setCurrent(s);
                                SmartDialog.showToast('已切换到 ${s.name}');
                              },
                              onMenu: toggle,
                              child: ListTile(
                                dense: true,
                                leading: Icon(
                                  curKey == s.key
                                      ? Icons.radio_button_checked
                                      : Icons.radio_button_off,
                                  color: curKey == s.key
                                      ? cs.primary
                                      : cs.outline,
                                  size: 20,
                                ),
                                title: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        s.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        // 禁用态：灰显 + 划线（§五-8 源管理页灰显）
                                        style: TextStyle(
                                          fontSize: 14,
                                          color: site.isSiteDisabled(s.key)
                                              ? cs.outline
                                              : null,
                                          decoration: site.isSiteDisabled(s.key)
                                              ? TextDecoration.lineThrough
                                              : null,
                                        ),
                                      ),
                                    ),
                                    if (site.isSiteDisabled(s.key)) ...[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 1,
                                        ),
                                        decoration: BoxDecoration(
                                          color: cs.outline.withValues(
                                            alpha: 0.10,
                                          ),
                                          border: Border.all(
                                            color: cs.outline.withValues(
                                              alpha: 0.4,
                                            ),
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                        ),
                                        child: Text(
                                          '已禁用',
                                          style: TextStyle(
                                            fontSize: 9,
                                            color: cs.onSurfaceVariant,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                subtitle: Text(
                                  s.api,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                                trailing: IconButton(
                                  tooltip: '更多操作',
                                  icon: const Icon(Icons.more_vert, size: 18),
                                  onPressed: toggle,
                                ),
                                onTap: () {
                                  site.setCurrent(s);
                                  SmartDialog.showToast('已切换到 ${s.name}');
                                },
                              ),
                            ),
                          ),
                        ),
                      if (filtered.length > 80)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          child: Center(
                            child: Text(
                              '共 ${filtered.length} 条，请用上方搜索缩小范围',
                              style: TextStyle(fontSize: 12, color: cs.outline),
                            ),
                          ),
                        ),
                    ],
                  ),
              ],
            );
          }),
        const Divider(height: 24),
        // 「不使用接口」哨兵条目（2.2.9：放页面最下面）
        // 在线接口已挪进上方的在线接口卡（2.1.34），本地配置已挪进
        // 本地包接口卡（2.2.2），此处只剩哨兵条目
        Obx(() {
          return Column(
            children: [
              Card(
                margin: const EdgeInsets.only(bottom: 6),
                child: ListTile(
                  dense: true,
                  leading: const Icon(Icons.power_off_outlined, size: 18),
                  title: Row(
                    children: [
                      const Text('不使用接口', style: TextStyle(fontSize: 13)),
                      if (site.isNoProfileMode) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            '当前使用',
                            style: TextStyle(fontSize: 10, color: cs.primary),
                          ),
                        ),
                      ],
                    ],
                  ),
                  subtitle: const Text(
                    '停用全部接口，仅保留手动添加与本地扫描的源',
                    style: TextStyle(fontSize: 11),
                  ),
                  // RadioGroup 新 API 需上溯重构子树，radio 行为已验证
                  trailing: Radio<String>(
                    value: SiteController.noneProfileId,
                    // ignore: deprecated_member_use
                    groupValue: site.activeProfileId.value,
                    // ignore: deprecated_member_use
                    onChanged: (_) => _activateNone(),
                  ),
                  onTap: _activateNone,
                ),
              ),
            ],
          );
        }),
      ],
    );
  }

  // ── 浏览器设置卡（HOME-BROWSER-DESIGN §七）──
  Widget _groupTitle(BuildContext context, String title) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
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
          Text(
            title,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: cs.primary,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _activate(SourceProfile p) async {
    if (p.id == site.activeProfileId.value) return;
    await site.activateProfile(p.id);
    SmartDialog.showToast('已启用 ${p.name}，源列表已整体切换');
  }

  Future<void> _activateNone() async {
    if (site.isNoProfileMode) return;
    await site.activateProfile(SiteController.noneProfileId);
    SmartDialog.showToast('已停用接口，源列表只剩手动/本地源');
  }

  /// 在线接口卡（2.1.34）：卡头（标题 + 数量 + 添加 + 展开/收起）与
  /// 展开后的在线接口列表。手机：整组一张卡，行内直接操作 + 长按拖拽；
  /// TV：ReorderableListView 是独立 Scrollable，会被方向遍历过滤跳过
  /// （2026-09-27 实锤），卡头与行各成卡，行复用 _profileTile 的三点菜单。
  Widget _onlineProfilesCard(BuildContext context, ColorScheme cs) {
    return Obx(() {
      final online =
          site.profiles.where(SiteController.isOnlineProfile).toList();
      final header = _onlineHeaderTile(context, cs, online.length);
      if (PlatformUtils.isTv) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Card(margin: const EdgeInsets.only(bottom: 6), child: header),
            if (_onlineExpanded) ...[
              if (online.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '暂无在线接口，点 + 添加',
                    style: TextStyle(fontSize: 12, color: cs.outline),
                  ),
                )
              else
                for (var i = 0; i < online.length; i++)
                  _profileTile(context, cs, i, online[i], online.length),
            ],
          ],
        );
      }
      return Card(
        margin: const EdgeInsets.only(bottom: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            header,
            if (_onlineExpanded) ...[
              const Divider(height: 1),
              if (online.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '暂无在线接口，点 + 添加',
                    style: TextStyle(fontSize: 12, color: cs.outline),
                  ),
                )
              else
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  // onReorderItem 的 newIndex 已按移除位预校正，直接插入
                  onReorderItem: site.reorderOnlineProfiles,
                  // 拖起的卡片抬起来（阴影），看得出正在拖（site_picker 同款）
                  proxyDecorator: (child, index, animation) => Material(
                    elevation: 6,
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: child,
                  ),
                  itemCount: online.length,
                  itemBuilder: (context, i) =>
                      _onlineProfileTile(context, cs, i, online[i]),
                ),
            ],
          ],
        ),
      );
    });
  }

  /// 在线接口卡头（2.1.34）：标题 15 加粗 + 数量 12 灰；右边琥珀圆形 +
  /// 号点它添加在线接口，最右边是展开/收起钮。
  Widget _onlineHeaderTile(BuildContext context, ColorScheme cs, int count) {
    return ListTile(
      dense: true,
      leading: const Icon(Icons.link, size: 20),
      title: Row(
        children: [
          const Text(
            '在线接口',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          const SizedBox(width: 8),
          Text(
            '$count 个接口',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '添加在线接口',
            onPressed: _addProfile,
            icon: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: cs.primary,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.add, size: 18, color: Colors.white),
            ),
          ),
          IconButton(
            tooltip: _onlineExpanded ? '收起' : '展开',
            onPressed: () =>
                setState(() => _onlineExpanded = !_onlineExpanded),
            icon: Icon(
              _onlineExpanded
                  ? Icons.keyboard_arrow_up
                  : Icons.keyboard_arrow_down,
              size: 20,
            ),
          ),
        ],
      ),
    );
  }

  /// 在线接口行（手机，2.1.34）：长按整行拖拽换位置，左侧把手按住即拖；
  /// 点行启用接口；行尾三钮直达编辑/刷新/删除。接口名 14、副标题 12。
  Widget _onlineProfileTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    SourceProfile p,
  ) {
    final isActive = p.id == site.activeProfileId.value;
    final count = site.profileSiteCount(p.id);
    final lastRefresh = p.lastRefresh == 0
        ? ''
        : ' · 上次刷新 ${DateTime.fromMillisecondsSinceEpoch(p.lastRefresh).toString().substring(11, 16)}';
    return DsFocusable(
      key: ValueKey(p.id),
      showBadge: false,
      borderRadius: 12,
      onActivate: () => _activate(p),
      child: ReorderableDelayedDragStartListener(
        index: i,
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _activate(p),
            // 长按语义留给拖拽排序（site_picker 同款：InkWell 挂
            // onLongPress 会在手势竞技场抢赢、拖拽全废）
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              child: Row(
                children: [
                  // 拖拽把手（site_picker 同款）：按住即拖；长按行内任意处同样拖拽
                  ReorderableDragStartListener(
                    index: i,
                    child: Icon(
                      Icons.drag_indicator,
                      size: 18,
                      color: cs.outline,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                p.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 14),
                              ),
                            ),
                            if (isActive) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.primary.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  '当前使用',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: cs.primary,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          count > 0
                              ? '$count 个源$lastRefresh'
                              : '未拉取到源$lastRefresh',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '编辑',
                    onPressed: () => _rename(p),
                    icon: const Icon(Icons.edit_outlined, size: 20),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: () => _refresh(p),
                    icon: const Icon(Icons.refresh, size: 20),
                  ),
                  IconButton(
                    tooltip: '删除',
                    onPressed: () => _confirmDeleteProfile(p),
                    icon: const Icon(Icons.delete_outline, size: 20),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 本地包接口卡（2.2.2）：在线接口卡的镜像，本地 file:// profile 集中到
  /// 此卡，+ 从 sdcard 选本地配置、展开/收起、行内编辑/刷新/删除、长按拖拽
  /// 换位置；TV 同在线卡：卡头与行各成卡，行复用 _profileTile 的三点菜单。
  Widget _localProfilesCard(BuildContext context, ColorScheme cs) {
    return Obx(() {
      final local = site.profiles
          .where((p) => !SiteController.isOnlineProfile(p))
          .toList();
      final header = _localHeaderTile(context, cs, local.length);
      if (PlatformUtils.isTv) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Card(margin: const EdgeInsets.only(bottom: 6), child: header),
            if (_localExpanded) ...[
              if (local.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '暂无本地接口，点 + 添加',
                    style: TextStyle(fontSize: 12, color: cs.outline),
                  ),
                )
              else
                for (var i = 0; i < local.length; i++)
                  _profileTile(context, cs, i, local[i], local.length),
            ],
          ],
        );
      }
      return Card(
        margin: const EdgeInsets.only(bottom: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            header,
            if (_localExpanded) ...[
              const Divider(height: 1),
              if (local.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '暂无本地接口，点 + 添加',
                    style: TextStyle(fontSize: 12, color: cs.outline),
                  ),
                )
              else
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  // onReorderItem 的 newIndex 已按移除位预校正，直接插入
                  onReorderItem: site.reorderLocalProfiles,
                  // 拖起的卡片抬起来（阴影），看得出正在拖（site_picker 同款）
                  proxyDecorator: (child, index, animation) => Material(
                    elevation: 6,
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: child,
                  ),
                  itemCount: local.length,
                  itemBuilder: (context, i) =>
                      _localProfileTile(context, cs, i, local[i]),
                ),
            ],
          ],
        ),
      );
    });
  }

  /// 本地包接口卡头（2.2.2）：在线卡头的镜像，盒子图标 + 标题 15 加粗 +
  /// 数量 12 灰；右边琥珀圆形 + 号点它从 sdcard 选本地配置，最右边是
  /// 展开/收起钮。
  Widget _localHeaderTile(BuildContext context, ColorScheme cs, int count) {
    return ListTile(
      dense: true,
      leading: const Icon(Icons.inventory_2_outlined, size: 20),
      title: Row(
        children: [
          const Text(
            '本地包接口',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          const SizedBox(width: 8),
          Text(
            '$count 个接口',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '添加本地包接口',
            onPressed: _addLocalProfile,
            icon: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: cs.primary,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.add, size: 18, color: Colors.white),
            ),
          ),
          IconButton(
            tooltip: _localExpanded ? '收起' : '展开',
            onPressed: () =>
                setState(() => _localExpanded = !_localExpanded),
            icon: Icon(
              _localExpanded
                  ? Icons.keyboard_arrow_up
                  : Icons.keyboard_arrow_down,
              size: 20,
            ),
          ),
        ],
      ),
    );
  }

  /// 本地包接口行（手机，2.2.2）：在线接口行的镜像，长按整行拖拽换位置，
  /// 左侧把手按住即拖；点行启用接口；行尾三钮直达编辑/刷新/删除（删除先
  /// 弹确认框）。接口名 14、副标题 12。
  Widget _localProfileTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    SourceProfile p,
  ) {
    final isActive = p.id == site.activeProfileId.value;
    final count = site.profileSiteCount(p.id);
    final lastRefresh = p.lastRefresh == 0
        ? ''
        : ' · 上次刷新 ${DateTime.fromMillisecondsSinceEpoch(p.lastRefresh).toString().substring(11, 16)}';
    return DsFocusable(
      key: ValueKey(p.id),
      showBadge: false,
      borderRadius: 12,
      onActivate: () => _activate(p),
      child: ReorderableDelayedDragStartListener(
        index: i,
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _activate(p),
            // 长按语义留给拖拽排序（site_picker 同款：InkWell 挂
            // onLongPress 会在手势竞技场抢赢、拖拽全废）
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              child: Row(
                children: [
                  // 拖拽把手（site_picker 同款）：按住即拖；长按行内任意处同样拖拽
                  ReorderableDragStartListener(
                    index: i,
                    child: Icon(
                      Icons.drag_indicator,
                      size: 18,
                      color: cs.outline,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                p.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 14),
                              ),
                            ),
                            if (isActive) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.primary.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  '当前使用',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: cs.primary,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          count > 0
                              ? '$count 个源$lastRefresh'
                              : '未拉取到源$lastRefresh',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '编辑',
                    onPressed: () => _rename(p),
                    icon: const Icon(Icons.edit_outlined, size: 20),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: () => _refresh(p),
                    icon: const Icon(Icons.refresh, size: 20),
                  ),
                  IconButton(
                    tooltip: '删除',
                    onPressed: () => _confirmDeleteProfile(p),
                    icon: const Icon(Icons.delete_outline, size: 20),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 「从 sdcard 选本地配置」（2.2.2）：原「接口配置」卡那行的功能，挪到
  /// 本地包接口卡头的 + 号上；选文件后预填进添加弹窗（名称取文件名、地址
  /// 取 file:// 路径），确认后添加并启用。
  Future<void> _addLocalProfile() async {
    final phys = await PathPicker.pickFile();
    if (phys == null) return; // 用户取消静默；解析失败已由封装 toast 引导
    // 2.2.57：选的是 zip 包就走整包导入（解包+找配置+登记），
    // 不用再手动解压到手机里选 demo.json。
    if (phys.toLowerCase().endsWith('.zip')) {
      SmartDialog.showLoading(msg: '正在导入这个包…');
      try {
        final res = await importZipPack(phys);
        SmartDialog.dismiss(status: SmartStatus.loading);
        await _addProfile((res.name, 'file://${res.configPath}'));
      } on ZipPackException catch (e) {
        SmartDialog.dismiss(status: SmartStatus.loading);
        SmartDialog.showToast(e.message);
      } catch (_) {
        SmartDialog.dismiss(status: SmartStatus.loading);
        SmartDialog.showToast('这个包导入失败，换个包再试');
      }
      return;
    }
    await _addProfile(
      (p.basenameWithoutExtension(phys), 'file://$phys'),
    );
  }

  /// 删除接口确认（2.2.2）：在线/本地两张卡的删除钮 + TV 三点菜单的删除
  /// 都先弹确认框防误删，确认后才调 removeProfile。
  Future<void> _confirmDeleteProfile(SourceProfile p) async {
    final ok = await confirmAction(
      context,
      content: '确定删除「${p.name}」吗？删除后，这个接口和它里面的源都会从列表里拿掉。',
    );
    if (!ok) return;
    site.removeProfile(p.id);
  }

  /// 文件夹接口卡（2.2.3）：在线/本地卡的同款结构，卡头文件夹图标 + 标题 +
  /// 数量，右边琥珀圆形 + 号点它导入文件夹，最右边展开/收起；展开后一行
  /// 一个导入文件夹，点行启用，长按拖拽换位置。TV 分支用三点菜单。
  Widget _folderProfilesCard(BuildContext context, ColorScheme cs) {
    return Obx(() {
      // 依赖：文件夹列表（增删改名排序）+ 当前选中的文件夹（当前使用角标）。
      final folders = site.importedFolders.toList();
      final active = site.activeFolder.value;
      final header = _folderHeaderTile(context, cs, folders.length);
      if (PlatformUtils.isTv) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Card(margin: const EdgeInsets.only(bottom: 6), child: header),
            if (_folderExpanded) ...[
              if (folders.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '暂无文件夹，点 + 导入',
                    style: TextStyle(fontSize: 12, color: cs.outline),
                  ),
                )
              else
                for (var i = 0; i < folders.length; i++)
                  _folderTvTile(
                    context,
                    cs,
                    i,
                    folders[i],
                    folders.length,
                    folders[i] == active,
                  ),
            ],
          ],
        );
      }
      return Card(
        margin: const EdgeInsets.only(bottom: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            header,
            if (_folderExpanded) ...[
              const Divider(height: 1),
              if (folders.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '暂无文件夹，点 + 导入',
                    style: TextStyle(fontSize: 12, color: cs.outline),
                  ),
                )
              else
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  // onReorderItem 的 newIndex 已按移除位预校正，直接插入
                  onReorderItem: site.reorderFolders,
                  // 拖起的卡片抬起来（阴影），看得出正在拖（site_picker 同款）
                  proxyDecorator: (child, index, animation) => Material(
                    elevation: 6,
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: child,
                  ),
                  itemCount: folders.length,
                  itemBuilder: (context, i) => _folderTile(
                    context,
                    cs,
                    i,
                    folders[i],
                    folders[i] == active,
                  ),
                ),
            ],
          ],
        ),
      );
    });
  }

  /// 文件夹接口卡头（2.2.3）：本地卡头的镜像，文件夹图标 + 标题 15 加粗 +
  /// 数量 12 灰；右边琥珀圆形 + 号点它导入文件夹，最右边是展开/收起钮。
  Widget _folderHeaderTile(BuildContext context, ColorScheme cs, int count) {
    return ListTile(
      dense: true,
      leading: const Icon(Icons.folder_outlined, size: 20),
      title: Row(
        children: [
          const Text(
            '文件夹接口',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          const SizedBox(width: 8),
          Text(
            '$count 个文件夹',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '导入文件夹',
            onPressed: _addFolder,
            icon: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: cs.primary,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.add, size: 18, color: Colors.white),
            ),
          ),
          IconButton(
            tooltip: _folderExpanded ? '收起' : '展开',
            onPressed: () =>
                setState(() => _folderExpanded = !_folderExpanded),
            icon: Icon(
              _folderExpanded
                  ? Icons.keyboard_arrow_up
                  : Icons.keyboard_arrow_down,
              size: 20,
            ),
          ),
        ],
      ),
    );
  }

  /// 文件夹行（手机，2.2.3）：本地接口行的镜像，长按整行拖拽换位置，左侧
  /// 把手按住即拖；点行启用该文件夹；行尾三钮直达改名/刷新/删除（删除先弹
  /// 确认框，只从列表拿掉）。文件夹名 14、副标题 12（个数 · 路径）。
  Widget _folderTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    String folder,
    bool isActive,
  ) {
    final count = site.folderSiteCount(folder);
    final name = p.basename(folder);
    return DsFocusable(
      key: ValueKey(folder),
      showBadge: false,
      borderRadius: 12,
      onActivate: () => site.activateFolder(folder),
      child: ReorderableDelayedDragStartListener(
        index: i,
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => site.activateFolder(folder),
            // 长按语义留给拖拽排序（site_picker 同款：InkWell 挂
            // onLongPress 会在手势竞技场抢赢、拖拽全废）
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              child: Row(
                children: [
                  // 拖拽把手（site_picker 同款）：按住即拖；长按行内任意处同样拖拽
                  ReorderableDragStartListener(
                    index: i,
                    child: Icon(
                      Icons.drag_indicator,
                      size: 18,
                      color: cs.outline,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 14),
                              ),
                            ),
                            if (isActive) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.primary.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  '当前使用',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: cs.primary,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          '$count 个源 · $folder',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '改名',
                    onPressed: () => _renameFolder(folder),
                    icon: const Icon(Icons.edit_outlined, size: 20),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: () => _refreshFolder(folder),
                    icon: const Icon(Icons.refresh, size: 20),
                  ),
                  IconButton(
                    tooltip: '删除',
                    onPressed: () => _confirmDeleteFolder(folder),
                    icon: const Icon(Icons.delete_outline, size: 20),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 文件夹行（电视，2.2.3）：接口电视行的镜像，三点菜单走 刷新/改名/
  /// 上移/下移/删除，点行启用；单选圆钮跟当前文件夹走。
  Widget _folderTvTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    String folder,
    int total,
    bool isActive,
  ) {
    final count = site.folderSiteCount(folder);
    final name = p.basename(folder);
    return _tvMenuAnchor(
      menuActionId: 'sites.folder.$i.menu',
      menuChildren: [
        (label: '刷新', onPressed: () => _refreshFolder(folder)),
        (label: '改名', onPressed: () => _renameFolder(folder)),
        if (i > 0) (label: '上移', onPressed: () => _moveFolder(folder, -1)),
        if (i < total - 1)
          (label: '下移', onPressed: () => _moveFolder(folder, 1)),
        (label: '删除', onPressed: () => _confirmDeleteFolder(folder)),
      ],
      anchor: (menuContext, toggle) => Card(
        key: ValueKey(folder),
        margin: const EdgeInsets.only(bottom: 6),
        child: DsFocusable(
          showBadge: false,
          borderRadius: 12,
          onActivate: () => site.activateFolder(folder),
          onMenu: toggle,
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.drag_indicator, size: 18),
            title: Row(
              children: [
                Flexible(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (isActive) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '当前使用',
                      style: TextStyle(fontSize: 10, color: cs.primary),
                    ),
                  ),
                ],
              ],
            ),
            subtitle: Text(
              '$count 个源 · $folder',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Radio<String>(
                  value: folder,
                  // ignore: deprecated_member_use
                  groupValue: site.activeFolder.value,
                  // ignore: deprecated_member_use
                  onChanged: (_) => site.activateFolder(folder),
                ),
                // 三点钮触摸入口（TV 菜单键走行级 onMenu）
                IconButton(
                  tooltip: '更多操作',
                  icon: const Icon(Icons.more_vert, size: 18),
                  onPressed: toggle,
                ),
              ],
            ),
            onTap: () => site.activateFolder(folder),
          ),
        ),
      ),
    );
  }

  /// 「导入文件夹」（2.2.3）：原手动源区那行的功能，挪到文件夹接口卡头
  /// 的 + 号上；选文件夹后一次全导（直接读原文件夹，不复制），导入完卡里
  /// 即时出现新行（响应式镜像）。
  Future<void> _addFolder() async {
    await FolderImport.importFolder(context);
  }

  /// 文件夹改名（2.2.3）：只改文件夹名，手机上的文件夹跟着改名，改完
  /// 重扫，里边的源跟着新名字走；改名失败 toast 说明原因。
  Future<void> _renameFolder(String folder) async {
    final nameCtrl = TextEditingController(text: p.basename(folder));
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('改文件夹名', style: TextStyle(fontSize: 16)),
        content: ClearableTextField(
          controller: nameCtrl,
          autofocus: true,
        ),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('保存'),
            ),
          ]),
        ],
      ),
    );
    if (ok != true) return;
    final newName = nameCtrl.text.trim();
    if (newName.isEmpty || newName == p.basename(folder)) return;
    SmartDialog.showLoading(msg: '正在改名…');
    final done = await site.renameFolder(folder, newName);
    SmartDialog.dismiss(status: SmartStatus.loading);
    if (!mounted) return;
    SmartDialog.showToast(done ? '已改名' : '改名失败：已有同名文件夹或没有权限');
    if (done) setState(() {});
  }

  /// 文件夹刷新（2.2.3）：重扫该文件夹（全量同步，新增/删除的文件进出
  /// 注册表），刷完重算个数。
  Future<void> _refreshFolder(String folder) async {
    SmartDialog.showLoading(msg: '正在扫描文件夹…');
    await site.refreshFolder(folder);
    SmartDialog.dismiss(status: SmartStatus.loading);
    if (!mounted) return;
    setState(() {});
    SmartDialog.showToast('已刷新 ${p.basename(folder)}');
  }

  /// 删除文件夹确认（2.2.3）：点垃圾桶先弹确认框，确认后才从列表拿掉；
  /// 只删列表，文件夹与文件留在手机上，以后还能再导。
  Future<void> _confirmDeleteFolder(String folder) async {
    final ok = await confirmAction(
      context,
      content:
          '确定删除「${p.basename(folder)}」吗？删除后，这个文件夹和它里面的源都会从列表里拿掉，文件夹和文件留在手机上。',
    );
    if (!ok) return;
    site.removeFolder(folder);
  }

  /// 电视文件夹上移/下移（2.2.3）：_moveProfile 同款，改完重建。
  void _moveFolder(String folder, int delta) {
    final folders = site.importedFolders.toList();
    final i = folders.indexOf(folder);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= folders.length) return;
    site.reorderFolders(i, j);
    setState(() {});
  }

  // ============ 单源接口卡（2.2.4） ============

  /// 单源接口卡（2.2.4）：文件夹接口卡的镜像，第四张卡，单源集中到此卡，
  /// + 从手机任意位置导入单个源文件、展开/收起、行内改名/刷新/删除、
  /// 长按拖拽换位置；点行启用该源。
  Widget _singleProfilesCard(BuildContext context, ColorScheme cs) {
    return Obx(() {
      // 依赖：单源列表（增删改名排序）+ 当前源（当前使用角标）。
      final singles = site.singleSources.toList();
      final curKey = site.current.value?.key;
      final header = _singleHeaderTile(context, cs, singles.length);
      if (PlatformUtils.isTv) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Card(margin: const EdgeInsets.only(bottom: 6), child: header),
            if (_singleExpanded) ...[
              if (singles.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '暂无单源，点 + 导入',
                    style: TextStyle(fontSize: 12, color: cs.outline),
                  ),
                )
              else
                for (var i = 0; i < singles.length; i++)
                  _singleTvTile(
                    context,
                    cs,
                    i,
                    singles[i],
                    singles.length,
                    singles[i].key == curKey,
                  ),
            ],
          ],
        );
      }
      return Card(
        margin: const EdgeInsets.only(bottom: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            header,
            if (_singleExpanded) ...[
              const Divider(height: 1),
              if (singles.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '暂无单源，点 + 导入',
                    style: TextStyle(fontSize: 12, color: cs.outline),
                  ),
                )
              else
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  // onReorderItem 的 newIndex 已按移除位预校正，直接插入
                  onReorderItem: site.reorderSingleSources,
                  // 拖起的卡片抬起来（阴影），看得出正在拖（site_picker 同款）
                  proxyDecorator: (child, index, animation) => Material(
                    elevation: 6,
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: child,
                  ),
                  itemCount: singles.length,
                  itemBuilder: (context, i) => _singleTile(
                    context,
                    cs,
                    i,
                    singles[i],
                    singles[i].key == curKey,
                  ),
                ),
            ],
          ],
        ),
      );
    });
  }

  /// 单源接口卡头（2.2.4）：文件夹卡头的镜像，单个文件图标 + 标题 15 加粗 +
  /// 数量 12 灰；右边琥珀圆形 + 号点它导入单个源文件，最右边是展开/收起钮。
  Widget _singleHeaderTile(BuildContext context, ColorScheme cs, int count) {
    return ListTile(
      dense: true,
      leading: const Icon(Icons.insert_drive_file_outlined, size: 20),
      title: Row(
        children: [
          const Text(
            '单源接口',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          const SizedBox(width: 8),
          Text(
            '$count 个源',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '导入单源',
            onPressed: _addSingleSource,
            icon: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: cs.primary,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.add, size: 18, color: Colors.white),
            ),
          ),
          IconButton(
            tooltip: _singleExpanded ? '收起' : '展开',
            onPressed: () =>
                setState(() => _singleExpanded = !_singleExpanded),
            icon: Icon(
              _singleExpanded
                  ? Icons.keyboard_arrow_up
                  : Icons.keyboard_arrow_down,
              size: 20,
            ),
          ),
        ],
      ),
    );
  }

  /// 单源行副标题（2.2.4）：类型 · 路径/地址；py-local 的 api 为空时回落
  /// 真实路径；file:// 前缀去掉再显示。
  String _singleSubtitle(T4Site s) {
    final t = s.sourceType;
    final label = switch (t) {
      'py-local' => 'py',
      'qjs-local' => 'js',
      'drpy3-local' => 'drpy3',
      'web-local' => 'web',
      'dr2-local' => 'dr2',
      _ => t,
    };
    var path = s.api;
    if (path.isEmpty && t == 'py-local') {
      path = PySourceStore.localSourcePathForSite(s);
    }
    if (path.startsWith('file://')) path = path.substring(7);
    return path.isEmpty ? label : '$label · $path';
  }

  /// 单源行（手机，2.2.4）：文件夹行的镜像，长按整行拖拽换位置，左侧
  /// 把手按住即拖；点行启用该源；行尾三钮直达改名/刷新/删除（删除弹两个
  /// 选项：只删列表 / 连同文件一起删）。源名 14、副标题 12（类型 · 路径）。
  Widget _singleTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    T4Site s,
    bool isActive,
  ) {
    return DsFocusable(
      key: ValueKey(s.key),
      showBadge: false,
      borderRadius: 12,
      onActivate: () => site.activateSingleSite(s),
      child: ReorderableDelayedDragStartListener(
        index: i,
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => site.activateSingleSite(s),
            // 长按语义留给拖拽排序（site_picker 同款：InkWell 挂
            // onLongPress 会在手势竞技场抢赢、拖拽全废）
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              child: Row(
                children: [
                  // 拖拽把手（site_picker 同款）：按住即拖；长按行内任意处同样拖拽
                  ReorderableDragStartListener(
                    index: i,
                    child: Icon(
                      Icons.drag_indicator,
                      size: 18,
                      color: cs.outline,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                s.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 14),
                              ),
                            ),
                            if (isActive) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.primary.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  '当前使用',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: cs.primary,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          _singleSubtitle(s),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '改名',
                    onPressed: () => _renameSingleSource(s),
                    icon: const Icon(Icons.edit_outlined, size: 20),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: () => _refreshSingleSource(s),
                    icon: const Icon(Icons.refresh, size: 20),
                  ),
                  IconButton(
                    tooltip: '删除',
                    onPressed: () => _confirmDeleteSingleSource(s),
                    icon: const Icon(Icons.delete_outline, size: 20),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 单源行（电视，2.2.4）：文件夹电视行的镜像，三点菜单走 刷新/改名/
  /// 上移/下移/删除，点行启用；单选圆钮跟当前源走。
  Widget _singleTvTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    T4Site s,
    int total,
    bool isActive,
  ) {
    return _tvMenuAnchor(
      menuActionId: 'sites.single.$i.menu',
      menuChildren: [
        (label: '刷新', onPressed: () => _refreshSingleSource(s)),
        (label: '改名', onPressed: () => _renameSingleSource(s)),
        if (i > 0) (label: '上移', onPressed: () => _moveSingleSource(s, -1)),
        if (i < total - 1)
          (label: '下移', onPressed: () => _moveSingleSource(s, 1)),
        (label: '删除', onPressed: () => _confirmDeleteSingleSource(s)),
      ],
      anchor: (menuContext, toggle) => Card(
        key: ValueKey(s.key),
        margin: const EdgeInsets.only(bottom: 6),
        child: DsFocusable(
          showBadge: false,
          borderRadius: 12,
          onActivate: () => site.activateSingleSite(s),
          onMenu: toggle,
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.drag_indicator, size: 18),
            title: Row(
              children: [
                Flexible(
                  child: Text(
                    s.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (isActive) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '当前使用',
                      style: TextStyle(fontSize: 10, color: cs.primary),
                    ),
                  ),
                ],
              ],
            ),
            subtitle: Text(
              _singleSubtitle(s),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Radio<String>(
                  value: s.key,
                  // ignore: deprecated_member_use
                  groupValue: site.current.value?.key,
                  // ignore: deprecated_member_use
                  onChanged: (_) => site.activateSingleSite(s),
                ),
                // 三点钮触摸入口（TV 菜单键走行级 onMenu）
                IconButton(
                  tooltip: '更多操作',
                  icon: const Icon(Icons.more_vert, size: 18),
                  onPressed: toggle,
                ),
              ],
            ),
            onTap: () => site.activateSingleSite(s),
          ),
        ),
      ),
    );
  }

  /// 「导入单源」（2.2.4）：从手机任意位置选 .py/.js 源文件（可多选），
  /// 拷入内置本地源目录（py 走 importFromSaf，js 同款），再同步入库；
  /// 卡里即时出现新行（响应式镜像）。
  Future<void> _addSingleSource() async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['py', 'js'],
    );
    if (res.isEmpty) return;
    final paths = res.map((f) => f.path).whereType<String>().toList();
    final pyPaths =
        paths.where((p) => p.toLowerCase().endsWith('.py')).toList();
    final jsPaths =
        paths.where((p) => p.toLowerCase().endsWith('.js')).toList();
    var imported = 0;
    final errors = <String>[];
    SmartDialog.showLoading(msg: '正在导入…');
    try {
      if (pyPaths.isNotEmpty) {
        final r = await PySourceStore.importFromSaf(
          pyPaths,
          avoidClashDirs: Pref.importedSourceFolders,
        );
        imported += r.imported;
        errors.addAll(r.errors);
        await site.syncPyLocalSources(force: true);
      }
      if (jsPaths.isNotEmpty) {
        final r = await QjsSourceStore.importFromSaf(
          jsPaths,
          avoidClashDirs: Pref.importedSourceFolders,
        );
        imported += r.imported;
        errors.addAll(r.errors);
        await site.syncQjsLocalSources();
      }
    } finally {
      SmartDialog.dismiss(status: SmartStatus.loading);
    }
    if (!mounted) return;
    setState(() {});
    SmartDialog.showToast(
      '已导入 $imported 个${errors.isEmpty ? '' : '，失败 ${errors.length} 个'}',
    );
  }

  /// 单源改名（2.2.4，换源弹窗铅笔同款）：只改名字；本地文件源连磁盘文件
  /// 一起改名（renameSite），手动源只改记录名；改名失败 toast 说明原因。
  Future<void> _renameSingleSource(T4Site s) async {
    final nameCtrl = TextEditingController(text: s.name);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('改名', style: TextStyle(fontSize: 16)),
        content: ClearableTextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: const InputDecoration(labelText: '源名称'),
        ),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Get.back<void>(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final v = nameCtrl.text.trim();
                if (v.isEmpty) {
                  SmartDialog.showToast('名称不能为空');
                  return;
                }
                if (v.contains(RegExp(r'[/\\:*?"<>|]'))) {
                  SmartDialog.showToast('名称不能包含 / \\ : * ? " < > |');
                  return;
                }
                Get.back<String>(result: v);
              },
              child: const Text('保存'),
            ),
          ]),
        ],
      ),
    );
    nameCtrl.dispose();
    if (newName == null || !mounted) return;
    final err = await site.renameSite(s, newName);
    if (!mounted) return;
    if (err != null) {
      SmartDialog.showToast(err);
      return;
    }
    SmartDialog.showToast('已改名');
    setState(() {});
  }

  /// 单源刷新（2.2.4）：重扫本地源（全量同步，新增/删除的文件进出注册表），
  /// 刷完重算个数。
  Future<void> _refreshSingleSource(T4Site s) async {
    SmartDialog.showLoading(msg: '正在刷新…');
    await site.refreshSingleSources();
    SmartDialog.dismiss(status: SmartStatus.loading);
    if (!mounted) return;
    setState(() {});
    SmartDialog.showToast('已刷新 ${s.name}');
  }

  /// 删除单源确认（2.2.4，换源弹窗删除同款）：弹两个选项——「只删列表」
  /// （只从列表拿掉，文件留在手机上；手动源进回收站）/「连同文件一起删」
  /// （连手机上的源文件一起删，删了就没了；仅文件源有此项）。
  /// 删正在用的源 → 自动切到被删源的下一个（末尾则切上一个）。
  Future<void> _confirmDeleteSingleSource(T4Site s) async {
    final fileBacked = SiteController.isFileBackedLocalSite(s);
    final isManual = s.key.startsWith('manual_');
    final content = fileBacked
        ? '「只删列表」只从列表拿掉，文件留在手机上；「连同文件一起删」会同时删除手机上的源文件，删了就没了。'
        : isManual
            ? '只从列表拿掉，可在回收站里恢复。'
            : '只从列表拿掉，刷新后会重新出现。';
    final choice = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          '删除「${s.name}」？',
          style: const TextStyle(fontSize: 16),
        ),
        content: Text(content),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Get.back<void>(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Get.back<int>(result: 0),
              child: const Text('只删列表'),
            ),
            if (fileBacked)
              FilledButton(
                onPressed: () => Get.back<int>(result: 1),
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                  foregroundColor: Theme.of(ctx).colorScheme.onError,
                ),
                child: const Text('连同文件一起删'),
              ),
          ]),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    // 先算下一个源（删之前按卡片当前列表）
    final visible = site.singleSources.toList();
    final index = visible.indexWhere((e) => e.key == s.key);
    T4Site? next;
    if (index >= 0) {
      if (index + 1 < visible.length) {
        next = visible[index + 1];
      } else if (index - 1 >= 0) {
        next = visible[index - 1];
      }
    }
    final wasCurrent = site.current.value?.key == s.key;
    if (choice == 1) {
      final err = await site.deleteSiteWithFile(s);
      if (!mounted) return;
      if (err != null) {
        SmartDialog.showToast(err);
        return;
      }
    } else {
      await site.deleteListOnly(s);
    }
    if (wasCurrent && next != null) site.setCurrent(next);
    if (!mounted) return;
    SmartDialog.showToast(
      choice == 1 ? '已删除源和文件' : (isManual ? '已移入回收站' : '已从列表删除'),
    );
  }

  /// 电视单源上移/下移（2.2.4）：_moveFolder 同款，改完重建。
  void _moveSingleSource(T4Site s, int delta) {
    final keys = site.singleSources.map((e) => e.key).toList();
    final i = keys.indexOf(s.key);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= keys.length) return;
    site.reorderSingleSources(i, j);
    setState(() {});
  }

  /// 接口配置条目（原 itemBuilder 内容提取）：TV 遥控下排序走菜单
  /// 「上移/下移」，去掉 ReorderableListView 拖拽（独立 Scrollable 会
  /// 被方向遍历 same-scrollable 过滤跳过，2026-09-27 实锤）
  Widget _profileTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    SourceProfile p,
    int total,
  ) {
    final isActive = p.id == site.activeProfileId.value;
    final count = site.profileSiteCount(p.id);
    final lastRefresh = p.lastRefresh == 0
        ? ''
        : ' · 上次刷新 ${DateTime.fromMillisecondsSinceEpoch(p.lastRefresh).toString().substring(11, 16)}';
    return _tvMenuAnchor(
      menuActionId: 'sites.profile.$i.menu',
      menuChildren: [
        (label: '刷新', onPressed: () => _refresh(p)),
        (label: '编辑', onPressed: () => _rename(p)),
        if (i > 0) (label: '上移', onPressed: () => _moveProfile(p, -1)),
        if (i < total - 1) (label: '下移', onPressed: () => _moveProfile(p, 1)),
        (label: '删除', onPressed: () => _confirmDeleteProfile(p)),
      ],
      anchor: (menuContext, toggle) => Card(
        key: ValueKey(p.id),
        margin: const EdgeInsets.only(bottom: 6),
        child: DsFocusable(
          showBadge: false,
          borderRadius: 12,
          onActivate: () => _activate(p),
          onMenu: toggle,
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.drag_indicator, size: 18),
            title: Row(
              children: [
                Flexible(
                  child: Text(
                    p.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (isActive) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '当前使用',
                      style: TextStyle(fontSize: 10, color: cs.primary),
                    ),
                  ),
                ],
              ],
            ),
            subtitle: Text(
              count > 0 ? '$count 个站点$lastRefresh' : '未拉取到站点$lastRefresh',
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // RadioGroup 新 API 需上溯重构子树，radio 行为已验证
                Radio<String>(
                  value: p.id,
                  // ignore: deprecated_member_use
                  groupValue: site.activeProfileId.value,
                  // ignore: deprecated_member_use
                  onChanged: (_) => _activate(p),
                ),
                // 三点钮触摸入口（TV 菜单键走行级 onMenu）
                IconButton(
                  tooltip: '更多操作',
                  icon: const Icon(Icons.more_vert, size: 18),
                  onPressed: toggle,
                ),
              ],
            ),
            onTap: () => _activate(p),
          ),
        ),
      ),
    );
  }

  /// 接口电视配置子列表行（TV 遥控：OK 选为默认源 + 菜单键开行菜单
  /// ——编辑/复制链接收进行菜单，2026-09-27 二次反馈 #3）
  Widget _livesSubTile(
    BuildContext context,
    ColorScheme cs,
    int i,
    LiveSource s,
    List<LiveSource> lives,
  ) {
    return _tvMenuAnchor(
      menuActionId: 'sites.lives.$i.menu',
      menuChildren: [
        (
          label: '编辑（UA/EPG 本地调整）',
          onPressed: () => _livesOverrideDialog(s),
        ),
        (
          label: '复制链接',
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: s.url));
            SmartDialog.showToast('已复制链接');
          },
        ),
      ],
      anchor: (menuContext, toggle) => Padding(
        padding: const EdgeInsets.only(left: 8),
        child: DsFocusable(
          showBadge: false,
          borderRadius: 10,
          onActivate: () => _pickDefaultLive(s.url),
          onMenu: toggle,
          child: ListTile(
            dense: true,
            contentPadding: const EdgeInsets.only(left: 16, right: 4),
            leading: Radio<String>(
              // ignore: deprecated_member_use
              value: s.url,
              // ignore: deprecated_member_use
              groupValue: _defaultLiveUrl.isEmpty
                  ? lives.first.url
                  : _defaultLiveUrl,
              // ignore: deprecated_member_use
              onChanged: (_) => _pickDefaultLive(s.url),
            ),
            title: Row(
              children: [
                Flexible(
                  child: Text(
                    s.name.isEmpty ? s.url : s.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (_livesOverridden(s.url)) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '已调',
                      style: TextStyle(fontSize: 10, color: cs.primary),
                    ),
                  ),
                ],
              ],
            ),
            subtitle: Text(
              s.url,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
            ),
            trailing: IconButton(
              tooltip: '更多操作',
              icon: const Icon(Icons.more_vert, size: 18),
              onPressed: toggle,
            ),
            onTap: () => _pickDefaultLive(s.url),
          ),
        ),
      ),
    );
  }

  /// 接口排序（2.1.34）：在 p 所属子集（在线/本地）内移动，另一子集不动；
  /// TV 菜单「上移/下移」与在线卡拖拽共用此口径（onReorderItem 已预校正，
  /// 直接给目标位，不用再 +1 补偿）
  void _moveProfile(SourceProfile p, int delta) {
    final isOnline = SiteController.isOnlineProfile(p);
    final subset = site.profiles
        .where((e) => SiteController.isOnlineProfile(e) == isOnline)
        .toList();
    final i = subset.indexOf(p);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= subset.length) return;
    if (isOnline) {
      site.reorderOnlineProfiles(i, j);
    } else {
      site.reorderLocalProfiles(i, j);
    }
    setState(() {});
  }

  Future<void> _refresh(SourceProfile p) async {
    if (p.url.isEmpty) {
      SmartDialog.showToast('该接口无配置 URL');
      return;
    }
    SmartDialog.showLoading(msg: '拉取配置中…');
    final ok = await site.refreshProfile(p.id);
    SmartDialog.dismiss(status: SmartStatus.loading);
    SmartDialog.showToast(ok ? '已刷新 ${p.name}' : '刷新失败，保留旧站点集');
  }

  /// 编辑接口（名称+配置地址均可改；地址可查看/复制/更新——失效了也能改回来）
  /// 名称+地址 弹窗（新建/编辑共用；字段顺序统一：地址在上、名称在下）。
  /// [liveFields] = 电视地址场景：加 ua/epg 字段（todo4#1/20，播放 UA
  /// 以配置值优先，其次设置全局 UA，见 resolvePlayHeaders）
  Future<({String name, String url, String ua, String epg})?> _nameUrlDialog({
    required String title,
    String name = '',
    String url = '',
    String ua = '',
    String epg = '',
    bool liveFields = false,
    String urlHint = '',
    String nameLabel = '名称',
    String confirmText = '保存',
    bool pickFile = false,
  }) async {
    final nameCtrl = TextEditingController(text: name);
    final urlCtrl = TextEditingController(text: url);
    final uaCtrl = TextEditingController(text: ua);
    final epgCtrl = TextEditingController(text: epg);
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 16)),
        // 可滚动：电视表单（地址+名称+ua+epg）聚焦弹键盘后内容超屏，
        // 不包会 RenderFlex overflow（2026-09-20 实锤 25px）
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClearableTextField(
                controller: urlCtrl,
                autofocus: url.isEmpty || isTvKeyboardSemantics,
                maxLines: 3,
                minLines: 1,
                decoration: InputDecoration(
                  labelText: '地址',
                  hintText: urlHint,
                ),
              ),
              // 本地接口文件（入口在本地包接口卡头 + 号，2.2.2 起；选完预填
              // 进添加对话框；编辑接口时本分支仍在）：PathPicker 选
              // sdcard 上的配置 json → 物理路径写入 file:// 地址。不走
              // file_picker——它返回的是 cache 拷贝路径，系统清缓存后接口刷新
              // 即失效；SAF 解码是真实路径，刷新重读即改即生效
              if (pickFile)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () async {
                      final phys = await PathPicker.pickFile();
                      if (phys == null) return; // 用户取消静默；解析失败已由封装 toast 引导
                      urlCtrl.text = 'file://$phys';
                      if (nameCtrl.text.trim().isEmpty) {
                        nameCtrl.text = p.basenameWithoutExtension(phys);
                      }
                      SmartDialog.showToast('已选本地配置，点「$confirmText」验证');
                    },
                    icon: const Icon(Icons.folder_open, size: 18),
                    label: const Text(
                      '从 sdcard 选本地配置',
                      style: TextStyle(fontSize: 12.5),
                    ),
                  ),
                ),
              const SizedBox(height: 10),
              ClearableTextField(
                controller: nameCtrl,
                decoration: InputDecoration(labelText: nameLabel),
              ),
              if (liveFields) ...[
                const SizedBox(height: 10),
                ClearableTextField(
                  controller: uaCtrl,
                  decoration: const InputDecoration(
                    labelText: 'User-Agent（选填）',
                    hintText: '如 okhttp/3.12.13；留空用设置里的全局 UA',
                  ),
                ),
                const SizedBox(height: 10),
                ClearableTextField(
                  controller: epgCtrl,
                  decoration: const InputDecoration(
                    labelText: 'EPG 地址（选填）',
                    hintText: 'https://.../epg?ch={name}&date={date}',
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back<bool>(result: false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Get.back<bool>(result: true),
            child: Text(confirmText),
          ),
        ],
      ),
    );
    if (ok != true) return null;
    return (
      name: nameCtrl.text.trim(),
      url: urlCtrl.text.trim(),
      ua: uaCtrl.text.trim(),
      epg: epgCtrl.text.trim(),
    );
  }

  Future<void> _rename(SourceProfile p) async {
    final r = await _nameUrlDialog(
      title: '编辑接口',
      name: p.name,
      url: p.url,
      urlHint: '.../config/xxx?pwd=xxx',
      pickFile: true,
    );
    if (r == null) return;
    SmartDialog.showLoading(msg: '保存中…');
    final err = await site.editProfile(
      p.id,
      name: r.name,
      url: r.url,
    );
    SmartDialog.dismiss(status: SmartStatus.loading);
    SmartDialog.showToast(err ?? '已保存');
    if (!mounted) return;
    if (err != null) setState(() {});
  }

  /// 「接口配置·添加在线接口」：[preset] 非空 = 手机推送 do=setting 预填
  /// （(名称, 地址) 预填进表单，TV 端确认后才真正添加并切换）
  Future<void> _addProfile([(String, String)? preset]) async {
    final r = await _nameUrlDialog(
      title: '添加在线接口',
      urlHint: '.../config/xxx?pwd=xxx',
      nameLabel: '名称（留空取域名）',
      confirmText: '添加',
      name: preset?.$1 ?? '',
      url: preset?.$2 ?? '',
    );
    if (r == null || r.url.isEmpty) return;
    // 添加即启用（2026-09-17 需求）：自动切换到新接口并拉取校验（10s 超时），
    // 失败（超时/网络错/0 源）自动回退原接口；失败接口保留可重试/删除
    SmartDialog.showLoading(msg: '添加并切换中…');
    final err = await site.addAndActivateProfile(r.url, name: r.name);
    SmartDialog.dismiss(status: SmartStatus.loading);
    SmartDialog.showToast(
      err ?? '已添加并启用，共 ${site.profileSiteCount(site.activeProfileId.value)} 个源',
    );
    if (!mounted) return;
    setState(() {});
  }

  /// 手动源 添加/编辑 双模式弹窗（docs/ui/SITE-MANUAL-SPLIT-DESIGN.md §五）：
  /// 实现在公共函数 [showManualSourceDialog]（webview 三点菜单「添加 WEB
  /// 源」同源复用）；此处仅转发。本地扫描源不进编辑（sync 覆盖）
  Future<void> _showManualDialog([
    T4Site? editing,
    String? presetName,
    String? presetUrl,
  ]) =>
      showManualSourceDialog(
        context,
        editing: editing,
        presetName: presetName,
        presetUrl: presetUrl,
      );

  Future<void> _exportSites() async {
    final content = site.exportSites();
    final location = await FilePicker.saveFile(
      fileName: 'cmplayer_sites.json',
      type: FileType.custom,
      allowedExtensions: ['json'],
      bytes: utf8.encode(content),
    );
    if (location != null) {
      SmartDialog.showToast('已导出');
    }
  }

  Future<void> _importSites() async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    final file = res.singleOrNull;
    if (file == null) return;
    try {
      final content = await file.xFile.readAsString();
      final result = site.importConfigJson(content);
      SmartDialog.showToast('导入完成：新增 ${result.added}，更新 ${result.updated}');
    } catch (e) {
      SmartDialog.showToast('导入失败：$e');
    }
  }

  /// 编辑电视地址（名称/地址/ua/epg 均可改；启用项地址变更时 customLiveUrl 同步）
  Future<void> _renameLive(
    ({String name, String url, String ua, String epg}) p,
  ) async {
    final r = await _nameUrlDialog(
      title: '编辑电视地址',
      name: p.name,
      url: p.url,
      ua: p.ua,
      epg: p.epg,
      liveFields: true,
      urlHint: 'http://.../live.txt 或 .m3u',
    );
    final newUrl = r?.url ?? '';
    if (r == null || newUrl.isEmpty) return;
    final newName = r.name;
    final active = _activeLiveUrl == p.url;
    final list = _liveProfiles()
        .map(
          (e) => e.url == p.url
              ? (name: newName, url: newUrl, ua: r.ua, epg: r.epg)
              : e,
        )
        .toList();
    _saveLiveProfiles(list);
    // 启用项地址变了 → customLiveUrl 同步（保持启用态）
    if (active && newUrl != p.url) {
      GStorage.setting.put(SettingBoxKey.customLiveUrl, newUrl);
      SiteBackup.save();
    }
    _notifyLiveSourceChanged();
    setState(() {});
  }

  /// 添加电视地址：地址必填，名称选填（空用地址尾段）；可保存多个随时切换
  Future<void> _addLiveProfile() async {
    final r = await _nameUrlDialog(
      title: '添加电视地址',
      liveFields: true,
      urlHint: 'http://.../live.txt 或 .m3u',
      nameLabel: '名称（选填，如「我的IPTV」）',
      confirmText: '添加',
    );
    if (r == null || r.url.isEmpty) return;
    final url = r.url;
    final name = r.name.isNotEmpty
        ? r.name
        : url.split('/').last.split('.').first;
    final list = _liveProfiles()
      ..add((name: name, url: url, ua: r.ua, epg: r.epg));
    _saveLiveProfiles(list);
    setState(() {});
    _activateLiveUrl(url);
  }

  /// 添加电视文件：选手机上的 .m3u/.txt → 按文件名起名、file:// 地址
  /// 入库，与手动加链接同一张表（改名/删除/排序走同一 ⋮ 菜单）；已加过
  /// 同一文件时不重复加，直接切过去。
  Future<void> _addLiveProfileFromFile() async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['m3u', 'txt'],
    );
    final file = res.singleOrNull;
    final path = file?.path;
    if (path == null || path.isEmpty) {
      if (file != null) SmartDialog.showToast('选中的文件没有路径，换个文件试试');
      return; // 用户取消静默
    }
    final profile = LiveProfiles.fromFilePath(path);
    if (_liveProfiles().any((e) => e.url == profile.url)) {
      _activateLiveUrl(profile.url); // 已加过：直接切过去
      return;
    }
    final list = _liveProfiles()..add(profile);
    _saveLiveProfiles(list);
    setState(() {});
    _activateLiveUrl(profile.url);
  }

  /// 源级启停（SOURCE-CHECK-DESIGN §3.2 / §五-8）：条目 ⋮ 菜单「禁用/启用」。
  /// 禁用首页源需确认（禁用后首页回落跟随点播，不自动恢复）
  Future<void> _toggleSiteDisabled(T4Site s) async {
    final disabling = !site.isSiteDisabled(s.key);
    if (disabling && site.homeSiteKey.value == s.key) {
      final ok = await confirmAction(
        context,
        content: '「${s.name}」是首页源，禁用后首页将回落到第一个可用源。确定禁用？',
      );
      if (!ok) return;
    }
    disabling ? site.disableSites([s.key]) : site.enableSites([s.key]);
    setState(() {});
    SmartDialog.showToast(disabling ? '已禁用「${s.name}」' : '已启用「${s.name}」');
  }

  /// Web 源「默认全屏打开」切换（2026-10-19）：只对 isWeb 源有语义；
  /// 勾上后切到该源（首页/点播内容区让位 WebPane）即自动进全屏路由
  void _toggleWebDefaultFullscreen(T4Site s) {
    final next = !site.isWebFullscreenDefault(s.key);
    site.setWebFullscreenDefault(s.key, next);
    setState(() {});
    SmartDialog.showToast(
      next ? '「${s.name}」切过去将自动全屏' : '「${s.name}」已取消默认全屏',
    );
  }

  /// 删除手动源 → 软删进回收站（SOURCE-CHECK-DESIGN §3.3，D8 统一软删）
  Future<void> _deleteManualSite(BuildContext context, T4Site s) async {
    final ok = await confirmAction(
      context,
      content: '确定删除「${s.name}」？该源的收藏与历史不受影响，删除后将移入回收站，30 天内可恢复。',
    );
    if (ok) {
      await site.trashSites([s.key], from: 'manual');
      setState(() {});
      _reloadTrashCount();
      SmartDialog.showToast('已移入回收站');
    }
  }

  /// 放入 dr3 示例源（todo4#6）：内置种子释放到 spider/dr3/（已存在不覆盖）
  /// → 触发 sync 入库。播放需 QJS 引擎插件 1.0.2+（2026-09-27 合并 drpy3
  /// 运行时，fjs 已下架），文件本身可先备着。
  /// 2026-09-28 种子名对齐 demo-sources 源包（百忙无果d3.js，同内容文件）
  /// ——装源包直接覆盖种子；旧种子名（百忙无果1.js）重命名迁移防重复源。
  /// 新增能力探针源（docs/DR3-PROBE-DESIGN.md）后改清单遍历释放。
  /// 资产文件同名（目录声明自动进包，无独立资产名）。
  static const _dr3Samples = <String>['百忙无果d3.js', 'dr3能力探针.js'];

  Future<void> _seedDr3Sample() async {
    try {
      final dirPath = await Drpy3SourceStore.localDirPath();
      final dir = Directory(dirPath);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final legacy = File('$dirPath/百忙无果1.js');
      if (legacy.existsSync()) {
        final dst = File('$dirPath/百忙无果d3.js');
        if (!dst.existsSync()) legacy.renameSync(dst.path);
        await SiteController.to.syncDrpy3LocalSources();
        SmartDialog.showToast('示例源已迁移为 spider/dr3/百忙无果d3.js');
        return;
      }
      var seeded = 0;
      var existed = 0;
      for (final name in _dr3Samples) {
        final dst = File('$dirPath/$name');
        if (dst.existsSync()) {
          existed++;
          continue;
        }
        final data = await rootBundle.load('assets/drpy3/samples/$name');
        await dst.writeAsBytes(data.buffer.asUint8List(), flush: true);
        seeded++;
      }
      await SiteController.to.syncDrpy3LocalSources();
      if (seeded == 0) {
        SmartDialog.showToast('示例源已全部存在（spider/dr3/，共 $existed 个）');
      } else {
        // dr3 可用性锚点 = QJS 引擎插件（安装且启用），与 fjs 插件无关
        final av = await Drpy3Service.availability();
        SmartDialog.showToast(
          av.usable
              ? '已放入 $seeded 个示例源到 spider/dr3/，源列表即现 (DR3) 源'
              : '已放入 $seeded 个示例源到 spider/dr3/（播放需先安装并启用 QJS 引擎插件）',
        );
      }
    } catch (e) {
      SmartDialog.showToast('放入失败：$e');
    }
  }

  /// 删除接口源 → 软删进回收站（同 D8；接口刷新会重新收录属预期，
  /// 回收站恢复撞 key 时跳过并提示）
  Future<void> _deleteSite(BuildContext context, T4Site s) async {
    final ok = await confirmAction(
      context,
      content: '确定删除「${s.name}」？删除后将移入回收站，30 天内可恢复；接口刷新后该源会重新出现。',
    );
    if (ok) {
      await site.trashSites([s.key], from: 'profile');
      setState(() {});
      _reloadTrashCount();
      SmartDialog.showToast('已移入回收站');
    }
  }

  /// 测活：CMS 用 probe 诊断文案（区分网页误填/格式错误/可用统计），
  /// 其余走 T4Client.ping（内部已分流 py/qjs/drpy3/t4）
  Future<void> _pingSite(T4Site s) async {
    SmartDialog.showLoading(msg: '测试中…');
    String msg;
    try {
      if (s.isCms) {
        msg = await CmsClient(s).probe();
      } else {
        final ok = await T4Client(s).ping();
        msg = ok ? '${s.name} 连通正常' : '${s.name} 连接失败';
      }
    } catch (e) {
      msg = '测试失败：$e';
    }
    SmartDialog.dismiss(status: SmartStatus.loading);
    SmartDialog.showToast(msg);
  }
}

/// 手动源条目卡（docs/ui/SITE-MANUAL-SPLIT-DESIGN.md §4.2）：radio（当前
/// 源）+ 名称+类型徽标 / 地址 + trailing 测活/编辑/删除。本地扫描源徽标
/// 描边样式且无编辑钮（名称/地址由扫描器管理，改了会被 sync 覆盖）。
/// TV 三点菜单统一组件已提升共享（pages/common/focus/tv_menu_anchor.dart）。
class _ManualSourceCard extends StatelessWidget {
  final T4Site site;
  final bool isCurrent;
  final String badge;
  final bool disabled;
  final VoidCallback onPing;
  final VoidCallback? onEdit;
  final VoidCallback onToggleDisable;
  final VoidCallback onDelete;

  /// Web 源「默认全屏打开」切换（null = 非 Web 源，不显示菜单项）
  final VoidCallback? onToggleWebFullscreen;

  /// UiActions 菜单开关 id（sites.manual.<i>.menu）
  final String? menuActionId;

  const _ManualSourceCard({
    required this.site,
    required this.isCurrent,
    required this.badge,
    required this.onPing,
    required this.onEdit,
    required this.onToggleDisable,
    required this.onDelete,
    this.onToggleWebFullscreen,
    this.disabled = false,
    this.menuActionId,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isLocal = badge.endsWith('·本地');
    // TV 遥控收纳（2026-09-27 用户拍板，移动端一致）：测活/编辑/删除收
    // 进三点菜单，行可聚焦——OK 切换、菜单键开菜单
    return TvMenuAnchor(
      menuActionId: menuActionId,
      menuChildren: [
        (label: '测活', onPressed: onPing),
        if (onEdit != null) (label: '编辑', onPressed: onEdit),
        (label: disabled ? '启用' : '禁用', onPressed: onToggleDisable),
        if (onToggleWebFullscreen != null)
          (
            label: SiteController.to.isWebFullscreenDefault(site.key)
                ? '关闭默认全屏'
                : '默认全屏打开',
            onPressed: onToggleWebFullscreen,
          ),
        (label: '删除', onPressed: onDelete),
      ],
      anchor: (menuContext, toggle) => Card(
        margin: const EdgeInsets.only(bottom: 7),
        shape: isCurrent
            ? RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: cs.primary.withValues(alpha: 0.35)),
              )
            : null,
        child: DsFocusable(
          showBadge: false,
          borderRadius: 12,
          onActivate: () {
            SiteController.to.setCurrent(site);
            SmartDialog.showToast('已切换到 ${site.name}');
          },
          onMenu: toggle,
          child: ListTile(
            dense: true,
            leading: Icon(
              isCurrent ? Icons.radio_button_checked : Icons.radio_button_off,
              color: isCurrent ? cs.primary : cs.outline,
              size: 20,
            ),
            title: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    site.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    // 禁用态：灰显 + 划线（§五-8 源管理页灰显）
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: disabled ? cs.outline : null,
                      decoration: disabled ? TextDecoration.lineThrough : null,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: disabled
                        ? cs.outline.withValues(alpha: 0.10)
                        : isLocal
                        ? null
                        : cs.primary.withValues(alpha: 0.08),
                    border: isLocal || disabled
                        ? Border.all(color: cs.outline.withValues(alpha: 0.4))
                        : null,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    disabled ? '已禁用' : badge,
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: isLocal || disabled
                          ? FontWeight.w400
                          : FontWeight.w600,
                      color: disabled
                          ? cs.onSurfaceVariant
                          : isLocal
                          ? cs.onSurfaceVariant
                          : cs.primary,
                    ),
                  ),
                ),
              ],
            ),
            subtitle: Text(
              site.api,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
            ),
            trailing: IconButton(
              tooltip: '更多操作',
              icon: const Icon(Icons.more_vert, size: 18),
              onPressed: toggle,
            ),
            onTap: () {
              SiteController.to.setCurrent(site);
              SmartDialog.showToast('已切换到 ${site.name}');
            },
          ),
        ),
      ),
    );
  }
}
