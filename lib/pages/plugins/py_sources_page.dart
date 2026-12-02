import 'dart:io' show Directory, File;

import 'package:collection/collection.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/qjs_plugin/qjs_source_store.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/recursive_list.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/utils/wide_layout.dart';

/// py 源管理页（docs/plugin/PY-PLUGIN-DESIGN.md §6.5）：
/// 双 Tab（在线源缓存 / 本地源）独立搜索与多选状态，TabBarView 左右滑动切换
/// （对齐设置页 Tab 交互）。
/// - 在线源缓存区：搜索 / 单个与批量多选清理 / 检查更新（首用自动缓存）
/// - 本地源区：扫描自动发现 / SAF 批量导入 / 编辑 / 删除 / 批量设置三开关 /
///   批量按文件头重置元数据
class PySourcesPage extends StatefulWidget {
  const PySourcesPage({super.key});

  @override
  State<PySourcesPage> createState() => _PySourcesPageState();
}

class _PySourcesPageState extends State<PySourcesPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final TabController _tabController =
      TabController(length: 2, vsync: this);

  /// 首次后台刷新是否已回来（决定权限/插件门禁是否生效）。
  /// 首帧不等它：源列表数据 SiteController 已在内存，先渲染再校正，
  /// 否则打开页面要等「权限探测 ×2 + 73 个源扫描」全部跑完才见内容。
  bool _initialized = false;

  /// 后台同步中：只驱动顶栏转圈，不挡列表
  bool _syncing = false;
  bool _installed = true;
  bool _storageGranted = true;
  bool _busy = false;

  /// pyCacheIndex 快照（每次刷新取一次；构建期逐 tile 读 Hive 是卡顿源）
  Map<String, dynamic> _cacheIndex = const {};

  /// 后台刷新并发合并（initState / resume / 手动刷新可能叠加）
  Future<void>? _refreshInflight;

  // —— 两个 Tab 的搜索与多选状态完全独立 ——
  String _searchOnline = '';
  String _searchLocal = '';
  bool _multiOnline = false;
  bool _multiLocal = false;
  final _selOnline = <String>{};
  final _selLocal = <String>{};

  bool get _onlineTab => _tabController.index == 0;
  bool get _multiSelect => _onlineTab ? _multiOnline : _multiLocal;
  Set<String> get _currentSelected => _onlineTab ? _selOnline : _selLocal;

  List<T4Site> get _onlineSites => SiteController.to.sites
      .where((s) => s.sourceType == 'py-online' && s.api.contains('.py'))
      .toList();

  List<T4Site> get _localSites => SiteController.to.sites
      .where((s) => s.sourceType == 'py-local')
      .toList();

  Map<String, dynamic> _infoOf(String siteKey) {
    final v = _cacheIndex[siteKey];
    return v is Map ? Map<String, dynamic>.from(v) : const {};
  }

  /// 缓存索引变更后重取快照（清理/更新/导入等写操作收尾）
  void _reloadIndexSnapshot() {
    _cacheIndex = PySourceStore.cacheIndexSnapshot();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 自动化通道（真机删除失效条目无法坐标盲点）：删列表中第一个失效源
    UiActions.bindScope('pysources', {
      'pysources.tab.online': () => _switchTab(0),
      'pysources.tab.local': () => _switchTab(1),
      'pysources.lost.del': () {
        final lost = _localSites
            .where((s) => PySourceStore.isLocalSourcePresent(s.key) == false)
            .toList();
        if (lost.isEmpty) {
          SmartDialog.showToast('无失效条目');
        } else {
          _deleteLocal(lost.first);
        }
      },
    });
    _tabController.addListener(() {
      if (_tabController.indexIsChanging) return;
      setState(() {}); // 切 Tab 刷新 appbar/底栏的多选与计数
    });
    // 先拿一次索引快照（单次 Hive 读），首帧即可正确渲染缓存角标；
    // 全量扫描/哈希交给后台，不阻塞打开
    _cacheIndex = PySourceStore.cacheIndexSnapshot();
    _refresh();
  }

  @override
  void dispose() {
    UiActions.unbindOwner('pysources');
    WidgetsBinding.instance.removeObserver(this);
    _tabController.dispose();
    super.dispose();
  }

  /// 语义化切 Tab（自动化通道用，替代坐标点击两个 Tab 标签）
  void _switchTab(int index) {
    if (_tabController.index == index) return;
    setState(() => _tabController.index = index);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统「所有文件访问」页授权返回后自动刷新权限状态；
    // 扫描不强制（15s 去重窗口内复用上次结果，避免每次切回都重扫）
    if (state == AppLifecycleState.resumed && PlatformUtils.isAndroid) {
      _refresh();
    }
  }

  Future<void> _refresh({bool force = false}) {
    final existing = _refreshInflight;
    if (existing != null) return existing;
    return _refreshInflight = _doRefresh(force: force).whenComplete(() {
      _refreshInflight = null;
    });
  }

  Future<void> _doRefresh({required bool force}) async {
    if (mounted) setState(() => _syncing = true);
    // 安装/权限探测是两次平台通道往返，并行跑；结果直接喂给扫描，
    // 避免 sync 内部再探一次权限（canReallyWrite 会做一次文件写探测）
    final results = await Future.wait([
      PyPluginManager.isInstalled(),
      PyPluginManager.hasStoragePermission(),
    ]);
    final installed = results[0];
    final granted = results[1];
    if (granted) {
      // 扫描在后台 isolate + 落库走批量窗口（见 syncPyLocalSources）；
      // 15s 内刚扫过则直接复用（启动扫描通常已覆盖），手动刷新强制重扫
      await SiteController.to.syncPyLocalSources(
        force: force,
        storageGranted: true,
      );
    }
    if (!mounted) return;
    setState(() {
      _syncing = false;
      _initialized = true;
      _installed = installed;
      _storageGranted = granted;
      _cacheIndex = PySourceStore.cacheIndexSnapshot();
    });
  }

  List<T4Site> _filtered(List<T4Site> list, String search) {
    if (search.isEmpty) return list;
    final q = search.toLowerCase();
    return list
        .where((s) => s.name.toLowerCase().contains(q) || s.key.toLowerCase().contains(q))
        .toList();
  }

  // ============ 操作 ============

  Future<void> _requestStorage() async {
    final err = await PyPluginManager.ensureStoragePermission();
    if (err != null) SmartDialog.showToast(err);
    _refresh(force: true);
  }

  Future<void> _clearOne(T4Site site) async {
    final ok = await confirmAction(context,
        content: '清理「${site.name}」的本地缓存？源条目保留，下次使用自动重新下载。',
        confirmText: '清理');
    if (!ok) return;
    try {
      await PySourceStore.clearCache(site);
      SmartDialog.showToast('已清理');
    } catch (e) {
      SmartDialog.showToast('清理失败：$e');
    }
    if (!mounted) return;
    setState(_reloadIndexSnapshot);
  }

  Future<void> _clearSelectedOnline() async {
    if (_selOnline.isEmpty) return;
    final ok = await confirmAction(context,
        content: '清理选中的 ${_selOnline.length} 个在线源缓存？源条目保留。',
        confirmText: '批量清理');
    if (!ok) return;
    var n = 0;
    for (final key in _selOnline) {
      final site = _onlineSites.firstWhereOrNull((s) => s.key == key);
      if (site == null) continue;
      try {
        await PySourceStore.clearCache(site);
        n++;
      } catch (_) {}
    }
    SmartDialog.showToast('已清理 $n 个');
    if (!mounted) return;
    setState(() {
      _multiOnline = false;
      _selOnline.clear();
      _reloadIndexSnapshot();
    });
  }

  Future<void> _checkUpdate(List<T4Site> targets) async {
    if (targets.isEmpty || _busy) return;
    setState(() => _busy = true);
    SmartDialog.showLoading(msg: '正在检查更新…');
    var updated = 0, latest = 0;
    final failed = <String>[];
    for (final site in targets) {
      try {
        if (await PySourceStore.checkUpdate(site)) {
          updated++;
        } else {
          latest++;
        }
      } catch (e) {
        failed.add(site.name);
      }
    }
    SmartDialog.dismiss(status: SmartStatus.loading);
    SmartDialog.showToast(
      '检查完成：$updated 个已更新 / $latest 个已是最新'
      '${failed.isEmpty ? '' : ' / ${failed.length} 个失败（${failed.take(2).join('、')}…）'}',
    );
    if (mounted) {
      setState(() {
        _busy = false;
        _reloadIndexSnapshot();
      });
    }
  }

  Future<void> _importLocal() async {
    try {
      final res = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['py'],
      );
      if (res.isEmpty) return;
      SmartDialog.showLoading(msg: '正在导入…');
      final result = await PySourceStore.importFromSaf(
          res.map((f) => f.path).whereType<String>().toList());
      SmartDialog.dismiss(status: SmartStatus.loading);
      // 刚拷入新文件：必须强制重扫（15s 去重窗口不能挡住导入结果）
      await SiteController.to.syncPyLocalSources(force: true);
      SmartDialog.showToast(
        '已导入 ${result.imported} 个${result.errors.isEmpty ? '' : '，失败 ${result.errors.length} 个'}',
      );
      if (!mounted) return;
      setState(() {});
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入失败：$e');
    }
  }

  /// 导入文件夹：选一个文件夹，里面的 .py/.js 一次全导成源。
  /// 直接读原文件夹，不复制文件——文件夹路径持久化进导入列表，
  /// 以后同步时一并扫描，文件夹内新增/删除/修改自动跟进。
  /// py 递归 2 层、js 只扫顶层（与各路扫描一致）；同名撞 key 时
  /// 后扫的覆盖（导入列表越靠后优先级越高），撞输的计入失败。
  Future<void> _importFolder() async {
    try {
      // 没权限先走授权流程（系统页 / SAF 文件夹授权），别直接进选择器：
      // 否则用户授权了文件夹，扫描却因 dart:io 列不出文件报 0 个
      if (!await StoragePermission.has()) {
        final err = await StoragePermission.ensureCompatible();
        if (err != null) {
          SmartDialog.showToast(err);
          return;
        }
      }
      final folderPath = await PathPicker.pickDirectory();
      if (folderPath == null) return; // 用户取消或解析失败（PathPicker 已 toast）
      final dir = Directory(folderPath);
      if (!dir.existsSync()) {
        SmartDialog.showToast('文件夹不存在或无法访问');
        return;
      }
      // 可读性探测：目录 stat 得通但列不出 = 没权限，别当成空文件夹
      // 走扫描报 0 个（SAF 授权未放行直接路径时就是这个表现）
      var readable = true;
      try {
        dir.listSync();
      } catch (_) {
        readable = false;
      }
      if (!readable) {
        // 异步等待后用 context 前先检查 mounted（静态检查 use_build_context_synchronously）
        if (!mounted) return;
        final ok = await confirmAction(
          context,
          content: '文件夹无法读取：请先在系统设置里给烛龙开「所有文件访问」权限，否则导入的源读不出来。',
          confirmText: '去开启',
        );
        if (!mounted) return;
        if (ok) await _requestStorage();
        return;
      }
      SmartDialog.showLoading(msg: '正在导入文件夹…');
      // 枚举候选（复用扫描逻辑，不复制文件）
      final pyScanned =
          await PySourceStore.scanLocalSourcesParsedIn([folderPath]);
      final jsScanned = QjsSourceStore.scanLocalSitesIn([folderPath]);
      // 跳过计数：walk 一次（比扫描多探几层，把超深文件也计入跳过），
      // 排除已是候选的文件
      final pyPaths = pyScanned.map((s) => s.path).toSet();
      final jsPaths = jsScanned.map((s) => s.api).toSet();
      final dirDepth =
          dir.uri.pathSegments.where((s) => s.isNotEmpty).length;
      var skipped = 0;
      for (final f in listFilesDeep(dir, maxDepth: 10)) {
        if (pyPaths.contains(f.path)) continue;
        final depth =
            f.uri.pathSegments.where((s) => s.isNotEmpty).length;
        if (depth == dirDepth + 1 && jsPaths.contains(f.path)) continue;
        skipped++;
      }
      // 持久化文件夹（去重）：以后同步时一并扫描
      final folders = Pref.importedSourceFolders;
      if (!folders.contains(folderPath)) {
        Pref.importedSourceFolders = [...folders, folderPath];
      }
      // 同步（强制重扫，绕过 15s 去重窗口）
      final beforeKeys = SiteController.to.sites.map((s) => s.key).toSet();
      await SiteController.to.syncPyLocalSources(force: true);
      await SiteController.to.syncQjsLocalSources();
      SmartDialog.dismiss(status: SmartStatus.loading);
      // 报数：新增 / 失败（撞 key 被覆盖、回收站、解析失败）/ 跳过
      final afterSites = SiteController.to.sites;
      final afterKeys = afterSites.map((s) => s.key).toSet();
      var newPy = 0, newJs = 0;
      String? firstNewKey;
      final failed = <String>[];
      for (final s in pyScanned) {
        final key = '${PySourceStore.localKeyPrefix}${s.stem}';
        if (!afterKeys.contains(key)) {
          failed.add(s.stem);
          continue;
        }
        if (!beforeKeys.contains(key)) {
          newPy++;
          firstNewKey ??= key;
          continue;
        }
        // 已存在：撞 key 且解析路径不是本文件 = 被别处同名文件覆盖
        if (PySourceStore.localSourcePath(key) != s.path) {
          failed.add(s.stem);
        }
      }
      for (final s in jsScanned) {
        final stem = s.key.substring(QjsSourceStore.localKeyPrefix.length);
        if (!afterKeys.contains(s.key)) {
          failed.add(stem);
          continue;
        }
        if (!beforeKeys.contains(s.key)) {
          newJs++;
          firstNewKey ??= s.key;
          continue;
        }
        final existing = afterSites.firstWhereOrNull((e) => e.key == s.key);
        if (existing != null && existing.api != s.api) {
          failed.add(stem);
        }
      }
      // 导入成功后当前源为空时自动选第一个新导入的源：全新安装时首页
      // 跟随 current，导入不设 current 的话首页仍提示配置接口
      final firstKey = firstNewKey;
      if (SiteController.to.current.value == null && firstKey != null) {
        final first = afterSites.firstWhereOrNull((e) => e.key == firstKey);
        if (first != null) SiteController.to.setCurrent(first);
      }
      // 文件夹里一个文件都没有时别报“已导入 0 个”——那是空文件夹，
      // 不是导入失败（读不到的情况前面已拦截，不会走到这里）
      if (newPy == 0 && newJs == 0 && failed.isEmpty && skipped == 0) {
        SmartDialog.showToast('文件夹为空，未导入任何源');
      } else {
        SmartDialog.showToast(
          '已导入 $newPy 个 py、$newJs 个 js，失败 ${failed.length} 个，跳过 $skipped 个'
          '${failed.isEmpty ? '' : '（${failed.take(2).join('、')}…）'}',
        );
      }
      if (!mounted) return;
      setState(() {});
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入失败：$e');
    }
  }

  Future<void> _deleteLocal(T4Site site) async {
    final ok = await confirmAction(context,
        content: '删除本地源「${site.name}」？将删除 sdcard 上的源文件，不可恢复。',
        confirmText: '删除');
    if (!ok) return;
    await PySourceStore.deleteLocal(site.key);
    SiteController.to.removeSite(site.key);
    SmartDialog.showToast('已删除');
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _deleteSelectedLocal() async {
    final targets = _localSites.where((s) => _selLocal.contains(s.key)).toList();
    if (targets.isEmpty) return;
    final ok = await confirmAction(context,
        content: '删除选中的 ${targets.length} 个本地源？将删除 sdcard 上的源文件，不可恢复。',
        confirmText: '批量删除');
    if (!ok) return;
    for (final site in targets) {
      await PySourceStore.deleteLocal(site.key);
      SiteController.to.removeSite(site.key);
    }
    SmartDialog.showToast('已删除 ${targets.length} 个');
    if (!mounted) return;
    setState(() {
      _multiLocal = false;
      _selLocal.clear();
    });
  }

  Future<void> _editLocal(T4Site site) async {
    final updated = await _showEditSheet(site);
    if (updated == null) return;
    SiteController.to.updateSite(updated);
    SmartDialog.showToast('已保存');
    if (!mounted) return;
    setState(() {});
  }

  /// 编辑本地源：名称 / 可搜索 / 可快搜 / 可筛选 / ext
  Future<T4Site?> _showEditSheet(T4Site site) {
    final name = TextEditingController(text: site.name);
    final ext = TextEditingController(text: site.ext);
    var searchable = site.searchable != 0;
    var quickSearch = site.quickSearch != 0;
    var filterable = site.filterable != 0;
    final cs = Theme.of(context).colorScheme;
    return showDialog<T4Site>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => AlertDialog(
          title: Text('编辑 ${site.key}', style: const TextStyle(fontSize: 16)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ClearableTextField(
                  controller: name,
                  // TV 语义下才 autofocus（readOnly 接管后不弹 IME）
                  autofocus: isTvKeyboardSemantics,
                  decoration: const InputDecoration(labelText: '源名称'),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('可搜索', style: TextStyle(fontSize: 14)),
                  value: searchable,
                  onChanged: (v) => setSheet(() => searchable = v),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('可快搜', style: TextStyle(fontSize: 14)),
                  value: quickSearch,
                  onChanged: (v) => setSheet(() => quickSearch = v),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('可筛选', style: TextStyle(fontSize: 14)),
                  value: filterable,
                  onChanged: (v) => setSheet(() => filterable = v),
                ),
                ClearableTextField(
                  controller: ext,
                  decoration: const InputDecoration(
                    labelText: 'ext 配置（选填，JSON 或字符串）',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Get.back<void>(), child: const Text('取消')),
            FilledButton(
              onPressed: () {
                final newName = name.text.trim();
                if (newName.isEmpty) {
                  SmartDialog.showToast('名称不能为空');
                  return;
                }
                Get.back<T4Site>(result: site.copyWithLocal(
                  name: newName,
                  searchable: searchable ? 1 : 0,
                  quickSearch: quickSearch ? 1 : 0,
                  filterable: filterable ? 1 : 0,
                  ext: ext.text.trim(),
                ));
              },
              style: FilledButton.styleFrom(
                  backgroundColor: cs.primary, foregroundColor: cs.onPrimary),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
  }

  /// 批量设置所选本地源的三开关（初值取第一个所选源）
  Future<void> _batchSetFlags() async {
    final targets =
        _localSites.where((s) => _selLocal.contains(s.key)).toList();
    if (targets.isEmpty) {
      SmartDialog.showToast('请先勾选本地 py 源');
      return;
    }
    final flags = await _showFlagsSheet(targets.first);
    if (flags == null) return;
    for (final site in targets) {
      SiteController.to.updateSite(
        site.copyWithLocal(
          searchable: flags.searchable,
          quickSearch: flags.quickSearch,
          filterable: flags.filterable,
        ),
      );
    }
    SmartDialog.showToast('已更新 ${targets.length} 个源的三项开关');
    if (mounted) setState(() {});
  }

  /// 三开关批量设置弹窗（初值取第一个所选源）
  Future<({int searchable, int quickSearch, int filterable})?>
      _showFlagsSheet(T4Site sample) {
    var searchable = sample.searchable != 0;
    var quickSearch = sample.quickSearch != 0;
    var filterable = sample.filterable != 0;
    final cs = Theme.of(context).colorScheme;
    return showDialog<({int searchable, int quickSearch, int filterable})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => AlertDialog(
          title: Text('批量设置（${_selLocal.length} 个源）',
              style: const TextStyle(fontSize: 16)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('可搜索', style: TextStyle(fontSize: 14)),
                value: searchable,
                onChanged: (v) => setSheet(() => searchable = v),
              ),
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('可快搜', style: TextStyle(fontSize: 14)),
                value: quickSearch,
                onChanged: (v) => setSheet(() => quickSearch = v),
              ),
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('可筛选', style: TextStyle(fontSize: 14)),
                value: filterable,
                onChanged: (v) => setSheet(() => filterable = v),
              ),
            ],
          ),
          actions: [
            TextButton(
                autofocus: true,
                onPressed: () => Get.back<void>(), child: const Text('取消')),
            FilledButton(
              onPressed: () => Get.back<
                  ({int searchable, int quickSearch, int filterable})>(
                result: (
                  searchable: searchable ? 1 : 0,
                  quickSearch: quickSearch ? 1 : 0,
                  filterable: filterable ? 1 : 0,
                ),
              ),
              style: FilledButton.styleFrom(
                  backgroundColor: cs.primary, foregroundColor: cs.onPrimary),
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
  }

  /// 批量按源文件 @header 重置元数据（用户定稿）：重读文件头覆盖
  /// 名称/三开关/类型/图标（ext 保留），appliedSha 同步更新。
  Future<void> _batchResetHeader() async {
    final targets =
        _localSites.where((s) => _selLocal.contains(s.key)).toList();
    if (targets.isEmpty) {
      SmartDialog.showToast('请先勾选本地 py 源（在线源缓存不支持此操作）');
      return;
    }
    final ok = await confirmAction(context,
        content: '将重读所选 ${targets.length} 个本地源文件的 @header，'
            '按文件头重新应用名称/可搜索/可快搜/可筛选/类型/图标（ext 保留），'
            '确定继续？',
        confirmText: '重置');
    if (!ok) return;
    var okCount = 0;
    final failed = <String>[];
    for (final site in targets) {
      try {
        final f = File(PySourceStore.localSourcePath(site.key));
        final parsed = PySourceStore.parseLocalSource(
            f.uri.pathSegments.last, f.readAsBytesSync());
        SiteController.to.updateSite(parsed.site.copyWithLocal(
          ext: site.ext,
        ));
        PySourceStore.markAppliedSha(site.key, parsed.sha);
        okCount++;
      } catch (_) {
        failed.add(site.name);
      }
    }
    SmartDialog.showToast(
        '已重置 $okCount 个${failed.isEmpty ? '' : '，失败 ${failed.length} 个（${failed.take(2).join('、')}）'}');
    if (mounted) setState(() {});
  }

  // ============ UI ============

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 16,
          title: Text(_multiSelect
              ? '已选 ${_currentSelected.length} 项'
              : 'Python 爬虫源'),
          actions: [
            if (_multiSelect) ...[
              TextButton(
                onPressed: _selectAllCurrent,
                child: Text(_isAllSelected ? '反选' : '全选'),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                onPressed: () => setState(() {
                  _multiOnline = false;
                  _multiLocal = false;
                  _selOnline.clear();
                  _selLocal.clear();
                }),
              ),
            ] else ...[
              IconButton(
                tooltip: 'py 源性能设置',
                icon: const Icon(Icons.tune, size: 20),
                onPressed: _showPrefetchSetting,
              ),
              IconButton(
                tooltip: '重新扫描（本地源目录有新增/删除的 .py 后点此刷新）',
                icon: _syncing
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.refresh, size: 20),
                onPressed: _syncing ? null : () => _refresh(force: true),
              ),
              IconButton(
                tooltip: 'SAF 批量导入 .py（拷贝到本地源目录）',
                icon: _busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.file_upload_outlined, size: 20),
                onPressed: _busy ? null : _importLocal,
              ),
              IconButton(
                tooltip: '导入文件夹（直接读原文件夹，.py/.js 一次全导）',
                icon: _busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.folder_open, size: 20),
                // 没权限时禁用（与多选按钮同款门禁）：先点页面里的
                // 「授权文件访问」走授权流程，别直接进选择器
                onPressed: _busy || !_initialized || !_storageGranted
                    ? null
                    : _importFolder,
              ),
              IconButton(
                tooltip: '多选操作',
                icon: const Icon(Icons.checklist, size: 20),
                onPressed: !_initialized || !_storageGranted
                    ? null
                    : () => setState(() {
                        _onlineTab ? _multiOnline = true : _multiLocal = true;
                      }),
              ),
            ],
            const SizedBox(width: 4),
          ],
          bottom: TabBar(
            controller: _tabController,
            dividerColor: cs.outlineVariant,
            onTap: (_) => setState(() {}),
            tabs: const [
              Tab(text: '在线源缓存'),
              Tab(text: '本地源'),
            ],
          ),
        ),
        // 首帧不等后台探测：先渲染列表（源数据 SiteController 已在内存），
        // 权限/插件门禁在首次探测回来后校正——否则打开页面要等
        // 两次平台通道 + 全量扫描才见内容
        body: _initialized && !_storageGranted
            ? _gate(cs, Icons.lock_outline, '需要文件访问权限',
                '本地 py 源存放于 /sdcard/dsplayer/spider/hipy/，'
                '未授权则无法使用 py 源功能。', '授权文件访问', _requestStorage)
            : _initialized && !_installed
                ? _gate(cs, Icons.extension_off, '未安装 Python 引擎插件',
                    '请先在发布页下载并安装 DsPlayer Python 插件 APK，'
                    '安装后点「重新检测」。', '重新检测',
                    () => _refresh(force: true))
                : TabBarView(
                    controller: _tabController,
                    children: [
                      _onlinePage(cs),
                      _localPage(cs),
                    ],
                  ),
        bottomNavigationBar: _multiSelect ? _batchBar() : null,
      ),
    );
  }

  Widget _batchBar() {
    final onlineMode = _onlineTab;
    final canDelete = !_busy && _currentSelected.isNotEmpty;
    final deleteLabel =
        onlineMode ? '清理(${_selOnline.length})' : '删除(${_selLocal.length})';
    // 小屏适配（2026-10-19）：三个带图标的文字钮在 360dp 上会挤（带计数
    // 文案更宽）——窄屏收掉图标 + 缩字号，让三个按钮仍挤在一行
    return BottomAppBar(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      height: 56,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final tight = constraints.maxWidth < 400;
          final fs = tight ? 11.5 : 12.0;
          if (tight) {
            return Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                TextButton(
                  onPressed: _busy ? null : _batchSetFlags,
                  child: Text('设置属性', style: TextStyle(fontSize: fs)),
                ),
                TextButton(
                  onPressed: _busy ? null : _batchResetHeader,
                  child: Text('重置元数据', style: TextStyle(fontSize: fs)),
                ),
                TextButton(
                  onPressed: canDelete
                      ? (onlineMode ? _clearSelectedOnline : _deleteSelectedLocal)
                      : null,
                  child: Text(deleteLabel, style: TextStyle(fontSize: fs)),
                ),
              ],
            );
          }
          return Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              TextButton.icon(
                onPressed: _busy ? null : _batchSetFlags,
                icon: const Icon(Icons.tune, size: 16),
                label: Text('设置属性', style: TextStyle(fontSize: fs)),
              ),
              TextButton.icon(
                onPressed: _busy ? null : _batchResetHeader,
                icon: const Icon(Icons.restore, size: 16),
                label: Text('重置元数据', style: TextStyle(fontSize: fs)),
              ),
              TextButton.icon(
                onPressed: canDelete
                    ? (onlineMode ? _clearSelectedOnline : _deleteSelectedLocal)
                    : null,
                icon: const Icon(Icons.delete_outline, size: 16),
                label: Text(deleteLabel, style: TextStyle(fontSize: fs)),
              ),
            ],
          );
        },
      ),
    );
  }

  void _selectAllCurrent() {
    setState(() {
      final keys = (_onlineTab ? _filtered(_onlineSites, _searchOnline) : _filtered(_localSites, _searchLocal))
          .map((s) => s.key)
          .toList();
      final sel = _onlineTab ? _selOnline : _selLocal;
      final allIn = keys.isNotEmpty && keys.every(sel.contains);
      if (allIn) {
        sel.removeAll(keys);
      } else {
        sel.addAll(keys);
      }
    });
  }

  /// py 源性能设置：翻页预取开关（默认关——预取在触底前多打一次引擎
  /// 真实爬取，资源换流畅；py 源执行快时无需开）
  Future<void> _showPrefetchSetting() async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('py 源性能设置',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        contentPadding: const EdgeInsets.fromLTRB(0, 8, 0, 4),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            StatefulBuilder(
              builder: (context, setDialog) => SwitchListTile(
                dense: true,
                title:
                    const Text('翻页预取', style: TextStyle(fontSize: 14)),
                subtitle: const Text(
                    '分类页触底前后台预拉下一页，翻页秒开但每次多一次引擎'
                    '真实爬取；推荐页不参与。默认关。',
                    style: TextStyle(fontSize: 11)),
                value: Pref.pyPrefetchEnabled,
                onChanged: (v) => setDialog(() => Pref.pyPrefetchEnabled = v),
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '适合执行较慢的源（单页 >500ms）。源本身够快时开着纯属浪费。',
                  style: TextStyle(fontSize: 11),
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  String get _currentSearch => _onlineTab ? _searchOnline : _searchLocal;

  bool get _isAllSelected {
    final keys = _filtered(_onlineTab ? _onlineSites : _localSites, _currentSearch)
        .map((s) => s.key);
    final sel = _onlineTab ? _selOnline : _selLocal;
    return keys.isNotEmpty && keys.every(sel.contains);
  }

  Widget _gate(ColorScheme cs, IconData icon, String title, String desc,
      String button, VoidCallback onTap) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: cs.outline),
            const SizedBox(height: 12),
            Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(desc,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.5)),
            const SizedBox(height: 16),
            FilledButton.tonal(onPressed: onTap, child: Text(button)),
          ],
        ),
      ),
    );
  }

  Widget _onlinePage(ColorScheme cs) {
    final online = _filtered(_onlineSites, _searchOnline);
    return Column(
      children: [
        // 固定头部：搜索框 + 统计行不随列表滚动
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: ClearableTextField(
            initialValue: _searchOnline,
            decoration: const InputDecoration(
              isDense: true,
              hintText: '搜索在线源名称 / key',
              prefixIcon: Icon(Icons.search, size: 18),
              border: OutlineInputBorder(),
            ),
            onChanged: (v) => setState(() => _searchOnline = v),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
          child: _sectionHeader(
              cs,
              '在线源缓存',
              '${online.length} 个 · 已缓存 ${PySourceStore.humanSize(PySourceStore.cachedTotalSizeIn(_cacheIndex))}',
              onUpdate: online.isEmpty
                  ? null
                  : () => _checkUpdate(
                      _multiOnline
                          ? online.where((s) => _selOnline.contains(s.key)).toList()
                          : online),
              updateLabel: _multiOnline ? '更新所选' : '全部检查更新'),
        ),
        Expanded(
          // 仅源列表滚动：.builder 惰性构建；底部预留 32 防末项被遮挡 +
          // 系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 全仓排查）
          child: online.isEmpty
              ? _empty(cs, '暂无在线 py 源（接口配置里 type=3 的源自动出现在点播源列表）')
              : ListView.builder(
                  padding: EdgeInsets.fromLTRB(
                      12, 4, 12, 32 + MediaQuery.paddingOf(context).bottom),
                  itemCount: online.length,
                  itemBuilder: (context, i) => _onlineTile(cs, online[i]),
                ),
        ),
      ],
    );
  }

  Widget _localPage(ColorScheme cs) {
    final local = _filtered(_localSites, _searchLocal);
    return Column(
      children: [
        // 固定头部：搜索框 + 统计行不随列表滚动
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: ClearableTextField(
            initialValue: _searchLocal,
            decoration: const InputDecoration(
              isDense: true,
              hintText: '搜索本地源名称 / key',
              prefixIcon: Icon(Icons.search, size: 18),
              border: OutlineInputBorder(),
            ),
            onChanged: (v) => setState(() => _searchLocal = v),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
          child:
              _sectionHeader(cs, '本地源（sdcard）', '${local.length} 个'),
        ),
        Expanded(
          // 仅源列表滚动（SAF 批量导入已上收顶栏）；底部预留 32 防末项被
          // 遮挡 + 系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 排查）
          // 首开/冷启扫描未完成时不能报「暂无」——列表来自内存 sites，
          // 扫描在后台补入，此处显示进行中提示
          child: local.isEmpty && _syncing
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                )
              : local.isEmpty
                  ? _empty(cs, '目录 ${PySourceStore.localDirPath} 下暂无 .py 文件')
                  : ListView.builder(
                      padding: EdgeInsets.fromLTRB(
                          12, 4, 12, 32 + MediaQuery.paddingOf(context).bottom),
                      itemCount: local.length,
                      itemBuilder: (context, i) => _localTile(cs, local[i]),
                    ),
        ),
      ],
    );
  }

  Widget _sectionHeader(ColorScheme cs, String title, String count,
      {VoidCallback? onUpdate, String updateLabel = '检查更新'}) {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 6),
      child: Row(
        children: [
          Text(title,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          const SizedBox(width: 8),
          Text(count, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          const Spacer(),
          if (onUpdate != null)
            TextButton.icon(
              onPressed: _busy ? null : onUpdate,
              icon: const Icon(Icons.sync, size: 15),
              label: Text(updateLabel, style: const TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  Widget _empty(ColorScheme cs, String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
        child: Text(text, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
      );

  Widget _onlineTile(ColorScheme cs, T4Site site) {
    final info = _infoOf(site.key);
    final cached = info.isNotEmpty;
    final cachedAt = cached
        ? DateTime.fromMillisecondsSinceEpoch(info['cachedAt'] as int)
        : null;
    final size = cached ? (info['size'] as int? ?? 0) : 0;
    final selected = _selOnline.contains(site.key);
    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      child: ListTile(
        dense: true,
        leading: _multiOnline
            ? Checkbox(
                value: selected,
                onChanged: (v) => setState(() {
                  v == true ? _selOnline.add(site.key) : _selOnline.remove(site.key);
                }),
              )
            : Icon(
                cached ? Icons.check_circle_outline : Icons.cloud_outlined,
                size: 20,
                color: cached ? cs.primary : cs.outline,
              ),
        title: Text(site.name,
            maxLines: 1, overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13)),
        subtitle: Text(
          cached
              ? '已缓存 ${(size / 1024).toStringAsFixed(0)}KB · '
                  '${cachedAt!.month}/${cachedAt.day} 缓存'
              : '未缓存（首次使用自动下载）',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
        trailing: _multiOnline
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '检查更新',
                    icon: const Icon(Icons.sync, size: 17),
                    onPressed: _busy ? null : () => _checkUpdate([site]),
                  ),
                  IconButton(
                    tooltip: '清理缓存',
                    icon: Icon(Icons.delete_outline, size: 17, color: cs.error),
                    onPressed: () => _clearOne(site),
                  ),
                ],
              ),
        onTap: _multiOnline
            ? () => setState(() {
                selected ? _selOnline.remove(site.key) : _selOnline.add(site.key);
              })
            : null,
      ),
    );
  }

  /// 源形态角标：读扫描期已解析的真实路径后缀判 pyc/so（纯内存，
  /// build 期零 IO——此前每次 build 都调 localSourcePath，顶层未命中
  /// 会递归整目录，73 个源滚一遍就是几十毫秒卡顿）。明文返回空占位。
  Widget _formBadge(ColorScheme cs, String siteKey) {
    final kind = PySourceStore.localSourceKindOf(siteKey);
    if (kind == 'py') return const SizedBox.shrink();
    final isSo = kind == 'so';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: (isSo ? cs.primary : cs.tertiary).withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        kind.toUpperCase(),
        style: TextStyle(
          fontSize: 10,
          color: isSo ? cs.primary : cs.tertiary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _localTile(ColorScheme cs, T4Site site) {
    final selected = _selLocal.contains(site.key);
    // 失效检测：sdcard 上源文件已被删除（sync 设计为不自动清理条目，
    // 防暂时移走误删）→ 卡片置灰 + 标记 + 仅保留删除，便于手动清理。
    // 用扫描期解析结果（纯内存）；尚未扫描（null=未知）按存在处理，
    // 不回落 existsSync——首帧逐条 stat sdcard 会掉帧，扫描完成会 setState 重算。
    final lost = PySourceStore.isLocalSourcePresent(site.key) == false;
    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      color: lost ? cs.onSurfaceVariant.withValues(alpha: 0.08) : null,
      child: ListTile(
        enabled: !lost,
        dense: true,
        leading: _multiLocal
            ? Checkbox(
                value: selected,
                onChanged: (v) => setState(() {
                  v == true ? _selLocal.add(site.key) : _selLocal.remove(site.key);
                }),
              )
            : Icon(Icons.description_outlined,
                size: 20,
                color: lost ? cs.onSurfaceVariant : null),
        title: Row(
          children: [
            Flexible(
              child: Text(site.name,
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13)),
            ),
            // 源形态角标（docs/plugin/PY-SOURCE-PROTECT-RESEARCH.md 路线 A）：
            // 二进制源（pyc/so）一眼可见；明文 py 不打标（默认形态不占位）
            if (!lost) ...[
              const SizedBox(width: 6),
              _formBadge(cs, site.key),
            ],
            if (lost) ...[
              const SizedBox(width: 6),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: cs.onSurfaceVariant.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text('文件已丢失',
                    style: TextStyle(
                        fontSize: 10, color: cs.onSurfaceVariant)),
              ),
            ],
          ],
        ),
        subtitle: Text(
          lost
              ? '${site.key} · 源文件已从 sdcard 删除，可清理条目'
              : '可搜${site.canSearch ? '✓' : '✗'} 快搜${site.quickSearch != 0 ? '✓' : '✗'} '
                  '筛选${site.hasFilter ? '✓' : '✗'} · ${site.key}',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
        trailing: _multiLocal
            ? null
            : lost
                ? IconButton(
                    tooltip: '删除失效条目',
                    icon: Icon(Icons.delete_outline,
                        size: 17, color: cs.error),
                    onPressed: () => _deleteLocal(site),
                  )
                : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '编辑',
                    icon: const Icon(Icons.edit_outlined, size: 17),
                    onPressed: () => _editLocal(site),
                  ),
                  IconButton(
                    tooltip: '删除',
                    icon: Icon(Icons.delete_outline, size: 17, color: cs.error),
                    onPressed: () => _deleteLocal(site),
                  ),
                ],
              ),
        onTap: _multiLocal
            ? () => setState(() {
                selected ? _selLocal.remove(site.key) : _selLocal.add(site.key);
              })
            : null,
      ),
    );
  }
}

extension on T4Site {
  /// 本地源编辑落库（T4Site 字段可变，拷贝构造保持值语义清晰）
  T4Site copyWithLocal({
    String? name,
    int? searchable,
    int? quickSearch,
    int? filterable,
    String? ext,
  }) {
    final s = T4Site(
      key: key,
      name: name ?? this.name,
      api: api,
      ext: ext ?? this.ext,
      searchable: searchable ?? this.searchable,
      quickSearch: quickSearch ?? this.quickSearch,
      filterable: filterable ?? this.filterable,
      icon: icon,
      category: category,
      sourceType: sourceType,
    );
    return s;
  }
}
