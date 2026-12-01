import 'dart:async' show StreamSubscription;
import 'dart:io'
    show Directory, File, InternetAddressType, NetworkInterface, Platform,
        Process;

import 'package:collection/collection.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/common/widgets/spin_loading_view.dart';
import 'package:ds_player/pages/plugins/widgets/binary_sheets.dart';
import 'package:ds_player/pages/plugins/widgets/market_tab.dart';
import 'package:ds_player/pages/plugins/widgets/plugin_card.dart';
import 'package:ds_player/pages/plugins/widgets/plugin_search_bar.dart';
import 'package:ds_player/pages/plugins/widgets/py_deps_sheet.dart';
import 'package:ds_player/pages/plugins/widgets/service_sheets.dart'
    show showServiceFormSheet;
import 'package:ds_player/pages/plugins/widgets/services_tab.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_switch_sheet.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/py_runtime.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/binary_plugin/service_model.dart';
import 'package:ds_player/services/binary_plugin/system_runtime_probe.dart';
import 'package:ds_player/services/gateway/local_gateway.dart';
import 'package:ds_player/services/gateway/mcp_server.dart';
import 'package:ds_player/services/player/kernel_bridge.dart';
import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/diag/device_env.dart';
import 'package:ds_player/services/plugin_center.dart';
import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:ds_player/services/plugin_market/market_manager.dart';
import 'package:ds_player/services/infra/port_reaper.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/wide_layout.dart' show isLandscapeUiForm;
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, MethodChannel;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

/// 插件中心（docs/plugin/PLUGIN-CENTER-DESIGN.md）：
/// MPV 插件的导入安装（apk/zip）、启停开关、卸载；桌面端无插件概念。
/// 顶部 Tab 化（docs/plugin/SERVICES-DESIGN.md §二）：插件 ｜ 服务，
/// 默认插件页，服务页管理用户自定义进程服务。
/// 桌面端无需插件说明（市场 tab 与插件 tab 空态共用一句，防文案漂移）
const String kDesktopNoPluginNote = '桌面端内置 MPV 内核，无需插件';

class PluginsPage extends StatefulWidget {
  const PluginsPage({super.key});

  @override
  State<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends State<PluginsPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  /// 路由 arguments 可带初始 tab（0 插件/1 服务/2 市场）——沙盒页「查看
  /// 服务」等入口直达用；兼容两形态：int（旧）= 仅 tab 序号；Map =
  /// `{'tab': n, 'focus': <服务id>}`（2026-10-17 锚点定位扩展）
  late final TabController _tabController = TabController(
    length: 3,
    vsync: this,
    initialIndex: _initialTab,
  );

  int get _initialTab {
    final args = Get.arguments;
    if (args is int) return args.clamp(0, 2);
    if (args is Map && args['tab'] is int) {
      return (args['tab'] as int).clamp(0, 2);
    }
    return 0;
  }

  /// 服务 tab 锚点目标（直达服务页并滚入屏幕；null = 不定位）
  String? get _focusSvcId {
    final args = Get.arguments;
    if (args is Map) return args['focus']?.toString();
    return null;
  }

  bool _loading = true;
  bool _importing = false;
  bool _converting = false;
  bool _pyStorageGranted = true;

  /// 小米系机型（澎湃OS/MIUI 对独立插件进程管控最激进）：py 卡片动态提示
  /// 开「抗杀保活」（_query 时经 DeviceEnv 判定，manufacturer=XIAOMI 全覆盖
  /// 小米/Redmi/POCO）
  bool _isXiaomi = false;
  String? _bundleVersion;

  /// binary 插件状态事件订阅（卡片 hints 实时刷新）
  StreamSubscription<BinaryPluginEvent>? _binarySub;

  /// 服务事件订阅（运行时插件卡「N 个服务 · M 运行中」联动）
  StreamSubscription<BinaryPluginEvent>? _serviceSub;

  /// 当前 tab（0=插件 1=服务 2=市场）：AppBar actions 与 FAB 按归属拆分
  /// （PLUGIN-CENTER-UNIFY 原型：插件=授权管理/SAF/重检测，服务=本地网关，
  /// 市场=刷新市场；添加类入口统一右下角 FAB）
  int _tabIndex = 0;

  /// 插件 tab 搜索词（2026-10-13 三 tab 统一搜索）。搜索框默认收起，
  /// 横幅放大镜按钮唤出（2026-10-13 用户拍板）
  String _pluginKw = '';
  bool _pluginSearchOpen = false;

  /// 置顶切换（长按卡）：集合持久化 Pref.pinnedPlugins，列表层图钉角标
  void _togglePin(String key) {
    final list = [...Pref.pinnedPlugins];
    if (list.contains(key)) {
      list.remove(key);
      SmartDialog.showToast('已取消置顶');
    } else {
      list.insert(0, key);
      SmartDialog.showToast('已置顶');
    }
    Pref.pinnedPlugins = list;
    setState(() {});
  }

  /// 置顶稳定排序（2026-10-13 插件 tab）：置顶集合内的排最前（按置顶
  /// 先后序），其余保持原序——List.sort 非稳定排序须用下标兜底防乱序
  List<T> _pinFirst<T>(List<T> src, String Function(T) keyOf) {
    final pinned = Pref.pinnedPlugins;
    if (pinned.isEmpty) return src;
    final rank = {for (var i = 0; i < pinned.length; i++) pinned[i]: i};
    final idx = {for (var i = 0; i < src.length; i++) src[i]: i};
    return [...src]..sort((a, b) {
        final ra = rank[keyOf(a)], rb = rank[keyOf(b)];
        if (ra != null && rb != null) return ra.compareTo(rb);
        if (ra != null) return -1;
        if (rb != null) return 1;
        return idx[a]!.compareTo(idx[b]!);
      });
  }

  /// 卡片置顶包装：PluginPinScope 注入置顶语境（卡内渲染图钉角标与
  /// 「置顶」按钮）+ 长按快捷切换（按钮外的第二通道，2026-10-13 用户
  /// 拍板保留）
  Widget _pinWrap(BuildContext context, String key, Widget child) {
    return GestureDetector(
      onLongPress: () => _togglePin(key),
      child: PluginPinScope(
        pinKey: key,
        onTogglePin: () => _togglePin(key),
        child: child,
      ),
    );
  }

  /// 插件 tab 统计横幅（与服务/市场 tab 同款 tonal 形态，2026-10-13 补齐；
  /// 二行小字提示置顶操作——用户拍板：不提示用户不知道有这功能）。
  /// **margin 横向 0**：横幅在带 padding 12 的 ListView 内，自带 12 会双倍
  /// 边距（横幅比卡片窄一截，2026-10-13 用户实锤）——边距统一由列表
  /// padding 提供，服务/市场 tab 的横幅在 Column 层自带 12，口径不同勿混抄
  Widget _pluginSummaryBar(ColorScheme cs, int installed, int shown) {
    return Container(
      margin: const EdgeInsets.fromLTRB(0, 12, 0, 8),
      padding: const EdgeInsets.fromLTRB(16, 6, 4, 4),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Flexible(
                child: Text.rich(
                  TextSpan(
                    text: '已装 ',
                    children: [
                      TextSpan(
                        text: '$installed',
                        style: TextStyle(
                          color: cs.primary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const TextSpan(text: ' 个插件'),
                      if (shown != installed) ...[
                        const TextSpan(text: ' · 命中 '),
                        TextSpan(
                          text: '$shown',
                          style: TextStyle(
                            color: cs.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ],
                  ),
                  style: TextStyle(fontSize: 13, color: cs.onPrimaryContainer),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: _pluginSearchOpen ? '收起搜索' : '搜索插件',
                visualDensity: VisualDensity.compact,
                onPressed: () => setState(() {
                  _pluginSearchOpen = !_pluginSearchOpen;
                  if (!_pluginSearchOpen) _pluginKw = '';
                }),
                icon: Icon(
                  _pluginSearchOpen ? Icons.search_off : Icons.search,
                  size: 18,
                  color: cs.onPrimaryContainer,
                ),
              ),
              if (Pref.pinnedPlugins.isNotEmpty)
                TextButton.icon(
                  onPressed: () {
                    Pref.pinnedPlugins = [];
                    setState(() {});
                  },
                  style: TextButton.styleFrom(
                    foregroundColor: cs.onPrimaryContainer,
                  ),
                  icon: const Icon(Icons.push_pin_outlined, size: 16),
                  label: const Text('清空置顶', style: TextStyle(fontSize: 13)),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              '长按插件卡或点「置顶」按钮可置顶 / 取消置顶',
              style: TextStyle(
                fontSize: 10.5,
                color: cs.onPrimaryContainer.withValues(alpha: 0.75),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 统一探测结果：PluginDescriptors.all 遍历 probe 的产物（原 12 个散字段
  /// 收敛于此，下方 getter 保持卡片函数零改动消费）
  final Map<PluginDescriptor, PluginStatus> _statuses = {};

  PluginStatus _st(PluginDescriptor d) => _statuses[d] ?? const PluginStatus();

  // —— 各插件状态便捷读取（值全部来自统一 probe）——
  bool get _filesInstalled => _st(PluginDescriptors.mpv).filesInstalled;
  Map<String, dynamic>? get _apkInfo => _st(PluginDescriptors.mpv).apkMeta;
  PluginMeta get _filesMeta => _st(PluginDescriptors.mpv).filesMeta;
  bool get _pyInstalled => _st(PluginDescriptors.py).apkInstalled;
  bool get _qjsFilesInstalled => _st(PluginDescriptors.qjs).filesInstalled;
  Map<String, dynamic>? get _qjsInfo => _st(PluginDescriptors.qjs).apkMeta;
  PluginMeta get _qjsFilesMeta => _st(PluginDescriptors.qjs).filesMeta;

  /// mpv APK 通道插件版本（pluginVersion 优先，旧包回退 versionName）
  String get _mpvApkPluginVersion {
    final m = _apkInfo;
    if (m == null) return '';
    final pv = m['pluginVersion']?.toString() ?? '';
    return pv.isNotEmpty ? pv : (m['versionName']?.toString() ?? '');
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _binarySub = BinaryPluginManager.stream.listen((_) {
      if (mounted) setState(() {});
    });
    // 服务仓库提前加载（运行时插件卡的承载概况要读服务数据）；
    // 服务事件同刷本页（运行时插件卡概况数字联动）
    ServiceManager.ensureLoaded();
    _serviceSub = ServiceManager.stream.listen((_) {
      if (mounted) setState(() {});
    });
    // 市场索引缓存提前加载（插件卡片「有更新」提示读缓存，不引网络）+
    // 市场安装完成/索引刷新信号 → 刷新卡片（P3 联动）
    MarketManager.ensureLoaded();
    MarketManager.installedSignal.addListener(_onMarketInstalled);
    MarketManager.cacheSignal.addListener(_onMarketInstalled);
    _tabController.addListener(() {
      if (_tabController.index != _tabIndex && mounted) {
        setState(() => _tabIndex = _tabController.index);
      }
    });
    _query();
  }

  void _onMarketInstalled() {
    if (mounted) _query(refresh: true);
  }

  /// 端口占用清理（2026-09-27 需求）：二次确认后对插件/服务配置端口做
  /// 一轮对账清杀（退出清算漏网的残留孤儿进程），toast 统计结果
  /// 资源浏览器打开 sdcard 模拟树（仅 PC）：`<数据根>/sdcard/dsplayer/`
  /// （spider 源/服务包/catLib 所在地）；不存在则先建目录再打开。
  /// **路径须归一为反斜杠**——explorer.exe 对正斜杠/混合斜杠解析失败会
  /// 回落打开「文档」目录（2026-10-10 用户实锤 + COM 对照实验复现）
  Future<void> _openSdcardInExplorer() async {
    final roots = await ServiceManager.resolveRoots();
    final dirPath = '${roots.sdcard}dsplayer'.replaceAll('/', r'\');
    final dir = Directory(dirPath);
    try {
      dir.createSync(recursive: true);
      await Process.run('explorer.exe', [dirPath]);
    } catch (e) {
      SmartDialog.showToast('打开失败：$e\n路径：$dirPath');
    }
  }

  /// 端口占用清理（2026-09-27 需求）：二次确认后对插件/服务配置端口做
  /// 一轮对账清杀（退出清算漏网的残留孤儿进程），toast 统计结果。
  /// 「强杀全部」（2026-10-13 用户要求）：运行中的服务/插件进程也一并
  /// 结束——先走两管理器 stopAll（SIGTERM→SIGKILL + 句柄清理 + 事件
  /// 广播，UI 状态正确回落），再对全量配置端口 PortReaper 硬清残余
  ///（stop 管不住的孤儿/子进程）
  Future<void> _portCleanup(BuildContext context) async {
    final mode = await showDialog<String>(
      context: context,
      builder: (_) {
        // 对话框按钮语义 id（真机自动化可驱；对话框关闭即解绑）
        UiActions.bindScope('portfix_dlg', {
          'portfix.normal': () => Get.back<String>(result: 'normal'),
          'portfix.force': () => Get.back<String>(result: 'force'),
        });
        return AlertDialog(
          title: const Text('清理端口占用'),
          content: const Text(
            '自动检测插件和服务配置的端口，找到异常占用端口的残留进程并结束。'
            '其他应用占用的端口无法结束。\n\n'
            '「强杀全部」会连同正在运行的服务与插件进程一起结束（含正常占用'
            '端口的进程），用于端口僵死等异常场景兜底。',
          ),
          actions: [
            dialogActionRow([
              TextButton(
                onPressed: () => Get.back<String>(result: 'cancel'),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Get.back<String>(result: 'force'),
                child: const Text('强杀全部',
                    style: TextStyle(color: Color(0xFFB3261E))),
              ),
              FilledButton(
                onPressed: () => Get.back<String>(result: 'normal'),
                child: const Text('开始清理'),
              ),
            ]),
          ],
        );
      },
    ).whenComplete(() => UiActions.unbindOwner('portfix_dlg'));
    if (mode == null || mode == 'cancel') return;
    if (mode == 'force') {
      // SpinLoadingView 自持 ticker——本 State 的 SingleTicker 配额已归
      // TabController，共用曾触发 multiple tickers 红屏（logpull 实锤）
      SmartDialog.showLoading(
        builder: (_) => const SpinLoadingView('正在结束全部服务与插件进程…'),
      );
      try {
        await ServiceManager.stopAll();
        await BinaryPluginManager.stopAll();
        // 全量端口（含刚 stop 完的）硬清残余：孤儿/worker 子进程 stop 链
        // 管不住、端口仍被占的由 reaper 直杀
        final ports = [
          ...await BinaryPluginManager.configuredPorts(includeRunning: true),
          ...ServiceManager.configuredPorts(includeRunning: true),
        ];
        final r = await PortReaper.reap(ports);
        var msg = '已结束运行中的服务与插件进程';
        if (r.hasKilled) {
          msg += '，并清除 ${r.pluginsKilled + r.servicesKilled} 个残留占用';
        }
        if (r.stuck.isNotEmpty) msg += '；${r.stuck.length} 项无法处置';
        SmartDialog.showToast(msg);
        debugPrint('[port-reaper] force $r · stuck=${r.stuck}');
      } finally {
        SmartDialog.dismiss(status: SmartStatus.loading);
      }
      if (mounted) setState(() {});
      return;
    }
    SmartDialog.showLoading(msg: '检测端口占用…');
    try {
      final ports = [
        ...await BinaryPluginManager.configuredPorts(),
        ...ServiceManager.configuredPorts(),
      ];
      final r = await PortReaper.reap(ports);
      var msg = r.summary;
      if (r.stuck.isNotEmpty) msg += '；${r.stuck.length} 项无法处置';
      SmartDialog.showToast(msg);
      debugPrint('[port-reaper] $r · stuck=${r.stuck}');
    } finally {
      SmartDialog.dismiss(status: SmartStatus.loading);
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _tabController.dispose();
    _binarySub?.cancel();
    _serviceSub?.cancel();
    MarketManager.installedSignal.removeListener(_onMarketInstalled);
    MarketManager.cacheSignal.removeListener(_onMarketInstalled);
    UiActions.unbindOwner('plugins');
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统「所有文件访问」页授权返回后自动刷新权限状态
    if (state == AppLifecycleState.resumed && Platform.isAndroid) {
      _query();
    }
  }

  Future<void> _query({bool refresh = false}) async {
    setState(() => _loading = true);
    if (refresh) {
      for (final d in PluginDescriptors.all) {
        d.invalidate();
      }
    }
    // 统一探测：遍历 Descriptor 注册表（原五方探测大杂烩收敛于此；
    // 新增插件只在 PluginDescriptors 登记，本页零改动）
    final statuses = <PluginDescriptor, PluginStatus>{};
    for (final d in PluginDescriptors.all) {
      statuses[d] = await d.probe();
    }
    final pyStorage =
        Platform.isAndroid && await PyPluginManager.hasStoragePermission();
    final env = Platform.isAndroid ? await DeviceEnv.fetch() : null;
    final isXiaomi = (env?['manufacturer'] ?? '').toUpperCase().contains(
      'XIAOMI',
    );
    final bundleVersion = Platform.isAndroid
        ? await KernelPluginManager.queryPackageVersion(
            bundlePluginIdentity.package,
          )
        : null;
    if (!mounted) return;
    setState(() {
      _loading = false;
      _statuses
        ..clear()
        ..addAll(statuses);
      _pyStorageGranted = pyStorage;
      _isXiaomi = isXiaomi;
      _bundleVersion = bundleVersion;
    });
  }

  Future<void> _import() async {
    setState(() => _importing = true);
    try {
      final res = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['apk', 'zip', 'json'],
      );
      final file = res.singleOrNull;
      final path = file?.path;
      if (path == null) return;
      if (!mounted) return; // FilePicker async gap 后用 context 弹各类确认
      // —— 按包种类分流（2026-09-28 全类型本地导入：与市场安装同语义，
      // 整合包 APK 除外）。市场安装不走此路（有自己的更新语义）——
      var wasRunning = false;
      final info = await PluginCenter.inspectImport(path);
      if (info != null) {
        switch (info.kind) {
          case PluginImportKind.sourcePack:
            // 源码包：缺省解压到 sdcard/dsplayer/spider/（覆盖式）；包根
            // source.json 声明 target=dsplayer 时按包内路径落 dsplayer 树
            SmartDialog.showLoading(msg: '正在导入源码包…');
            final roots = await ServiceManager.resolveRoots();
            final n = await MarketManager.extractSourcePackage(
              path,
              Directory('${roots.sdcard}/dsplayer/spider'),
            );
            SmartDialog.dismiss(status: SmartStatus.loading);
            SmartDialog.showToast(
              n > 0 ? '已导入源码包（$n 个文件），进入点播页本地源可见' : '源码包内无可导入文件',
            );
            return;
          case PluginImportKind.livePack:
            // 电视源包（裸 JSON）：导入即写入电视配置并启用
            final raw = await File(path).readAsString();
            await MarketManager.installLivePackageLocal(raw, name: file!.name);
            SmartDialog.showToast('电视源包已导入并启用，切到电视页生效');
            return;
          case PluginImportKind.serverPack:
            // 服务包：解压 server/node + 自动创建服务配置
            SmartDialog.showLoading(msg: '正在导入服务包…');
            try {
              await MarketManager.installServerPackageLocal(
                path,
                name: file!.name,
              );
            } finally {
              SmartDialog.dismiss(status: SmartStatus.loading);
            }
            SmartDialog.showToast(
              '服务包已导入，服务页已创建服务'
              '（启动需 nodejs 运行时插件）',
            );
            return;
          case PluginImportKind.apkOnly:
            // APK 直装型（py/ijk 等运行时引擎）：拉系统安装器直装
            //（PC-PLUGIN-DESIGN §4.2：桌面无 APK 概念，诚实提示不近似）
            if (!Platform.isAndroid) {
              SmartDialog.showToast('该插件为 APK 直装型，仅移动端可用');
              return;
            }
            if (!mounted) return; // 预检 async gap 后弹安装确认
            final ok = await confirmAction(
              context,
              content:
                  '该插件为 APK 直装型（内含运行时组件），导入将拉起'
                  '系统安装器直接安装，首次使用需授予「安装未知应用」权限。继续？',
              confirmText: '安装',
            );
            if (!ok) return;
            if (!await KernelPluginManager.canInstallUnknownApps()) {
              final opened = await KernelPluginManager.openUnknownAppSettings();
              if (opened) {
                SmartDialog.showToast('请在接下来的系统页开启「允许安装未知应用」，返回后重试');
                return;
              }
              // TV 盒子无「未知来源」设置页（当贝 DBBOX5C 实测）：跳转失败
              // 不阻断，安装器只查权限声明，未授权也弹确认页，放行直装
            }
            final err = await MarketManager.installApkFromCache(path);
            SmartDialog.showToast(
              err == null ? '已拉起系统安装器，请在系统页确认安装' : '安装失败：$err',
            );
            return;
          case PluginImportKind.bundlePack:
            SmartDialog.showToast(
              '这是插件整合包（安装器壳），请直接安装 APK '
              '使用，不支持从插件导入',
            );
            return;
          case PluginImportKind.agentUi:
            // agent-ui 资源包：Stage 5a 已随 agent 插件移除，不再支持导入
            SmartDialog.showToast('agent-ui 插件已移除，不再支持导入');
            return;
          case PluginImportKind.binary:
            break; // 组件包走下方安装链（同名覆盖确认 + 运行中停服务）
          case PluginImportKind.soPack:
            // 桌面：dll 组件包（§4.1-4）正常走安装链；arm64 so 组件包
            // 桌面 dlopen 无用，诚实提示
            if (!Platform.isAndroid && !info.windowsDll) {
              SmartDialog.showToast('该组件包为 Android so 形态，仅移动端可用');
              return;
            }
            break;
        }
        // —— 组件包：同名覆盖确认（binary 运行中先停干净）——
        final existing = await _installedVersionOf(info);
        if (existing != null) {
          if (!mounted) return; // 预检/查重 async gap 后弹覆盖确认
          final isBinaryKind = info.kind == PluginImportKind.binary;
          final ok = await confirmAction(
            context,
            content:
                '已存在同名插件「${info.meta.name.isEmpty ? '同名' : info.meta.name}」'
                '${existing.isEmpty ? '' : '（已装 v$existing）'}。\n\n'
                '${isBinaryKind ? '覆盖导入会先自动停止该插件正在运行的服务，' : ''}'
                '完成后${isBinaryKind ? '需手动启动服务' : '重新进入相关功能即生效'}。确定覆盖导入？',
            confirmText: '覆盖导入',
          );
          if (!ok) return;
          if (isBinaryKind && info.meta.name.isNotEmpty) {
            final st = BinaryPluginManager.statusOf(info.meta.name);
            if (st == BinaryPluginStatus.running ||
                st == BinaryPluginStatus.starting ||
                st == BinaryPluginStatus.unhealthy) {
              wasRunning = true;
              await BinaryPluginManager.stop(info.meta.name);
            }
          }
        }
      }
      SmartDialog.showLoading(msg: '正在安装…');
      final result = await PluginCenter.installFromFile(path);
      // 装完即失效：面板/设置页探测重查（mpv + qjs 两管理器——导入
      // 包按 so 特征/kind 路由落 plugins/mpv、qjs，缓存都要失效）
      KernelPluginManager.invalidateInfo();
      QjsPluginManager.instance.invalidateInfo();
      SmartDialog.dismiss(status: SmartStatus.loading);
      final verText = result.version.isEmpty ? '' : '（版本 ${result.version}）';
      SmartDialog.showToast(
        wasRunning
            ? '插件已更新$verText，原服务已自动停止，请手动启动服务'
            : '已安装 ${result.installed} 个组件$verText',
      );
      await _query(refresh: true);
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('安装失败：$e');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  /// 导入包对应插件的已装版本（null = 首次安装无需确认）：binary 按包内
  /// name 对已扫描列表查重；so 载体按路由目录存在性判定
  Future<String?> _installedVersionOf(PluginImportInspect info) async {
    if (info.kind == PluginImportKind.binary) {
      final name = info.meta.name;
      if (name.isEmpty) return null;
      final scanned = BinaryPluginManager.scanned.isEmpty
          ? await BinaryPluginManager.scan()
          : BinaryPluginManager.scanned;
      return scanned.where((i) => i.name == name).firstOrNull?.version;
    }
    final dirName = info.soTarget ?? PluginCenter.pluginDirName;
    final dir = await PluginCenter.filesPluginDir(plugin: dirName);
    if (!dir.existsSync()) return null;
    final entries = dir.listSync();
    if (entries.isEmpty) return null;
    if (info.kind == PluginImportKind.soPack &&
        !entries.any((e) => e.path.endsWith('.so') || e.path.endsWith('.dll'))) {
      return null; // so/dll 载体目录半残（无组件）视为未装
    }
    return (await PluginCenter.filesMeta(plugin: dirName)).version;
  }

  Future<void> _toggleEnabled(bool v) async {
    GStorage.setting.put(SettingBoxKey.pluginMpvEnabled, v);
    setState(() {});
    SmartDialog.showToast(v ? '已启用，重新进入播放页生效' : '已停用，重新进入播放页回退 Exo');
  }

  /// 固化统一链（mpv/qjs/fjs 同构收敛，CODE-REFACTOR-PLAN P2-1）：
  /// confirm → meta 拼装 → installFromLibDir → 刷新 → 跳系统卸载 → 失效缓存。
  Future<void> _solidifyToFiles(
    BuildContext context, {
    required String label,
    required bool filesInstalled,
    required Map<String, Object?> apk,
    required String component,
    String plugin = PluginCenter.pluginDirName,
    Future<void> Function()? invalidate,
    Future<void> Function()? invalidateAfterUninstall,
    required Future<String?> Function() requestUninstallApk,
  }) async {
    final ok = await confirmAction(
      context,
      content:
          '将把 APK 内的$label固化到应用内目录'
          '${filesInstalled ? '（覆盖现有组件，以 APK 版本为准）' : ''}，'
          '然后跳转系统卸载已安装的插件 APK'
          '（卸载需在系统页再点一次确认），确定继续？',
      confirmText: '固化并卸载',
    );
    if (!ok) return;
    setState(() => _converting = true);
    try {
      // APK 元数据随组件固化落盘 plugin.json——应用内来源的版本行展示来源
      final meta = <String, String>{
        if ((apk['pluginVersion']?.toString() ?? '').isNotEmpty)
          'pluginVersion': apk['pluginVersion'].toString(),
        'component': component,
        if ((apk['componentVersion']?.toString() ?? '').isNotEmpty)
          'componentVersion': apk['componentVersion'].toString(),
      };
      final count = await PluginCenter.installFromLibDir(
        apk['libDir'].toString(),
        meta: meta,
        plugin: plugin,
      );
      SmartDialog.showToast('已复制 $count 个组件到应用内');
      if (invalidate != null) await invalidate();
      await _query(refresh: true);
      final err = await requestUninstallApk();
      if (err != null) {
        SmartDialog.showToast(err);
      } else if (invalidateAfterUninstall != null) {
        // 已跳系统卸载页：用户确认卸载期间缓存可能被面板探测重建，
        // 返回 app 前失效一次，避免「APK 已卸仍报已安装」
        await invalidateAfterUninstall();
      }
    } catch (e) {
      SmartDialog.showToast('转换失败：$e');
    } finally {
      if (mounted) setState(() => _converting = false);
    }
  }

  /// files/APK 双分支卸载统一链（mpv/fjs/qjs 同构收敛，P2-1）：
  /// files 来源 = 删应用内目录 +「已卸载」；APK 来源 = 跳系统卸载页。
  Future<void> _uninstallDualBranch(
    BuildContext context, {
    required bool filesInstalled,
    required String filesContent,
    required String apkContent,
    required Future<void> Function() removeFiles,
    required Future<String?> Function() uninstallApk,
    String apkToast = '请在系统页确认卸载',
  }) async {
    final ok = await confirmAction(
      context,
      content: filesInstalled ? filesContent : apkContent,
      confirmText: '卸载',
    );
    if (!ok) return;
    if (filesInstalled) {
      await removeFiles();
      SmartDialog.showToast('已卸载');
    } else {
      final err = await uninstallApk();
      SmartDialog.showToast(err ?? apkToast);
    }
    await _query(refresh: true);
  }

  /// 并存识别三态（mpv/qjs 卡逐字重复上提，P2-1）：应用内已固化 +
  /// APK 仍安装 → 版本比较三态文案；返回 (hint, apkVsFiles)。
  (String?, int?) _coexistHint(
    bool filesInstalled,
    Map<String, Object?>? apkInfo,
    String filesVersion,
  ) {
    if (!filesInstalled || apkInfo == null) return (null, null);
    final av = apkInfo['pluginVersion']?.toString() ?? '';
    if (filesVersion.isNotEmpty && av.isNotEmpty) {
      final r = PluginCenter.compareVersions(av, filesVersion);
      return (
        r > 0
            ? '检测到已安装 APK（版本 $av）· 有更新，可固化到应用内'
            : r == 0
            ? '检测到已安装 APK（版本 $av）· 与应用内一致，可固化后卸载'
            : '检测到已安装 APK（版本 $av）· 低于应用内版本，可卸载 APK',
        r,
      );
    }
    return ('检测到已安装 APK · 可固化到应用内（完成后自动卸载）', null);
  }

  /// 插件卡状态行（「来源 · 插件版本 · 组件版本」，P2-1 七处归一）
  String _pluginStatusLine(
    String source,
    String pluginVer, [
    String? compLabel,
    String compVer = '',
  ]) {
    return [
      '来源：$source',
      if (pluginVer.isNotEmpty) '插件版本 $pluginVer',
      if (compLabel != null && compVer.isNotEmpty) '$compLabel $compVer',
    ].join(' · ');
  }

  Future<void> _uninstall() async {
    await _uninstallDualBranch(
      context,
      filesInstalled: _filesInstalled,
      filesContent: '卸载将删除插件目录内的全部文件，确定继续？',
      apkContent: '该插件来自已安装的应用，将跳转系统设置手动卸载，确定继续？',
      removeFiles: () async {
        await PluginCenter.uninstall();
        KernelPluginManager.invalidateInfo();
      },
      uninstallApk: () async => null,
      apkToast: '请在系统设置 → 应用管理中卸载 MPV 插件',
    );
  }

  /// 一键转换：已安装插件 APK 的 so 复制到应用内目录 → 跳系统卸载页
  /// 移除 APK 与桌面图标（复制成功后 MPV 仍可用：内存中已加载的 so
  /// 不受卸载影响，下次启动改走 files 目录）
  Future<void> _convertToFiles(BuildContext context) {
    final apk = _apkInfo;
    if (apk == null) return Future.value();
    return _solidifyToFiles(
      context,
      label: '插件组件',
      filesInstalled: _filesInstalled,
      apk: apk,
      component: 'mpv',
      invalidateAfterUninstall: () async =>
          KernelPluginManager.invalidateInfo(),
      requestUninstallApk: KernelPluginManager.requestUninstallApk,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 自动化语义 id（真机禁坐标盲点，控件必注册 UiActions）
    UiActions.bindScope('plugins', {
      'plugins.perm': _manageStoragePermission,
      'plugins.saf': _openSafFolder,
      'plugins.import': _askImport,
      'plugins.rescan': () => _askRescan(context),
      'plugins.mpv.solidify': () => _convertToFiles(context),
      'plugins.qjs.solidify': () => _convertQjsToFiles(context),
      'plugins.py.perm': _ensurePyStorage,
      'plugins.py.allfiles': _openPyAllFilesAccess,
      'plugins.py.write': _togglePyWriteGrant,
      'plugins.py.uninstall': () => _uninstallPyApk(context),
      'plugins.bundle': _openBundleInstaller,
      'plugins.bundle.binary': _importBinaryFromBundle,
      'plugins.services': () => _tabController.animateTo(1),
      'plugins.plug': () => _tabController.animateTo(0),
      'plugins.market': () => _tabController.animateTo(2),
      // AppBar 顶部动作（自动化禁坐标铁律；横屏弹窗验收曾因无 id 只能
      // D-pad 盲试——2026-09-25 补）：服务 tab 本地网关 / 市场 tab 刷新
        'plugins.gateway': () => _showGatewayInfo(context),
        // PC 专属：资源浏览器打开 sdcard 数据树（放服务包/spider 源入口）
        'plugins.sdcard.open': _openSdcardInExplorer,
      // 端口占用清理（2026-09-27）：插件/服务两 tab 顶部共用同一动作
      'plugins.portfix': () => _portCleanup(context),
      'plugins.mcp.copyjson': _copyClaudeJson,
      'plugins.mcp.reset': resetMcpTokenNow,
      'plugins.market.refresh': _refreshMarket,
      // 签名未信任插件的「信任并启用」（2026-10-22 插件劫持防护）：
      // 必须在 build 期注册而不是回调内——自动化/真机验收按 id 直接点，
      // 回调内注册只有「已经点过一次」之后才存在（仓库铁律：控件必注册）。
      for (final d in PluginDescriptors.all)
        if (_st(d).apkUntrusted) 'plugin.trust.${d.package}': () => _acceptPluginTrust(d),
      // binary 卡动作（单插件现实下指向首个；多插件时以首个为代表）
      if (BinaryPluginManager.scanned.isNotEmpty) ...{
        'plugins.binary.config': () =>
            _binaryEditConfig(context, BinaryPluginManager.scanned.first),
        'plugins.binary.log': () =>
            showBinaryLogSheet(context, BinaryPluginManager.scanned.first),
        'plugins.binary.web': () {
          final info = BinaryPluginManager.scanned.first;
          final port = BinaryPluginManager.portOf(info.name);
          final isUp =
              BinaryPluginManager.statusOf(info.name) ==
                  BinaryPluginStatus.running ||
              BinaryPluginManager.statusOf(info.name) ==
                  BinaryPluginStatus.unhealthy;
          if (port == null || !isUp) {
            SmartDialog.showToast('${info.displayTitle} 服务未运行，请先启动服务');
            return;
          }
          openServiceWeb(context, title: info.displayTitle, port: port);
        },
        'plugins.binary.run': () =>
            _binaryRunToggle(context, BinaryPluginManager.scanned.first),
        'plugins.binary.uninstall': () =>
            _binaryUninstall(context, BinaryPluginManager.scanned.first),
      },
    });
    // AppBar 自带返回按钮：对齐收藏/历史页（现在是路由页而非底部 tab）。
    // 顶部动作按 tab 归属拆分（PLUGIN-CENTER-UNIFY 原型，2026-09-17 定稿）：
    // 插件 = 授权管理（全页唯一 tonal 填充位）→ SAF → 重新检测（殿后）；
    // 服务 = 本地网关（网关服务于进程服务/MCP）；市场 = 刷新市场。
    // 导入插件包/添加服务/添加市场三个添加类入口统一右下角 FAB（见
    // floatingActionButton），UiActions id 全部保留。
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: const Text('插件中心'),
        actions: [
          ...switch (_tabIndex) {
            0 => <Widget>[
              IconButton(
                tooltip: '端口占用清理',
                icon: const Icon(Icons.cleaning_services, size: 20),
                onPressed: () => _portCleanup(context),
              ),
              // 授权管理/SAF 是 Android 存储体系专属（PC-PLUGIN-DESIGN §4.2：
              // 桌面无存储权限概念，不渲染）
              if (Platform.isAndroid) ...[
                IconButton.filledTonal(
                  tooltip: '授权管理',
                  icon: const Icon(Icons.verified_user, size: 20),
                  onPressed: _manageStoragePermission,
                ),
                // SAF 文件夹授权手动入口：无视当前授权状态直接拉起目录选择器
                //（幽灵态兜底/重选目录/换机后补授权；「授权管理」是自动判断流程）
                IconButton(
                  tooltip: '文件夹授权（SAF）',
                  icon: const Icon(Icons.create_new_folder_outlined, size: 20),
                  onPressed: _openSafFolder,
                ),
              ],
              IconButton(
                tooltip: '重新检测',
                icon: const Icon(Icons.refresh, size: 20),
                onPressed: () => _askRescan(context),
              ),
            ],
            1 => <Widget>[
              // 用资源浏览器打开 sdcard 模拟树（仅 PC：用户放服务包/spider
              // 源的入口，PC 路径深不好找——2026-10-10 用户需求）
              if (Platform.isWindows)
                IconButton(
                  tooltip: '打开数据目录（sdcard）',
                  icon: const Icon(Icons.folder_open, size: 20),
                  onPressed: _openSdcardInExplorer,
                ),
              IconButton(
                tooltip: '端口占用清理',
                icon: const Icon(Icons.cleaning_services, size: 20),
                onPressed: () => _portCleanup(context),
              ),
              IconButton(
                tooltip: '本地网关',
                icon: const Icon(Icons.lan_outlined, size: 20),
                onPressed: () => _showGatewayInfo(context),
              ),
            ],
            _ => <Widget>[
              IconButton(
                tooltip: '刷新市场',
                icon: const Icon(Icons.refresh, size: 20),
                onPressed: () => _refreshMarket(confirm: true),
              ),
            ],
          },
          const SizedBox(width: 4),
        ],
        bottom: TabBar(
          controller: _tabController,
          dividerColor: cs.outlineVariant,
          tabs: const [
            Tab(text: '插件'),
            Tab(text: '服务'),
            Tab(text: '市场'),
          ],
        ),
      ),
      // 统一右下角 FAB（原型：三 tab 同位同形同图标，点击动作随 tab）；
      // 服务 tab 的添加服务 FAB 由 ServicesTab 内部提供（历史形态，
      // 位置参数与 Scaffold FAB 对齐）。PC-PLUGIN-DESIGN §4.2：全平台启用
      floatingActionButton: switch (_tabIndex) {
        0 => FloatingActionButton(
          tooltip: '导入插件包',
          onPressed: _importing ? null : _askImport,
          child: _importing
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.add),
        ),
        1 => FloatingActionButton(
          tooltip: '添加服务',
          onPressed: () => showServiceFormSheet(context),
          child: const Icon(Icons.add),
        ),
        2 => FloatingActionButton(
          tooltip: '添加市场',
          onPressed: () => showMarketAddSheet(context),
          child: const Icon(Icons.add),
        ),
        _ => null,
      },
      body: TabBarView(
        controller: _tabController,
        children: [
          // —— Tab 1：插件（Android 渲染集见 _androidBody；桌面渲染集见
          // _desktopBody——PC-PLUGIN-DESIGN §4.2：QJS 内置卡 + 运行时
          // 三槽位常驻 + binary/fjs 动态卡，APK 形态卡不渲染）——
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _loading
                    ? const Center(
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Platform.isAndroid
                    ? _androidBody(context)
                    : _desktopBody(context),
              ),
            ],
          ),
          // —— Tab 2：服务（用户自定义进程服务）——
          ServicesTab(focusServiceId: _focusSvcId),
          // —— Tab 3：市场（PC-PLUGIN-DESIGN §4.3：桌面与 Android 同构）——
          const MarketTab(),
        ],
      ),
    );
  }

  /// SAF 文件夹授权（手动入口）：直接拉起系统目录选择器并持久化读写，
  /// 无视当前授权状态（重选目录/幽灵态兜底/换机后补授权）。
  /// 选择器返回即 app resumed，didChangeAppLifecycleState 会自动刷新状态
  Future<void> _openSafFolder() async {
    if (!Platform.isAndroid) {
      SmartDialog.showToast('桌面端无需存储权限');
      return;
    }
    final phys = await PathPicker.pickDirectory();
    if (phys == null) return; // 用户取消静默；解析失败已由封装 toast 引导
    SmartDialog.showToast(
      await StoragePermission.has() ? '文件夹授权成功' : '已授权但目录仍不可写，请选择 dsplayer 目录',
    );
  }

  /// py 卡片「卸载」：跳系统卸载确认页移除插件 APK
  Future<void> _uninstallPyApk(BuildContext context) async {
    if (!_pyInstalled) {
      SmartDialog.showToast('Python 引擎插件未安装');
      return;
    }
    final ok = await confirmAction(
      context,
      content:
          '将跳转系统设置手动卸载 Python 引擎插件 APK'
          '（卸载后 py 源不可用，sdcard 本地源文件保留），确定继续？',
      confirmText: '卸载',
    );
    if (!ok) return;
    final err = await PyPluginManager.requestUninstallApk();
    if (err != null) {
      SmartDialog.showToast(err);
    } else {
      KernelPluginManager.invalidateInfo();
    }
  }

  /// py 卡片「授权文件访问」：完整授权流程（系统页三级兜底 + 幽灵态
  /// 自动落 SAF 文件夹授权），失败原因如实提示（此前误把失败当成功
  /// 提示「请在系统页开启后返回」，用户只看到误导文案无任何页面弹出）
  Future<void> _ensurePyStorage() async {
    final err = await StoragePermission.ensureCompatible();
    if (err != null) {
      SmartDialog.showToast(err);
    }
  }

  /// 存储权限授权管理（app 级基础能力入口）：已授权 toast 确认；
  /// 未授权走完整授权流程（系统「所有文件访问」页三级兜底，幽灵态设备
  /// 自动落 SAF 文件夹授权；回来 AppLifecycle 恢复后自动刷新插件状态）
  Future<void> _manageStoragePermission() async {
    if (!Platform.isAndroid) {
      SmartDialog.showToast('桌面端无需存储权限');
      return;
    }
    if (await StoragePermission.has()) {
      SmartDialog.showToast('文件访问权限已授予');
      return;
    }
    final err = await StoragePermission.ensureCompatible();
    SmartDialog.showToast(err ?? '存储访问已就绪');
  }

  /// 导入前弹说明确认（docs/plugin/PY-PLUGIN-DESIGN.md 用户要求：操作入口收头部 +
  /// 二次确认弹详细说明，页面主体只留卡片）
  /// 可导入插件名清单（从注册表动态生成——新增导入型插件自动跟上，
  /// 不再人肉维护文案）；binary 服务插件走 zip 导入通道同样计入
  String get _importableNames => PluginDescriptors.all
      .where((d) => d.filesDir != null || d is BinaryPluginDescriptor)
      .map((d) => d.displayName)
      .join(' / ');

  /// 仅 APK 直装插件名清单（installMode=apk，无 files 导入通道）
  String get _apkOnlyNames => PluginDescriptors.all
      .where((d) => d.filesDir == null && d is! BinaryPluginDescriptor)
      .map((d) => d.displayName)
      .join(' / ');

  Future<void> _askImport() async {
    // 源码包落点文案按平台（桌面扁平化后 = <数据根>/sdcard/dsplayer/spider/，
    // 与移动端 sdcard/dsplayer/spider/ 同构表述）
    final spiderRoot = Platform.isAndroid
        ? 'sdcard/dsplayer/spider/'
        : '数据目录/sdcard/dsplayer/spider/';
    final ok = await confirmAction(
      context,
      content:
          '导入插件包（.apk / .zip / .json）\n\n'
          '按包内容自动识别类型，安装到对应位置（与市场安装同语义）。\n\n'
          '· 组件包：$_importableNames\n'
          '· 源码包（dr2/dr3/hipy/js 目录或带 source.json）解压到 '
          '$spiderRoot\n'
          '· 电视源包（.json，含 lives）导入即启用，切电视页生效\n'
          '· 服务包（zip 带 server.json）自动创建服务（启动需 nodejs）\n'
          '· APK 直装型：$_apkOnlyNames——导入即拉起系统安装器\n'
          '· 同名组件包导入前询问是否覆盖（运行中的服务先自动停止）；'
          '整合包 APK 请直接安装，不支持导入',
      confirmText: '选择文件导入',
    );
    if (!ok) return;
    _import();
  }

  Future<void> _askRescan(BuildContext context) async {
    final ok = await confirmAction(
      context,
      content:
          '重新检测插件？\n\n'
          '将重新查询全部插件（${PluginDescriptors.all.map((d) => d.displayName).join(' / ')}）'
          '的安装状态和版本号。\n\n'
          '· 仅刷新展示状态，不改动任何插件文件与数据\n'
          '· 刚安装/卸载完插件 APK 后可用它刷新状态',
      confirmText: '开始检测',
    );
    if (!ok) return;
    _query(refresh: true);
  }

  /// 市场 tab 刷新（右上角按钮带二次确认；自动化通道 plugins.market.refresh
  /// 直驱不弹窗——无人值守场景点不了对话框）。防重入：刷新进行中忽略再触发
  bool _marketRefreshing = false;

  Future<void> _refreshMarket({bool confirm = false}) async {
    if (_marketRefreshing) return;
    if (confirm) {
      final ok = await confirmAction(
        context,
        content:
            '刷新市场？\n\n'
            '将重新拉取全部市场索引并更新插件列表。\n\n'
            '· 仅刷新索引展示，不改动已安装插件\n'
            '· 弱网下拉取失败的市场会继续展示缓存索引',
        confirmText: '刷新',
      );
      if (!ok) return;
    }
    _marketRefreshing = true;
    try {
      final fails = await MarketManager.refreshAll();
      await MarketManager.probeLocal();
      SmartDialog.showToast(fails == 0 ? '市场已刷新' : '$fails 个市场拉取失败，已展示缓存索引');
    } finally {
      _marketRefreshing = false;
    }
  }

  /// 复制 Claude Desktop 可导入的 mcpServers JSON（弹窗按钮与
  /// automation id 同一实现，AGENT-TAB/AICHAT token 行业化改造）
  Future<void> _copyClaudeJson() async {
    final port = LocalGateway.instance.port;
    var lanIps = <String>[];
    try {
      lanIps =
          (await NetworkInterface.list(
                type: InternetAddressType.IPv4,
                includeLoopback: false,
              ))
              .expand((i) => i.addresses)
              .where((a) => !a.isLoopback)
              .map((a) => a.address)
              .toList();
    } catch (_) {}
    final base = lanIps.isEmpty
        ? 'http://127.0.0.1:${port ?? 9978}'
        : 'http://${lanIps.first}:$port';
    Clipboard.setData(
      ClipboardData(
        text: McpServer.mcpServersJson(base, McpServer.instance.token),
      ),
    );
    SmartDialog.showToast('已复制 Claude 配置 JSON');
  }

  /// 重置 MCP token（置空惰性再生，新格式 mcp_ 前缀；旧凭证立即失效）。
  /// 走 [McpServer.resetToken]——它 bump `tokenRevision`，弹窗里的鉴权头行
  /// 监听该信号即时刷新（UI 按钮与自动化两条路径共用同一实现）。
  String resetMcpTokenNow() {
    final fresh = McpServer.instance.resetToken();
    return fresh;
  }

  /// 本地网关信息弹窗：状态/端口/局域网地址/MCP token（电脑端 MCP 客户端
  /// 配置用，docs/infra/LOCAL-PROXY-MCP-DESIGN.md §6.2/§七）。
  /// 横屏（TV/手机横屏）矮视口下单列长内容必溢出——左右两列（地址/二维码
  /// 左、开关/token 右），全形态外层滚动兜底（多 IP 场景竖屏也会超）
  Future<void> _showGatewayInfo(BuildContext context) async {
    final cs = Theme.of(context).colorScheme;
    final running = LocalGateway.instance.running;
    final port = LocalGateway.instance.port;
    // token 不做 final 快照：重置后要立刻反映到「鉴权头」行（见
    // addrRows 内注释——旧实现是弹窗外层读一次，重绘拿不到新值）
    var lanIps = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      lanIps = interfaces
          .expand((i) => i.addresses)
          .where((a) => !a.isLoopback)
          .map((a) => a.address)
          .toList();
    } catch (_) {}
    if (!context.mounted) return;

    // 紧凑地址行：定宽服务标签 + 地址 + 复制（2026-09-26 用户反馈弹窗太长：
    // 三段「代理入口/aichat/MCP」标签行删除，标签合并进行内；鉴权头并入地址表）
    Widget addrRow(String label, String text, String tip) => Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 58,
          child: Text(
            label,
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
        ),
        Expanded(
          child: SelectableText(text, style: const TextStyle(fontSize: 12)),
        ),
        IconButton(
          tooltip: tip,
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
          icon: const Icon(Icons.copy, size: 15),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: text));
            SmartDialog.showToast('已复制');
          },
        ),
      ],
    );

    List<Widget> addrRows() => [
      for (final (i, ip) in lanIps.indexed) ...[
        if (i > 0) const Divider(height: 14),
        if (lanIps.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Text(
              ip,
              style: TextStyle(
                fontSize: 10.5,
                fontFamily: 'monospace',
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        addrRow('播放代理', 'http://$ip:${port ?? '-'}', '复制代理入口地址'),
        addrRow('AI 遥控', 'http://$ip:${port ?? '-'}/aichat', '复制 aichat 地址'),
        addrRow('MCP 端点', 'http://$ip:${port ?? '-'}/mcp', '复制 MCP 端点'),
      ],
      // 鉴权头：监听 tokenRevision 原地刷新（2026-10-19 用户实锤「重置后
      // 要退出重进才变」）。旧实现在弹窗外层 `final token = ...` 读一次
      // 快照——重绘拿到的还是旧串。走 ValueListenableBuilder 后 UI 按钮与
      // 自动化（plugins.mcp.reset）两条重置路径都能即时反映。
      ValueListenableBuilder<int>(
        valueListenable: McpServer.tokenRevision,
        builder: (_, _, _) => addrRow(
          '鉴权头',
          'Authorization: Bearer ${McpServer.instance.token}',
          '复制 Authorization 头',
        ),
      ),
    ];

    // 开关行：标题 + 单行副标题（原两三行说明压缩）
    Widget switchRow(
      String title,
      String sub,
      bool value,
      ValueChanged<bool> onChanged,
    ) => Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
              Text(
                sub,
                style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
        Switch(
          value: value,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          onChanged: onChanged,
        ),
      ],
    );

    // 操作按钮 + 二维码并排（原二维码独立块 122px 高 → 并排后 ~90px）
    Widget actionsAndQr(StateSetter setDlg) => Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                onPressed: _copyClaudeJson,
                icon: const Icon(Icons.copy, size: 15),
                label: const Text(
                  '复制 Claude 配置 JSON',
                  style: TextStyle(fontSize: 11),
                ),
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                onPressed: () {
                  // 重置 + 立即重绘（鉴权头行在 addrRows 里现读 token，
                  // 重绘即显示新值，无需退出重进）
                  resetMcpTokenNow();
                  setDlg(() {});
                  SmartDialog.showToast('token 已重置，旧凭证立即失效');
                },
                icon: const Icon(Icons.refresh, size: 15),
                label: const Text('重置 token', style: TextStyle(fontSize: 11)),
              ),
            ],
          ),
        ),
        // 首个局域网地址的扫码直达（TV 屏显码手机扫，P4）
        if (lanIps.isNotEmpty && port != null) ...[
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: const Color(0xFFFFFFFF),
              borderRadius: BorderRadius.circular(8),
            ),
            child: QrImageView(
              data: 'http://${lanIps.first}:$port/aichat',
              version: QrVersions.auto,
              size: 84,
              backgroundColor: const Color(0xFFFFFFFF),
            ),
          ),
        ],
      ],
    );

    Widget statusLine() => Text(
      running ? '运行中 · 端口 $port' : '未启动',
      style: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: running ? cs.primary : cs.error,
      ),
    );

    List<Widget> switchRows(StateSetter setDlg) => [
      switchRow(
        'AI 遥控免配置',
        'token 随页面下发；关 = 在页面设置里手动填',
        Pref.aiChatAutoToken,
        (v) => setDlg(() => Pref.aiChatAutoToken = v),
      ),
      switchRow(
        'MCP 控制类工具',
        '动作/点击/源管理/设置写入/沙盒等；关 = 只保留只读查询',
        Pref.mcpControlEnabled,
        (v) {
          setDlg(() => Pref.mcpControlEnabled = v);
          McpServer.instance.notifyToolsChanged();
        },
      ),
    ];

    Widget configHint() => Text(
      '「复制 Claude 配置 JSON」可直接粘进 claude_desktop_config.json',
      style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
    );

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('本地网关'),
          // 默认 560dp 装不下双列（URL 折行/按钮压扁），横屏与桌面放宽；
          // 竖屏窄屏仍由屏幕宽度自然受限
          constraints: const BoxConstraints(maxWidth: 760),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: isLandscapeUiForm
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              statusLine(),
                              const SizedBox(height: 6),
                              ...addrRows(),
                            ],
                          ),
                        ),
                        const SizedBox(width: 18),
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              actionsAndQr(setDlg),
                              ...switchRows(setDlg),
                              const SizedBox(height: 4),
                              configHint(),
                            ],
                          ),
                        ),
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        statusLine(),
                        const SizedBox(height: 6),
                        ...addrRows(),
                        const SizedBox(height: 8),
                        actionsAndQr(setDlg),
                        ...switchRows(setDlg),
                        const SizedBox(height: 4),
                        configHint(),
                      ],
                    ),
            ),
          ),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
  }

  /// 桌面插件渲染集（PC-PLUGIN-DESIGN §4.2，与 _androidBody 分列）：
  /// ① QJS 卡（内置态恒渲染）；② 运行时三槽位常驻（nodejs/php/python——
  /// 服务预设/表单的已知依赖，常驻才有发现性；**PC 对 Android「仅渲染
  /// 已装卡」的唯一刻意偏离**）；③ binary 非 runtime 动态卡（装了才出）；
  /// ④ fjs 存量卡（如残留）。
  /// APK 形态（mpv/ijk/ffmpeg/py Chaquopy）与整合包横幅不渲染。
  Widget _desktopBody(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const slotIds = ['nodejs', 'php', 'python'];
    // 槽位已装实体名集合（win 包实体名带 -win 后缀，PC-PLUGIN-DESIGN §4.4）
    final slotEntityNames = {
      for (final id in slotIds)
        if (_slotRuntimeOf(id) != null) _slotRuntimeOf(id)!.name,
    };
    final extraBinaries = BinaryPluginManager.scanned
        .where((i) => !slotEntityNames.contains(i.name))
        // native-lib（qjs-win/mpv-win，PC 拆包 §三）不建服务卡——由引擎/
        // 内核卡消费（qjs 卡聚合 qjs-win 态，mpv-win 走内核面板）
        .where((i) => !i.isNativeLib)
        .toList();
    // 统一卡片槽（key=置顶锚 / title=搜索匹配键 / builder=卡片构造），
    // 搜索过滤 + 置顶排序与 Android 口径一致（2026-10-13）
    final slots = <(String, String, Widget Function())>[
      (
        PluginDescriptors.qjs.marketId ?? 'qjs',
        PluginDescriptors.qjs.displayName,
        () => _qjsCard(context, cs),
      ),
      for (final id in slotIds)
        (
          'runtime:$id',
          switch (id) {
            'nodejs' => 'Node.js 运行时',
            'php' => 'PHP 运行时',
            _ => 'Python 运行时',
          },
          () => _runtimeSlotCard(context, cs, id),
        ),
      for (final info in extraBinaries)
        (info.name, info.displayTitle, () => _binaryCard(context, cs, info)),
      ];
    final kw = _pluginKw.toLowerCase();
    final visible = _pinFirst(
      kw.isEmpty
          ? slots
          : slots.where((s) => s.$2.toLowerCase().contains(kw)).toList(),
      (s) => s.$1,
    );
    return ListView(
      // 底部 96 触底安全：末张卡不被右下角 FAB 遮挡（对齐 Android 口径）
      // + 系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 全仓排查）
      padding: EdgeInsets.fromLTRB(
          12, 0, 12, 96 + MediaQuery.paddingOf(context).bottom),
      children: [
        _pluginSummaryBar(cs, slots.length, visible.length),
        if (_pluginSearchOpen)
          PluginSearchBar(
            onChanged: (v) => setState(() => _pluginKw = v),
            hint: '搜索插件…',
            padding: const EdgeInsets.fromLTRB(0, 0, 0, 8),
          ),
        for (final s in visible) ...[
          _pinWrap(context, s.$1, s.$3()),
          const SizedBox(height: 8),
        ],
      ],
    );
  }

  /// 运行时槽位已装实体查找（双形态互认）：Android 包名 nodejs/php/python
  /// 与 PC win 包实体名 nodejs-win/php-win/python-win（市场独立 id，
  /// binary_plugin_model.matchesRuntimeRole）等价
  BinaryPluginInfo? _slotRuntimeOf(String id) => BinaryPluginManager.scanned
      .where((i) => i.isRuntime && BinaryPluginInfo.matchesRuntimeRole(i.name, id))
      .firstOrNull;

  /// PC 运行时槽位卡（PC-PLUGIN-DESIGN §4.2/§4.5）：三态——
  /// 插件包已装（复用 _runtimeCard）/ 系统探测（PATH 命中，可免下载直接
  /// 配服务）/ 未安装引导。未安装态开关禁用（onToggle null），不渲染卸载。
  Widget _runtimeSlotCard(BuildContext context, ColorScheme cs, String id) {
    final info = _slotRuntimeOf(id);
    if (info != null) return _runtimeCard(context, cs, info);
    final systemPath = SystemRuntimeProbe.probe(id);
    if (systemPath != null) {
      return PluginCard(
        icon: Icons.memory,
        title: switch (id) {
          'nodejs' => 'Node.js 运行时',
          'php' => 'PHP 运行时',
          _ => 'Python 运行时',
        },
        statusLine: '系统运行时 · $systemPath（PATH 探测）',
        hints: const [
          PluginCardHint('检测到系统已安装，服务表单可直接引用该路径，无需安装插件包'),
        ],
        description: _runtimeSlotDesc(id),
        specialActions: [
          PluginCardAction(
            '去市场安装插件包',
            Icons.storefront_outlined,
            () => _tabController.animateTo(2),
          ),
        ],
      );
    }
    return PluginCard(
      icon: Icons.memory,
      title: switch (id) {
        'nodejs' => 'Node.js 运行时',
        'php' => 'PHP 运行时',
        _ => 'Python 运行时',
      },
      statusLine: '未安装',
      hints: const [
        PluginCardHint('可安装 Windows 运行时包，或使用系统已安装的运行时'),
      ],
      description: _runtimeSlotDesc(id),
      specialActions: [
        PluginCardAction(
          '去市场安装',
          Icons.storefront_outlined,
          () => _tabController.animateTo(2),
        ),
      ],
    );
  }

  String _runtimeSlotDesc(String id) => switch (id) {
        'nodejs' =>
          'drpyS / drpy-node 服务源依赖。Windows 包采用 Node.js 官方 '
              'win-x64 发行版打包。',
        'php' =>
          'T4-PHP 服务源（php -S 内置服务器）与 drpy-node 的 php 源桥依赖。'
              '依赖 VC++ 运行库（未装时 php.exe 起不来）。',
        _ =>
          '定位：PyT4 服务源 / drpys 服务端 py 源 / 编程调试。PC 不直接驱动 '
              'hipy 客户端源——py 源请经 drpys 服务端使用。',
      };

  Widget _androidBody(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 五插件统一口径：未安装一律不出现在列表（MPV 原行为推广到全部），
    // 全部未安装时才显示通用安装引导空态
    final anyInstalled = PluginDescriptors.all.any((d) => _st(d).installed);
    // 整合包「已装齐」口径：ABI 不支持的插件豁免（装不了的不引导用户白装）；
    // binary 插件走 zip 导入通道，bundle 不含（installableByBundle=false 同豁免）
    final allInstalled = PluginDescriptors.all
        .where((d) => d.installableByBundle)
        .every((d) => _st(d).installed || !_st(d).abiSupported);
    // **卡级扁平序列**（2026-10-13 排序根治）：binary descriptor 一对多
    // （每个已装 binary 插件一张卡），此前按 descriptor 排序时置顶实体名
    // （mediaProxy 等）命中不了组键——binary 卡只在组内移动、整页位置不动
    // （用户实锤）。展开为 (置顶键, 搜索键, 卡) 扁平表后，置顶/搜索/统计
    // 全部卡级口径，binary 单卡置顶排到全页最前
    final kw = _pluginKw.toLowerCase();
    final allCards = <(String, String, Widget)>[
      for (final d in PluginDescriptors.all)
        if (_st(d).installed)
          if (identical(d, PluginDescriptors.binary))
            for (final info in BinaryPluginManager.scanned)
              (info.name, info.displayTitle, _binaryCard(context, cs, info))
          else if (_st(d).abiSupported)
            (d.marketId ?? d.package, d.displayName, _cardOf(context, cs, d))
          else
            (d.marketId ?? d.package, d.displayName,
                _unsupportedCard(context, cs, d)),
    ];
    final visible = _pinFirst(
      kw.isEmpty
          ? allCards
          : allCards
              .where((c) => c.$2.toLowerCase().contains(kw))
              .toList(),
      (c) => c.$1,
    );
    return ListView(
      // 底部 96 触底安全：末张卡不被右下角 FAB 遮挡（对齐服务页口径）
      // + 系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 全仓排查）
      padding: EdgeInsets.fromLTRB(
          12, 0, 12, 96 + MediaQuery.paddingOf(context).bottom),
      children: [
        if (anyInstalled) ...[
          _pluginSummaryBar(cs, allCards.length, visible.length),
          if (_pluginSearchOpen)
            PluginSearchBar(
              onChanged: (v) => setState(() => _pluginKw = v),
              hint: '搜索插件…',
              padding: const EdgeInsets.fromLTRB(0, 0, 0, 8),
            ),
        ],
        // 整合包引导横幅：APK 插件有缺口 → 一键安装器（docs/plugin/PLUGIN-BUNDLE-DESIGN.md
        // §五）；APK 全就位但 binary 插件缺失 → 一键导入整合包内置插件包 zip
        if (_bundleVersion != null && !allInstalled) ...[
          _bundleBanner(context, cs),
          const SizedBox(height: 8),
        ] else if (_bundleVersion != null &&
            !_st(PluginDescriptors.binary).installed) ...[
          _bundleBinaryBanner(context, cs),
          const SizedBox(height: 8),
        ],
        if (!anyInstalled) ...[
          const SizedBox(height: 48),
          Center(
            child: Column(
              children: [
                Icon(Icons.extension_off, size: 48, color: cs.outline),
                const SizedBox(height: 12),
                const Text(
                  '暂未安装插件',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                Text(
                  // 文案必须指向真实入口：导入是**右下角 FAB**（2026-09-17 三入口 FAB 化定稿），
                  // 桌面端无 FAB（见本页 floatingActionButton 的 !Platform.isAndroid 分支）
                  !Platform.isAndroid
                      ? kDesktopNoPluginNote
                      : '点右下角「+」导入插件包（.apk / .zip），支持：'
                            '$_importableNames\n'
                            '$_apkOnlyNames 请直接安装其 APK',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
        // 卡级序列渲染（binary 已展开为独立卡）：统一外层 wrap——置顶
        // key 卡级唯一，一卡一态一序
        for (final c in visible) ...[
          _pinWrap(context, c.$1, c.$3),
          const SizedBox(height: 8),
        ],
      ],
    );
  }

  /// 市场更新提示（PLUGIN-MARKET-DESIGN §7.5）：该插件 id 在缓存索引中有
  /// 更高版本时追加 hints（读缓存不发网络；本地版本用卡片现成变量，未进过
  /// 市场页（无缓存索引）则不提示）
  List<PluginCardHint> _marketHints(
    String marketId, {
    required String localVersion,
  }) {
    if (localVersion.isEmpty) return const [];
    final m = MarketManager.merged().firstWhereOrNull((x) => x.id == marketId);
    if (m == null || !m.hasUpdate(localVersion)) return const [];
    return [PluginCardHint('市场有新版本 v${m.version}，可到「市场」页更新', highlight: true)];
  }

  /// 卡片分发：**兜底必须 throw 而非静默回退**——ijk 实锤（兜底渲染成
  /// 一张不存在的卡，漏登记无感带病发布）。新增内置插件漏分支时这里
  /// 立刻红屏暴露，开发期即修复；勿把 throw 改回任何静默兜底。
  Widget _cardOf(BuildContext context, ColorScheme cs, PluginDescriptor d) {
    // 已装但签名未信任 → 专属卡（2026-10-22 插件劫持防护）：优先于所有
    // 具体卡片，否则各卡会把 apkMeta=null 渲染成「未安装」而丢掉信任出口
    if (_st(d).apkUntrusted && !_st(d).apkInstalled) {
      return _untrustedCard(context, cs, d);
    }
    if (identical(d, PluginDescriptors.mpv)) return _pluginCard(context);
    if (identical(d, PluginDescriptors.py)) return _pyCard(context, cs);
    if (identical(d, PluginDescriptors.qjs)) return _qjsCard(context, cs);
    if (identical(d, PluginDescriptors.ijk)) return _ijkCard(context, cs);
    if (identical(d, PluginDescriptors.ffmpeg)) return _ffmpegCard(context, cs);
    if (identical(d, PluginDescriptors.binary)) {
      return _binaryCards(context, cs);
    }
    throw StateError(
      '_cardOf: ${d.package} 未登记卡片分支——新增内置插件必须在此同步'
      '（并跑 plugin_descriptor_coverage_test 验证三件套）',
    );
  }

  /// FFmpeg 软解插件卡（plugin_ffmpeg，FongMi media3 fork 的 ffmpeg 软解
  /// so 载体）：无启停外的特殊操作，开关控制 Exo 是否加载软解。
  Widget _ffmpegCard(BuildContext context, ColorScheme cs) {
    final info = _st(PluginDescriptors.ffmpeg).apkMeta;
    final pluginVer = info?['pluginVersion']?.toString() ?? '';
    final compVer = info?['componentVersion']?.toString() ?? '';
    return PluginCard(
      icon: Icons.graphic_eq,
      title: 'FFmpeg 软解插件',
      enabled: Pref.pluginFfmpegEnabled,
      onToggle: (v) {
        GStorage.setting.put(SettingBoxKey.pluginFfmpegEnabled, v);
        SmartDialog.showToast(v ? '已启用，下次播放生效' : '已停用，硬解不支持格式不再软解兜底');
        setState(() {});
      },
      statusLine: _pluginStatusLine('已安装应用', pluginVer, 'ffmpeg', compVer),
      description:
          '为 Exo 内核提供 FFmpeg 音视频软解兜底：AC3/DTS/TrueHD 音轨、'
          'AV1/AVS3/Dolby Vision 等硬解不支持的格式自动回落软解，硬解支持的'
          '仍走硬解。安装后播放自动生效，无需手动开启。',
      hints: _marketHints('ffmpeg', localVersion: pluginVer),
      uninstall: PluginCardAction(
        '卸载',
        Icons.delete_outline,
        () => _uninstallByApk(
          context,
          PluginDescriptors.ffmpeg.package,
          'FFmpeg 软解插件',
        ),
        danger: true,
      ),
    );
  }

  /// 内核卡片「切换内核」共享入口（mpv/ijk 卡同款，原位弹切换面板——
  /// 与播放器控制栏同款面板，选择写 playerKernel，设置页读同一 key 天然同步）。
  /// 新增内核卡片照抄此入口即可，onPick 的按内核加载校验在此收敛。
  Future<void> _showKernelSheetFromCard(BuildContext context) async {
    await showKernelSwitchSheet(
      context,
      current: Pref.playerKernel,
      onPick: (target) async {
        // 面板已在回调前自行 pop（见 showKernelSwitchSheet 注释），此处勿
        // 再 pop——多弹一次会把下方的内核卡片页一并弹掉
        if (target == KernelId.mpv) {
          final err = await KernelPluginManager.ensureMpvLoaded();
          if (err != null) {
            SmartDialog.showToast(err);
            await _query(refresh: true);
            return;
          }
        }
        if (target == KernelId.ijk) {
          final err = await KernelBridgeManager.ensureBridgeLoaded();
          if (err != null) {
            SmartDialog.showToast(err);
            await _query(refresh: true);
            return;
          }
        }
        Pref.playerKernel = target;
        Audit.log('pref.set', target: '播放内核', after: {'kernel': target.name});
        SmartDialog.showToast('已切换内核，重新进入播放生效');
        if (mounted) setState(() {});
      },
    );
  }

  /// IJK 内核卡片（统一模板）。桥接式插件（dex+so 载体）**无 files 固化
  /// 通道**——固化会丢 dex 致本体探测失效，故不提供 solidify 动作
  ///（docs/player/BRIDGE-KERNEL-DESIGN.md §5）
  Widget _ijkCard(BuildContext context, ColorScheme cs) {
    final info = _st(PluginDescriptors.ijk).apkMeta;
    final pluginVer = info?['pluginVersion']?.toString() ?? '';
    final compVer = info?['componentVersion']?.toString() ?? '';
    return PluginCard(
      icon: Icons.smart_display_outlined,
      title: 'IJK 播放内核插件',
      enabled: Pref.pluginIjkEnabled,
      onToggle: (v) {
        GStorage.setting.put(SettingBoxKey.pluginIjkEnabled, v);
        SmartDialog.showToast(v ? '已启用' : '已停用，内核选择将回退 Exo');
        setState(() {});
      },
      statusLine: _pluginStatusLine('已安装应用', pluginVer, 'ijk', compVer),
      description:
          'IJKPlayer 播放内核（CarGuo 修正版，FFmpeg 全协议 + '
          'MediaCodec 硬解 + HTTPS/16K page size）：与 Exo/MPV 三内核任切，'
          '设置「播放器内核」或播放器底栏切换；桥接式插件仅 APK 安装形态，'
          '不支持 zip 导入与固化。',
      hints: _marketHints('ijk', localVersion: pluginVer),
      specialActions: [
        // 与 MPV 卡同款：原位弹内核切换面板（行为一致，共享入口见
        // _showKernelSheetFromCard）
        PluginCardAction(
          '切换内核',
          Icons.swap_horiz,
          () => _showKernelSheetFromCard(context),
        ),
      ],
      uninstall: PluginCardAction(
        '卸载',
        Icons.delete_outline,
        () => _uninstallByApk(context, IjkPluginDescriptor.pkg, 'IJK 播放内核插件'),
        danger: true,
      ),
    );
  }

  /// APK 形态插件卸载（跳系统卸载页后回来自动重查）：fjs/py 同款语义收敛
  Future<void> _uninstallByApk(
    BuildContext context,
    String pkg,
    String name,
  ) async {
    final err = await KernelPluginManager.requestUninstallApk(package: pkg);
    if (err != null) {
      SmartDialog.showToast(err);
      return;
    }
    SmartDialog.showToast('已在系统页卸载 $name 后回到 app 自动刷新');
  }

  /// 签名未信任卡（2026-10-22 插件劫持防护的 UI 出口）。
  ///
  /// 场景：插件装着，但签名既非官方、也不是用户亲手装过的版本（文件管理器
  /// 直装 / 应用商店更新 / 三方包换了签名）。**加载会被 PluginTrust 拒**——
  /// 这里给用户显式的「信任并启用」出口，否则三方插件装了用不了且无从恢复。
  ///
  /// 为什么不是自动放行：插件 so 会进主进程、继承全部权限（外部报告实测
  /// 冒充包可安装、可直接读授权码）。用户点一下「信任」即构成显式授权，
  /// 按包记录；包签名再变会重新拦。
  Widget _untrustedCard(
    BuildContext context,
    ColorScheme cs,
    PluginDescriptor d,
  ) {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.gpp_maybe_outlined, size: 22, color: cs.error),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '${d.displayName}插件',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '插件已安装，但签名未经本应用确认，已阻止加载。'
              '若这是你自己安装的可信插件包（三方市场 / 自编译），'
              '点击下方按钮授权后即可正常使用。',
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                onPressed: () => _acceptPluginTrust(d),
                icon: const Icon(Icons.verified_user_outlined, size: 16),
                label: const Text('信任并启用'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 记录当前已装版本的签名并重探。
  ///
  /// 语义 id 在 `build` 的 `plugins` scope 里注册（`plugin.trust.<pkg>`），
  /// 这里不再重复注册——回调内注册只有「点过一次」之后才存在。
  Future<void> _acceptPluginTrust(PluginDescriptor d) async {
    final ok = await KernelPluginManager.pluginTrustAccept(d.package);
    if (!ok) {
      SmartDialog.showToast('无法读取该插件签名（可能已被卸载）');
      return;
    }
    d.invalidate();
    KernelPluginManager.invalidateInfo();
    await _query(refresh: true);
    if (mounted) SmartDialog.showToast('已授权，插件可正常使用');
  }

  /// ABI 降级卡：声明式降级提示（宿主三 ABI 出包后非支持 ABI 设备的
  /// 已装插件不再伪装「已安装」，M18 收口）
  Widget _unsupportedCard(
    BuildContext context,
    ColorScheme cs,
    PluginDescriptor d,
  ) {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Row(
          children: [
            Icon(Icons.block_outlined, size: 22, color: cs.onSurfaceVariant),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${d.displayName}插件',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${DeviceAbis.unsupportedReason(d.supportedAbis)}，相关功能已停用',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 整合包引导横幅：检测到安装器已装且有未就位插件时点击拉起安装器
  ///（跳过系统安装器返回后本页生命周期 resume 自动重查，横幅随装齐消失）
  Future<void> _openBundleInstaller() async {
    final err = await KernelPluginManager.launchPackageMain(
      bundlePluginIdentity.package,
    );
    if (err != null && mounted) SmartDialog.showToast(err);
  }

  Widget _bundleBanner(BuildContext context, ColorScheme cs) {
    return Card(
      color: cs.primaryContainer,
      margin: EdgeInsets.zero,
      // TV：一键安装横幅（DsFocusBox 补焦点视觉）
      child: DsFocusBox(
        borderRadius: 12,
        onActivate: _openBundleInstaller,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _openBundleInstaller,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Icon(
                  Icons.archive_outlined,
                  size: 22,
                  color: cs.onPrimaryContainer,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '检测到插件整合包，点此一键安装全部插件',
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right,
                  size: 20,
                  color: cs.onPrimaryContainer,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 整合包内置 binary 插件包一键导入横幅：bundle 已装、APK 插件全就位、
  /// binary 缺失时出现。跨包读 bundle sourceDir 提取 assets/plugins/*.zip
  /// 走标准导入链路（零权限，复用魔数/穿越全套校验）
  Widget _bundleBinaryBanner(BuildContext context, ColorScheme cs) {
    return Card(
      color: cs.primaryContainer,
      margin: EdgeInsets.zero,
      // TV：binary 一键导入横幅（DsFocusBox 补焦点视觉）
      child: DsFocusBox(
        borderRadius: 12,
        onActivate: _importingBinary ? null : _importBinaryFromBundle,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _importBinaryFromBundle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Icon(
                  Icons.archive_outlined,
                  size: 22,
                  color: cs.onPrimaryContainer,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '整合包内置二进制插件包，点此一键导入',
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ),
                if (_importingBinary)
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  Icon(
                    Icons.chevron_right,
                    size: 20,
                    color: cs.onPrimaryContainer,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  bool _importingBinary = false;

  /// 从已装整合包 APK 提取 binary 插件 zip 导入：sourceDir 当 zip 读
  /// （与 installFromInstalledApk 同通道），提取逻辑在
  /// [BinaryPluginManager.extractPluginZipsFromBundle]，逐个落临时文件走
  /// installFromFile（binary 路由校验全复用）
  Future<void> _importBinaryFromBundle() async {
    if (_importingBinary) return;
    setState(() => _importingBinary = true);
    try {
      final res = await const MethodChannel('com.dsplayer/kernel_plugin')
          .invokeMethod<Map>('queryApkSourceDir', {
            'package': bundlePluginIdentity.package,
          });
      final src = res?['sourceDir']?.toString();
      if (src == null || !File(src).existsSync()) {
        SmartDialog.showToast('整合包未安装，请先安装整合包');
        return;
      }
      final zips = BinaryPluginManager.extractPluginZipsFromBundle(
        await File(src).readAsBytes(),
      );
      if (zips.isEmpty) {
        SmartDialog.showToast('整合包内未找到插件包（请更新整合包版本）');
        return;
      }
      final tmpDir = await getTemporaryDirectory();
      final imported = <String>[];
      for (final e in zips.entries) {
        final tmp = File('${tmpDir.path}/bundle_import_${e.key}');
        await tmp.writeAsBytes(e.value, flush: true);
        try {
          final r = await PluginCenter.installFromFile(tmp.path);
          imported.add('${e.key}（版本 ${r.version}）');
        } finally {
          if (tmp.existsSync()) tmp.deleteSync();
        }
      }
      SmartDialog.showToast(
        imported.isEmpty ? '导入失败' : '已导入 ${imported.join('、')}',
      );
    } catch (e) {
      SmartDialog.showToast('导入失败：$e');
    } finally {
      if (mounted) setState(() => _importingBinary = false);
      await _query(refresh: true);
    }
  }

  /// QJS 一键转换（对齐 MPV `_convertToFiles`，插件标准 PLUGIN-DESIGN §八）：
  /// 已安装 APK 的 so 复制到应用内 plugins/qjs 目录 → 跳系统卸载页移除 APK
  /// （复制成功后 QJS 引擎仍可用：运行中 worker 不受影响，下次启动改走 files）
  Future<void> _convertQjsToFiles(BuildContext context) {
    final apk = _qjsInfo;
    if (apk == null) return Future.value();
    return _solidifyToFiles(
      context,
      label: 'QJS 引擎组件',
      filesInstalled: _qjsFilesInstalled,
      apk: apk,
      component: 'qjs',
      plugin: QjsPluginDescriptor.dir,
      invalidate: QjsPluginManager.instance.invalidateInfo,
      invalidateAfterUninstall: QjsPluginManager.instance.invalidateInfo,
      requestUninstallApk: QjsPluginManager.instance.requestUninstallApk,
    );
  }

  /// QJS 爬虫引擎卡片（统一模板；PC-PLUGIN-DESIGN §4.2 扩内置态：
  /// 桌面 exe 同目录 dll 随包分发，来源四态 = 内置 / 应用内目录 /
  /// APK / 并存）。qjs 源已在点播源列表可见，无独立管理页。
  /// QJS 卸载（双分支从卡片按钮内联抽出：files 删目录 / APK 跳系统页）
  Future<void> _uninstallQjs(BuildContext context) {
    return _uninstallDualBranch(
      context,
      filesInstalled: _qjsFilesInstalled,
      filesContent:
          '卸载将删除应用内目录的全部 QJS 引擎文件'
          '（卸载后 qjs 源不可用，sdcard 本地源文件保留），确定继续？',
      apkContent:
          '将跳转系统设置手动卸载 QJS 引擎插件 APK'
          '（卸载后 qjs 源不可用，sdcard 本地源文件保留），确定继续？',
      removeFiles: () async {
        await PluginCenter.uninstall(plugin: QjsPluginDescriptor.dir);
        await QjsPluginManager.instance.invalidateInfo();
      },
      uninstallApk: QjsPluginManager.instance.requestUninstallApk,
    );
  }

  // ======== binary 服务插件卡（docs/plugin/BINARY-PLUGIN-DESIGN.md §五）========

  /// binary 卡序列：scan 结果一卡一插件（当前单 mediaProxy，数据驱动多包）
  Widget _binaryCards(BuildContext context, ColorScheme cs) {
    final list = BinaryPluginManager.scanned;
    if (list.isEmpty) return const SizedBox.shrink();
    return Column(
      children: [
        // 纯渲染不 wrap：Android 主列表已卡级扁平化（_androidBody 统一
        // 外层 _pinWrap），此处组内 wrap 会造成双层长按双触发（toggle
        // 两次互相抵消=置顶失效）
        for (var i = 0; i < list.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          _binaryCard(context, cs, list[i]),
        ],
      ],
    );
  }

  Widget _binaryCard(
    BuildContext context,
    ColorScheme cs,
    BinaryPluginInfo info,
  ) {
    // 运行时插件（runtime=="binary-runtime"，SERVICES-DESIGN §1.2）：本身
    // 不启动服务，配置/日志/启停收归「服务」Tab——插件卡仅保留服务承载
    // 概况 + 查看服务 + 卸载
    if (info.isRuntime) return _runtimeCard(context, cs, info);
    final status = BinaryPluginManager.statusOf(info.name);
    final port = BinaryPluginManager.portOf(info.name);
    final lastError = BinaryPluginManager.lastErrorOf(info.name);
    final busy = status == BinaryPluginStatus.starting;
    // 启停按钮文案随状态切换；运行/探活异常态用 warning 色区分
    final isUp =
        status == BinaryPluginStatus.running ||
        status == BinaryPluginStatus.unhealthy;
    final err = BinaryPluginManager.exitNoteOf(info.name) ?? lastError;
    return PluginCard(
      icon: Icons.rocket_launch,
      title: '${info.name} 插件',
      enabled: Pref.binaryPluginEnabled(info.name),
      onToggle: (v) => _binaryToggle(info, v),
      statusLine: _pluginStatusLine('应用内目录', info.version),
      hints: [
        PluginCardHint(
          switch (status) {
            BinaryPluginStatus.running =>
              '${info.displayTitle} 服务运行中 · 端口 ${port ?? '-'}'
                  '${BinaryPluginManager.pidOf(info.name) != null ? ' · PID ${BinaryPluginManager.pidOf(info.name)}' : ''}',
            BinaryPluginStatus.starting => '${info.displayTitle} 服务启动中…',
            BinaryPluginStatus.unhealthy =>
              '${info.displayTitle} ${binaryStatusText(status)}',
            BinaryPluginStatus.crashed =>
              '${info.displayTitle} ${binaryStatusText(status)}'
                  '${err == null ? '' : '（$err）'}',
            BinaryPluginStatus.stopped =>
              err == null
                  ? '${info.displayTitle} ${binaryStatusText(status)}'
                  : '${info.displayTitle} 启动失败：$err',
          },
          highlight: status == BinaryPluginStatus.running,
          error:
              status == BinaryPluginStatus.crashed ||
              status == BinaryPluginStatus.unhealthy ||
              (status == BinaryPluginStatus.stopped && err != null),
        ),
        ..._marketHints(info.name, localVersion: info.version),
      ],
      description:
          '${info.desc.isEmpty ? info.displayTitle : info.desc}。以子进程方式运行，'
          '配置启动参数与环境变量后由宿主拉起。',
      specialActions: [
        PluginCardAction(
          '编辑配置',
          Icons.tune,
          () => _binaryEditConfig(context, info),
        ),
        PluginCardAction(
          '查看日志',
          Icons.article_outlined,
          () => showBinaryLogSheet(context, info),
        ),
        // 「打开 Web」（对齐服务 tab 批次 #9：恒显示，未运行可点弹提示——
        // 条件隐藏曾让用户误以为没有该功能）：自带 Web 界面的服务插件
        //（mediaProxy 等）经共用 WebView 页直达 127.0.0.1:端口
        PluginCardAction(
          '打开 Web',
          Icons.language,
          isUp && port != null
              ? () => openServiceWeb(
                  context,
                  title: info.displayTitle,
                  port: port,
                )
              : () =>
                    SmartDialog.showToast('${info.displayTitle} 服务未运行，请先启动服务'),
        ),
        if (busy)
          const PluginCardAction('启动中…', Icons.hourglass_top, _noop, busy: true)
        else
          PluginCardAction(
            isUp ? '停止服务' : '启动服务',
            isUp ? Icons.stop : Icons.play_arrow,
            () => _binaryRunToggle(context, info),
            warn: isUp,
          ),
      ],
      uninstall: PluginCardAction(
        '卸载',
        Icons.delete_outline,
        () => _binaryUninstall(context, info),
        danger: true,
      ),
    );
  }

  /// 运行时插件卡（nodejs/php 形态，SERVICES-DESIGN §1.2/§五）：插件卡
  /// 仅保留服务承载概况 + 查看服务 + 卸载，配置/日志/启停收归「服务」Tab
  Widget _runtimeCard(
    BuildContext context,
    ColorScheme cs,
    BinaryPluginInfo info,
  ) {
    final refs = ServiceManager.all
        .where((c) => c.pluginRefs.contains(info.name))
        .toList();
    final running = refs
        .where(
          (c) => switch (ServiceManager.statusOf(c.id)) {
            BinaryPluginStatus.running || BinaryPluginStatus.unhealthy => true,
            _ => false,
          },
        )
        .length;
    return PluginCard(
      icon: Icons.memory,
      title: '${info.displayTitle} 插件',
      enabled: Pref.binaryPluginEnabled(info.name),
      onToggle: (v) {
        Pref.setBinaryPluginEnabled(info.name, v);
        setState(() {});
      },
      statusLine: _pluginStatusLine('应用内目录', info.version),
      hints: [
        PluginCardHint(
          refs.isEmpty
              ? '服务承载：暂无引用服务（在「服务」页添加）'
              : '服务承载：${refs.length} 个服务（$running 运行中）',
          highlight: running > 0,
        ),
        ..._marketHints(info.name, localVersion: info.version),
      ],
      description: () {
        final d = info.desc.isEmpty
            ? '${info.displayTitle} 运行时'
            : info.desc.endsWith('。') || info.desc.endsWith('.')
            ? info.desc
            : '${info.desc}。';
        return '$d本身不启动服务，作为运行时供「服务」页引用：'
            '可同时拉起多个服务实例。';
      }(),
      specialActions: [
        PluginCardAction(
          '查看服务',
          Icons.dns_outlined,
          () => _tabController.animateTo(1),
        ),
        // Python 运行时专属：pip 依赖管理（py_runtime.dart；其他运行时无此
        // 通道）。双形态互认：Android python 卡 / PC python-win 卡同时命中
        if (BinaryPluginInfo.matchesRuntimeRole(info.name, PyRuntime.pluginName))
          PluginCardAction(
            '依赖管理',
            Icons.extension_outlined,
            () => showPyDepsSheet(context),
          ),
      ],
      uninstall: PluginCardAction(
        '卸载',
        Icons.delete_outline,
        () => _runtimeUninstall(context, info, refs),
        danger: true,
      ),
    );
  }

  /// 运行时插件卸载：仍有引用服务时二次确认列出受影响项（删除运行时
  /// 插件不删服务配置，服务变为「插件缺失」不可启动态）
  Future<void> _runtimeUninstall(
    BuildContext context,
    BinaryPluginInfo info,
    List<ServiceConfig> refs,
  ) async {
    final ok = await confirmAction(
      context,
      content: refs.isEmpty
          ? '卸载将删除应用内目录的全部 ${info.name} 插件文件，确定继续？'
          : '卸载将删除应用内目录的全部 ${info.name} 插件文件。\n'
                '以下服务将变为「插件缺失」不可启动（配置保留）：\n'
                '${refs.map((c) => '· ${c.name}').join('\n')}\n确定继续？',
      confirmText: '卸载',
    );
    if (!ok) return;
    await PluginCenter.uninstall(plugin: info.name);
    BinaryPluginManager.invalidateScan();
    SmartDialog.showToast('已卸载');
    await _query(refresh: true);
  }

  static void _noop() {}

  /// 卡片开关 = 长期可用性：关 = 停用 + 立即 stop 运行中进程 + autoStart 跳过；
  /// 开 = 恢复可用但不自动拉起（与「停止服务」按钮正交）
  Future<void> _binaryToggle(BinaryPluginInfo info, bool v) async {
    Pref.setBinaryPluginEnabled(info.name, v);
    setState(() {});
    if (!v) {
      try {
        await BinaryPluginManager.stop(info.name);
      } catch (_) {}
      SmartDialog.showToast('已停用，运行中的服务已停止');
    } else {
      SmartDialog.showToast('已启用（点「启动服务」运行，或开启自动运行）');
    }
  }

  /// 编辑配置：保存后运行中提示「下次启动生效」+ 可选立即重启
  Future<void> _binaryEditConfig(
    BuildContext context,
    BinaryPluginInfo info,
  ) async {
    final saved = await showBinaryConfigSheet(context, info);
    if (!saved || !context.mounted || !mounted) return;
    await maybePromptRestart(context, info.name);
    if (mounted) setState(() {});
  }

  /// 启动·停止服务（文案随状态切换，见 _binaryCard）
  Future<void> _binaryRunToggle(
    BuildContext context,
    BinaryPluginInfo info,
  ) async {
    final status = BinaryPluginManager.statusOf(info.name);
    try {
      if (status == BinaryPluginStatus.running ||
          status == BinaryPluginStatus.unhealthy) {
        await BinaryPluginManager.stop(info.name);
        SmartDialog.showToast('服务已停止');
      } else if (status != BinaryPluginStatus.starting) {
        SmartDialog.showLoading(msg: '正在启动服务…');
        await BinaryPluginManager.start(info.name);
        SmartDialog.dismiss(status: SmartStatus.loading);
        final st = BinaryPluginManager.statusOf(info.name);
        SmartDialog.showToast(
          st == BinaryPluginStatus.running ? '服务已启动' : '服务无响应（探活超时）',
        );
      }
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('$e');
    }
    if (mounted) setState(() {});
  }

  /// 卸载：先停进程再删目录（含 config.json，文案注明）
  Future<void> _binaryUninstall(
    BuildContext context,
    BinaryPluginInfo info,
  ) async {
    final ok = await confirmAction(
      context,
      content:
          '卸载将删除应用内目录的全部 ${info.name} 插件文件（含运行配置 config.json），'
          '运行中的服务会先停止，确定继续？',
      confirmText: '卸载',
    );
    if (!ok) return;
    try {
      await BinaryPluginManager.stop(info.name);
    } catch (_) {}
    await PluginCenter.uninstall(plugin: info.name);
    BinaryPluginManager.invalidateScan();
    SmartDialog.showToast('已卸载');
    await _query(refresh: true);
  }

  /// QJS 爬虫引擎卡片（统一模板）
  Widget _qjsCard(BuildContext context, ColorScheme cs) {
    final info = _qjsInfo;
    // 来源判定（probe 后缓存就绪，同步读）：市场插件 qjs-win（PC 拆包 §5.2，
    // release 正式分发形态，优先级最高）> 应用内目录（files 导入/固化）>
    // 内置组件（桌面 debug 开发态 exe 同目录 dll）> 已安装应用（Android APK）
    final m = QjsPluginManager.instance;
    final market = m.isMarketInstalled;
    final filesOnly = !market && m.isFilesLibInstalled;
    final builtin = !market && !filesOnly && m.isBundledInstalled;
    final none = !market && !filesOnly && !builtin && info == null;
    final source = market
        ? '市场插件'
        : filesOnly
        ? '应用内目录'
        : builtin
        ? '内置组件'
        : '已安装应用';
    final pluginVer = market
        ? (m.marketVersion ?? '')
        : filesOnly
        ? (_qjsFilesMeta.pluginVersion.isEmpty
              ? ''
              : _qjsFilesMeta.pluginVersion)
        : (info?['pluginVersion']?.toString() ?? '');
    final compVer = market
        ? ''
        : filesOnly
        ? _qjsFilesMeta.componentVersion
        : (info?['componentVersion']?.toString() ?? '');
    // 并存识别：应用内已固化 + APK 仍安装 → 提示固化更新/收尾卸载
    final coexistHint = _coexistHint(
      _qjsFilesInstalled,
      info,
      _qjsFilesMeta.pluginVersion,
    ).$1;
    return PluginCard(
      icon: Icons.javascript,
      title: 'QJS 爬虫引擎插件',
      enabled: Pref.qjsPluginEnabled,
      onToggle: (v) {
        Pref.qjsPluginEnabled = v;
        setState(() {});
        SmartDialog.showToast(v ? '已启用，重新进入 qjs 源生效' : '已停用，qjs 源调用将被拒绝');
      },
      statusLine: market
          ? '市场插件 · qjs-win${pluginVer.isEmpty ? '' : ' v$pluginVer'}'
          : builtin
          ? '内置组件 · quickjs_bridge.dll（开发态随构建分发）'
          : none
          ? '未安装 · dr2/dr3 源不可用'
          : _pluginStatusLine(source, pluginVer, 'QuickJS', compVer),
      hints: [
        if (LocalGateway.instance.running)
          PluginCardHint(
            '本地网关已启动（端口 ${LocalGateway.instance.port}）',
            highlight: true,
          ),
        if (none && Platform.isWindows)
          const PluginCardHint('请到「市场」页安装 qjs-win 插件（源引擎 dll）',
              highlight: true),
        if (coexistHint != null) PluginCardHint(coexistHint),
        // 平台映射（PC 拆包 §5.1）：Windows 对 qjs-win 条目，Android 对 qjs
        ..._marketHints(
          Platform.isWindows ? 'qjs-win' : 'qjs',
          localVersion: pluginVer,
        ),
      ],
      description: none
          ? '驱动 drpy2 / drpy3 / cat 三类 JS 源。当前版本引擎 dll 不随安装包'
              '分发——请到「插件中心 - 市场」安装 qjs-win 插件后使用；'
              '如需自定义 dll，也可将文件放入「应用内目录 / plugins / qjs /」。'
          : builtin
          ? '驱动 drpy2 / drpy3 / cat 三类 JS 源。开发态 dll 随构建分发；'
              'release 形态请安装市场插件 qjs-win，或放入'
              '「应用内目录 / plugins / qjs /」覆盖。'
          : '提供本地 JS 爬虫源执行引擎（TVBox/drpy2 源）：接口配置 '
              'type=3 的 .js 源与 sdcard spider/js 本地源自动进入点播源列表；'
              '播放代理经本地网关（动态端口）由源内 proxy 函数处理。',
      specialActions: [
        // 引擎并发配置（2026-10-14 用户需求，与 py 卡同款入口）
        PluginCardAction(
          '引擎并发：${Pref.qjsEngineConcurrencyRaw <= 0 ? '串行' : Pref.qjsEngineConcurrencyRaw}',
          Icons.speed,
          () => _showEngineConcurrency(context, isPy: false),
        ),
      ],
      solidify: info == null
          ? null
          : PluginCardAction(
              '固化 APK 组件到应用内并卸载 APK',
              Icons.move_to_inbox,
              () => _convertQjsToFiles(context),
              busy: _converting,
            ),
      // 内置组件随应用分发不可卸：不渲染卸载按钮（能力边界诚实表达）。
      // Windows 未装态（无市场插件/无 APK）同样无可卸载体——不渲染，
      // 引导态卡片只留「去市场安装」hint
      uninstall: builtin
          ? null
          : market && info == null
          ? PluginCardAction(
              '卸载（删除市场插件 qjs-win）',
              Icons.delete_outline,
              () => _uninstallQjsWin(context),
              danger: true,
            )
          : (!Platform.isWindows || info != null)
              ? PluginCardAction(
                  '卸载',
                  Icons.delete_outline,
                  () => _uninstallQjs(context),
                  danger: true,
                )
              : null,
    );
  }

  /// 卸载市场插件 qjs-win（PC 拆包 §5.1）。dll 被本进程加载时走两段式
  /// （改名挪出探测路径，下次探测清理残留）——卸载结果有 toast 反馈，
  /// 不再静默失败（2026-10-10 用户实锤「点了没反应」）
  Future<void> _uninstallQjsWin(BuildContext context) async {
    final ok = await confirmAction(
      context,
      content: '卸载将删除 qjs-win 插件目录（quickjs_bridge.dll），'
          '卸载后 dr2/dr3 源不可用，确定继续？',
      confirmText: '卸载',
    );
    if (!ok) return;
    final err = await QjsPluginManager.instance.uninstallWin();
    if (!mounted) return;
    if (err != null) {
      SmartDialog.showToast(err);
      return;
    }
    await QjsPluginManager.instance.invalidateInfo();
    BinaryPluginManager.invalidateScan();
    SmartDialog.showToast('已卸载');
    await _query(refresh: true);
  }

  /// py 源「写入守卫」开关（批次 #4 语义反转后：插件默认 audit——写删只记
  /// 日志放行，源可用性优先；开关=是否彻底关闭守卫）。开 = fs_guard off
  /// （全放行不记日志）；关 = audit（默认）。无授权引导：零存储权限铁律
  /// 下守卫是唯一写删约束面，sdcard 公共区由 OS uid 级阻断恒不可写。
  Future<void> _togglePyWriteGrant() async {
    final v = !Pref.pyWriteGrant;
    Pref.pyWriteGrant = v;
    setState(() {});
    await PyPluginManager.applyFsGuardMode();
    SmartDialog.showToast(
      v ? 'py 守卫已全关（off）：写删不再记录日志' : 'py 守卫已恢复审计（audit）：写删记录日志但放行',
    );
  }

  /// 拉起插件「所有文件访问」授权页（文件浏览器式本地源需要插件进程持
  /// 读权限，py 1.1.3+ 才声明 MANAGE_EXTERNAL_STORAGE——旧版插件系统页
  /// 开关呈灰色不可点，先提示走市场更新）
  Future<void> _openPyAllFilesAccess() async {
    final parts = (PyPluginManager.pluginVersion ?? '')
        .split('.')
        .map((e) => int.tryParse(e) ?? 0)
        .toList();
    final ok =
        parts.length >= 3 &&
        (parts[0] > 1 ||
            (parts[0] == 1 && parts[1] > 1) ||
            (parts[0] == 1 && parts[1] == 1 && parts[2] >= 3));
    if (!ok) {
      SmartDialog.showToast('需先在市场更新 py 插件到 1.1.3 以上');
      return;
    }
    await PyPluginManager.openPluginAllFilesAccess();
    SmartDialog.showToast('请为「DsPlayer Python 引擎」开启所有文件访问');
  }

  /// py 插件「抗杀保活」开关：开 = 绑定去 BIND_NOT_FOREGROUND 换 BIND_IMPORTANT
  /// （进程重要性≥宿主前台，激进 ROM 不冻杀）；关 = 后台压权默认档。
  /// 切换后立即重绑生效；低端机若感觉滑动掉帧应关回（py 重活由插件侧
  /// Binder 线程 background 优先级让路 UI，但进程调度类仍进前台组）。
  Future<void> _togglePyKeepAlive() async {
    final v = !Pref.pyKeepAlive;
    Pref.pyKeepAlive = v;
    setState(() {});
    await PyPluginManager.applyKeepAlive();
    SmartDialog.showToast(
      v ? '抗杀保活已开启：py 进程优先级随宿主，激进 ROM 不再冻杀' : '抗杀保活已关闭：py 进程回后台压权（UI 优先）',
    );
  }

  /// py 引擎运行态（卡片状态行，_query/init/resume 时刷新）：绑定态 + 会话内
  /// 被清理次数。未绑定是常态（懒绑定，首次使用 py 源才拉起），文案避免吓用户。
  String _pyEngineState() {
    if (PyPluginManager.isBound) {
      return PyPluginManager.notBoundStrikes > 0
          ? ' · 引擎运行中（本会话被系统清理 ${PyPluginManager.notBoundStrikes} 次）'
          : ' · 引擎运行中';
    }
    return ' · 引擎未运行（首次使用 py 源时自动拉起）';
  }

  /// Python 爬虫引擎卡片（统一模板）
  /// 引擎源并发配置（2026-10-14 用户需求）：py/qjs 插件卡操作列共用。
  /// 滑块 0-32（0 视为 1 串行），默认 8——确定落盘，作用于聚合搜索并发、
  /// 源检测引擎桶并发（qjs 另含引擎池容量）
  Future<void> _showEngineConcurrency(BuildContext context,
      {required bool isPy}) async {
    final title = isPy ? 'py 引擎源并发' : 'qjs 引擎源并发';
    var v = isPy ? Pref.pyEngineConcurrencyRaw : Pref.qjsEngineConcurrencyRaw;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                v <= 0 ? '当前：串行（0 视为 1）' : '当前：$v 路',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              Slider(
                value: v.clamp(0, 32).toDouble(),
                max: 32,
                divisions: 32,
                label: v <= 0 ? '串行' : '$v',
                onChanged: (nv) => setDlg(() => v = nv.round()),
              ),
              const SizedBox(height: 4),
              Text(
                '作用于：聚合搜索并发 + 源检测引擎桶并发'
                '${isPy ? '' : ' + 引擎池常驻容量'}。'
                '\n参考：默认 8（qjs 真机压测 8/16 路存活，32 触崩溃边界）',
                style: TextStyle(
                    fontSize: 11.5, color: Theme.of(ctx).colorScheme.outline),
              ),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确定')),
          ],
        ),
      ),
    );
    if (ok != true) return;
    if (isPy) {
      Pref.pyEngineConcurrency = v;
    } else {
      Pref.qjsEngineConcurrency = v;
    }
    setState(() {});
    SmartDialog.showToast(
        '$title：${v <= 0 ? '串行' : '$v 路'}（下次搜索/检测生效）');
  }

  Widget _pyCard(BuildContext context, ColorScheme cs) {
    return PluginCard(
      icon: Icons.terminal,
      title: 'Python 爬虫引擎插件',
      enabled: Pref.pyPluginEnabled,
      onToggle: (v) {
        Pref.pyPluginEnabled = v;
        setState(() {});
        SmartDialog.showToast(v ? '已启用，重新进入 py 源生效' : '已停用，py 源入口将不可用');
      },
      statusLine:
          '来源：已安装应用 · 插件版本 '
          '${PyPluginManager.pluginVersion ?? '1.0.0'}'
          ' · Python ${PyPluginManager.componentVersion ?? ''}'
          '${_pyEngineState()}',
      hints: [
        if (!_pyStorageGranted)
          const PluginCardHint('未授权文件访问（本地源需要）', error: true),
        if (_isXiaomi && _pyInstalled && !Pref.pyKeepAlive)
          const PluginCardHint(
            '澎湃OS/MIUI 严格管控独立插件进程，建议开启下方「抗杀保活」',
            highlight: true,
          ),
        ..._marketHints(
          'py',
          localVersion: PyPluginManager.pluginVersion ?? '',
        ),
      ],
      description:
          '提供本地 Python 爬虫源执行引擎：接口配置 type=3 的 .py 源'
          '自动进入点播源列表（首次使用自动缓存），并支持 sdcard 本地 .py 源文件。',
      specialActions: [
        // 左侧为插件专属按钮（授权/管理），卸载固定右下角
        PluginCardAction(
          '引擎并发：${Pref.pyEngineConcurrencyRaw <= 0 ? '串行' : Pref.pyEngineConcurrencyRaw}',
          Icons.speed,
          () => _showEngineConcurrency(context, isPy: true),
        ),
        if (!_pyStorageGranted)
          PluginCardAction('授权文件访问', Icons.folder_open, _ensurePyStorage),
        if (_pyInstalled)
          PluginCardAction('自启动设置', Icons.settings_applications, () async {
            await PyPluginManager.openAppDetailsSettings();
            SmartDialog.showToast('请在系统页开启「自启动」');
          }),
        if (_pyInstalled)
          PluginCardAction(
            Pref.pyWriteGrant ? 'py 写入守卫：关闭' : 'py 写入守卫：审计',
            Pref.pyWriteGrant ? Icons.lock_open : Icons.receipt_long,
            _togglePyWriteGrant,
            warn: Pref.pyWriteGrant,
          ),
        if (_pyInstalled)
          PluginCardAction(
            Pref.pyKeepAlive ? '抗杀保活：开' : '抗杀保活：关',
            Pref.pyKeepAlive ? Icons.shield : Icons.shield_moon,
            _togglePyKeepAlive,
            warn: Pref.pyKeepAlive,
          ),
        if (_pyInstalled)
          PluginCardAction(
            '所有文件权限',
            Icons.folder_special,
            _openPyAllFilesAccess,
          ),
        PluginCardAction(
          'py 源管理',
          Icons.manage_search,
          () => Get.toNamed(Routes.pySources),
        ),
      ],
      uninstall: PluginCardAction(
        '卸载',
        Icons.delete_outline,
        () => _uninstallPyApk(context),
        danger: true,
      ),
    );
  }

  /// MPV 播放内核卡片（统一模板）
  Widget _pluginCard(BuildContext context) {
    final enabled = Pref.pluginMpvEnabled;
    // 版本双概念：插件版本（包迭代）+ mpv 内核版本（兼容性矩阵）
    final source = _filesInstalled ? '应用内目录' : '已安装应用';
    final pluginVer = _filesInstalled
        ? (_filesMeta.pluginVersion.isEmpty ? '' : _filesMeta.pluginVersion)
        : _mpvApkPluginVersion;
    final kernelVer = _filesInstalled
        ? _filesMeta.componentVersion
        : (_apkInfo?['componentVersion']?.toString() ?? '');
    final versionLine = _pluginStatusLine(
      source,
      pluginVer,
      'mpv 内核',
      kernelVer,
    );

    // 并存识别（用户定稿）：应用内已固化 + APK 仍安装 → 提示固化更新/收尾卸载
    final coexist = _filesInstalled && _apkInfo != null;
    final (coexistHint, apkVsFiles) = _coexistHint(
      _filesInstalled,
      _apkInfo,
      _filesMeta.pluginVersion,
    );
    return PluginCard(
      icon: Icons.extension,
      title: 'MPV 播放内核插件',
      enabled: enabled,
      onToggle: _toggleEnabled,
      statusLine: versionLine,
      hints: [
        if (coexistHint != null)
          PluginCardHint(
            coexistHint,
            highlight: apkVsFiles != null && apkVsFiles > 0,
          ),
        ..._marketHints('mpv', localVersion: pluginVer),
      ],
      description:
          '提供全功能 MPV 内核：超分 shader、截图、广协议支持。'
          '停用后在「我的 → 设置 → 播放器内核」选择 MPV 将回退 ExoPlayer。',
      // 固化：APK 来源的组件复制到应用内并跳转卸载 APK（免占桌面图标）。
      // 并存场景同样提供——用 APK 固化更新应用内后自动弹卸载
      solidify: _apkInfo == null
          ? null
          : PluginCardAction(
              coexist
                  ? (apkVsFiles != null && apkVsFiles > 0
                        ? '有更新：固化 APK 组件到应用内并卸载 APK'
                        : '固化 APK 组件到应用内并卸载 APK')
                  : '转为应用内插件并卸载插件 APK',
              Icons.move_to_inbox,
              () => _convertToFiles(context),
              busy: _converting,
            ),
      specialActions: [
        // 原位弹内核切换面板（与播放器控制栏同款），选择写 playerKernel——
        // 设置页「播放内核」读同一 key，天然同步
        PluginCardAction(
          '切换内核',
          Icons.swap_horiz,
          () => _showKernelSheetFromCard(context),
        ),
      ],
      uninstall: PluginCardAction(
        '卸载',
        Icons.delete_outline,
        _uninstall,
        danger: true,
      ),
    );
  }
}
