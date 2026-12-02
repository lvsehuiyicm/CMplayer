import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/py_runtime.dart';
import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:ds_player/services/plugin_market/market_manager.dart'
    show MarketManager;
import 'package:ds_player/services/py_plugin/py_worker_client.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'dart:convert' show utf8;
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path_provider/path_provider.dart';

/// 插件包元数据（2026-09-09 防呆设计）：插件 APK/zip 内的 plugin.json——
/// 后续所有插件统一携带，标记安装方式。无元数据的旧包视为「可导入」
/// （向后兼容 MPV 历史包）。
///
/// 版本双概念（用户定稿）：
/// - [pluginVersion]：插件包自身迭代版本（工程/结构变化时递增）
/// - [componentVersion]：插件承载的底层组件版本（mpv 内核 1.2.5 /
///   Python 3.12.12）——兼容性矩阵以此为准
class PluginMeta {
  final String name;
  final String version;
  final String kind;

  /// 'import'=支持插件管理导入（默认）；'apk'=仅 APK 直装（如 Python 引擎，
  /// 运行时组件必须以 APK 形态安装，无法解包使用）
  final String installMode;

  /// 底层组件标识：'mpv' / 'python'（空 = 旧元数据未声明）
  final String component;

  /// 底层组件版本（mpv=1.2.5 / python=3.12.12）
  final String componentVersion;

  /// 包内 abis 声明（MARKET-ABI-ADAPT-DESIGN §五，可选）：新包声明自身架构
  /// （如 32 位补位包 `["armeabi-v7a"]`）；**空 = 未声明/不限**（旧包向后
  /// 兼容不校验）。安装期由 installFromFile 与宿主进程 ABI 终判。
  final List<String> abis;

  /// 原始 JSON（binary 路由需透传原样落盘，PluginMeta 字段是有损投影）
  final String? raw;

  const PluginMeta({
    this.name = '',
    this.version = '',
    this.kind = '',
    this.installMode = 'import',
    this.component = '',
    this.componentVersion = '',
    this.abis = const [],
    this.raw,
  });

  /// 插件版本（[version] 的语义化别名，与 componentVersion 对仗）
  String get pluginVersion => version;

  /// aichat 配置注入模板兼容版本（docs/agent/AICHAT-REMOTE-DESIGN.md §六.6）：
  /// 1 = NextChat v2.12.4 键位（localStorage access-control persist）。
  /// **缺省 = 1**——存量 1.0.0 包未声明该字段，全部是 v2.12.4 产物，
  /// 降级判定只对「声明了更高版本」的包生效（老本体遇新包不静默错配，
  /// 新本体向下兼容旧包）。
  int get injectCompat {
    final v = JsonUtils.parseMap(raw ?? '')?['injectCompat'];
    return int.tryParse(v?.toString() ?? '') ?? 1;
  }

  /// 二进制插件（docs/plugin/BINARY-PLUGIN-DESIGN.md）：installFromFile
  /// 的最高优先级路由标识。runtime=="binary"（单服务）与
  /// "binary-runtime"（运行时插件，docs/plugin/SERVICES-DESIGN.md §1.2）
  /// 同走 binary 导入通道（runtime 包整包解压见 installFromEntries）；
  /// "native-lib"（PC 拆包 §三，宿主进程内 dlopen 的 dll 载体）同走
  /// 该通道（落盘布局 bin 目录下文件一致，仅卡片/消费面不同）
  bool get runtimeBinary {
    final v = JsonUtils.parseMap(raw ?? '');
    final r = v?['runtime']?.toString();
    return r == 'binary' || r == 'binary-runtime' || r == 'native-lib';
  }

  static PluginMeta parse(String? raw) {
    if (raw == null || raw.isEmpty) return const PluginMeta();
    final v = JsonUtils.parseMap(raw);
    if (v == null) return const PluginMeta();
    return PluginMeta(
      name: v['name']?.toString() ?? '',
      // version 与 pluginVersion 双写兼容（pluginVersion 优先）
      version: v['pluginVersion']?.toString() ?? v['version']?.toString() ?? '',
      kind: v['kind']?.toString() ?? '',
      installMode: v['installMode']?.toString() ?? 'import',
      component: v['component']?.toString() ?? '',
      componentVersion: v['componentVersion']?.toString() ?? '',
      abis: [
        if (v['abis'] is List) for (final a in v['abis'] as List) a.toString(),
      ],
      raw: raw,
    );
  }
}

/// 导入包种类（inspectImport 路由判定，UI 按此分流到对应安装通道；
/// 覆盖市场全部可直装类型，整合包 APK 除外——它是安装器壳不经导入）
enum PluginImportKind {
  binary, // binary/binary-runtime 组件包 → BinaryPluginManager（运行中需先停）
  agentUi, // agent-ui 资源包 → www 解压 agent_ui/
  soPack, // so 载体组件包（mpv/qjs/fjs）→ files 落盘
  sourcePack, // 源码包（source.json / 裸 dr2|dr3|hipy|js）→ 解压 spider/
  livePack, // 电视源包（裸 JSON lives）→ liveProfiles + 启用
  serverPack, // 服务包（zip + 根部 server.json）→ server/node + 服务配置
  apkOnly, // APK 直装型（installMode=apk / libpython 裸特征）→ 系统安装器
  bundlePack, // 插件整合包（assets/plugins/*.apk 特征）→ 拒绝导入
}

/// inspectImport 预检结果：导入包身份（kind 决定 UI 的安装通道分流）。
/// [windowsDll] = 包内含 PC 端 dll 组件条目（§4.1-4，桌面 soPack 放行的
/// 判据——非 dll 的 so 组件包桌面无用提示「仅移动端」）
typedef PluginImportInspect = ({
  PluginMeta meta,
  PluginImportKind kind,
  String? soTarget,
  bool windowsDll,
});

/// 插件中心：把 .apk/.zip 内的 arm64 so 解包到应用私有 files 目录，
/// 利用 targetSdk=28 的 data 目录 dlopen 能力实现免 APK 安装（docs/plugin/PLUGIN-CENTER-DESIGN.md）。
///
/// 多插件目录（2026-09-10，插件标准 PLUGIN-DESIGN §八）：每个插件独立子目录
/// （`plugins/<plugin>/`），消费方（KernelPluginManager/QjsPluginManager）探测
/// 路径与本处落盘路径必须一致——mpv 落 `plugins/mpv`（历史默认），qjs 落
/// `plugins/qjs`（QjsPluginManager._probe 同路径）。所有方法带 `plugin` 参数，
/// 缺省 'mpv' 保证既有调用点零改动。
abstract final class PluginCenter {
  // 目录名常量统一收敛到 PluginDescriptor 身份表（本处保留旧名作缺省参数）
  // Stage 5b：MPV 已内置，'mpv' 仅是 files 安装通道的历史缺省目录名
  static const pluginDirName = 'mpv';

  /// agent-ui 资源型插件落盘子目录（Stage 5a 已删 AgentUiPluginDescriptor，
  /// 目录名改为字面量保留：导入/识别链路仍按 agent-ui 分流落盘，
  /// 消费方（AgentUiManager/网关）已随 agent 插件一并删除）。
  /// 插件包内 assets/www/**（或裸 zip www/**）解压到 plugins/agent_ui/。
  static const agentUiDirName = 'agent_ui';

  /// so 文件名特征 → 插件目录名（installFromFile 自动路由用）。
  /// 新增 so 载体插件时在此登记特征（目录名与对应 Descriptor.filesDir 同源）。
  /// Stage 5b：QJS 已内置，'qjs' 仅是 files 显式换 so 调试通道的目录名
  static const _soDirRoutes = <String, String>{
    'quickjs': 'qjs',
  };

  /// 本地源扫描目录名（sdcard/dsplayer/spider/ 下，与各 SourceStore 对齐）：
  /// 源码包身份判定（无 manifest 的裸包按顶层目录全属此集合识别）。
  /// catLib 例外：assets:// 引擎库包（非源，落 dsplayer/catLib/ 不进扫描
  /// 树，见 QjsPluginManager.assetLibDirs）——包带 source.json manifest 走
  /// 显式声明路径，此处仅供裸包身份判定兜底。
  static const _sourcePackDirs = {'dr2', 'dr3', 'hipy', 'js', 'catLib'};

  static Future<Directory> filesPluginDir({String plugin = pluginDirName}) async {
    final base = await getApplicationSupportDirectory();
    return Directory('${base.path}/plugins/$plugin');
  }

  /// files 目录是否已安装插件（对应插件的标志性 so 存在即视为完整）
  static Future<bool> detectFilesInstall(
      {String plugin = pluginDirName, String libName = 'libmpv.so'}) async {
    final dir = await filesPluginDir(plugin: plugin);
    return File('${dir.path}/$libName').existsSync();
  }

  /// agent-ui files 目录是否已安装（标志性 index.html 存在即视为完整）
  static Future<bool> detectAgentUiInstall() async {
    final dir = await filesPluginDir(plugin: agentUiDirName);
    return File('${dir.path}/index.html').existsSync();
  }

  /// Android ABI 目录词表（soEntryOf 识别与 32 位补位包/包内 abis 校验共用）
  static const Set<String> abiDirs = {
    'arm64-v8a',
    'armeabi-v7a',
    'armeabi',
    'x86',
    'x86_64',
    'mips',
    'mips64',
  };

  /// 包内 so 条目解析（任意 ABI 形态归一）：`lib/[abi]/x.so` 与 `[abi]/x.so`
  /// 两种布局都识别。返回 (abi, 文件名)；非 so 目录布局返回 null。
  /// 消费两处：installFromFile 按宿主进程 ABI 过滤提取（MARKET-ABI-ADAPT-
  /// DESIGN §五）；inspectImport 只判「是 so 载体包」（与宿主架构无关）。
  static (String abi, String name)? soEntryOf(String entryName) {
    final parts = entryName.replaceAll('\\', '/').split('/');
    if (parts.length < 2) return null;
    final file = parts.last;
    if (!file.toLowerCase().endsWith('.so')) return null;
    var abi = parts[parts.length - 2];
    if (abi == 'lib' && parts.length >= 3) {
      abi = parts[parts.length - 3];
    }
    if (!abiDirs.contains(abi)) return null;
    return (abi, file);
  }

  /// 导入 .apk/.zip：提取**宿主进程 ABI** 目录下的 so 落入 files 插件目录
  /// （MARKET-ABI-ADAPT-DESIGN §五：32 位壳提 lib/armeabi-v7a/…、64 位壳提
  /// lib/arm64-v8a/…；包内没有宿主 ABI 的 so 即拒绝——架构不匹配的包装不进）。
  /// apk 布局 lib/[abi]/*.so；zip 布局 lib/[abi]/ 或 [abi]/ 均可；
  /// 可选 plugin.json 提供元数据（name/version/kind/installMode/abis）。
  /// 返回 (安装的 so 数, 版本号, 包名)。name 仅 binary 包非空（包内
  /// plugin.json 的 name = 落盘目录名，市场安装记录消费）；其余包 ''。
  /// 包内无 so 或插件标记为仅 APK 直装时抛 FormatException。
  /// kind=agent-ui 的资源型包走 [_installAgentUiEntries]（解压 www/** 落盘）。
  /// plugin.json runtime=="binary" 走二进制插件通道（最高优先级，
  /// docs/plugin/BINARY-PLUGIN-DESIGN.md §3.1）。
  static Future<({int installed, String version, String name})> installFromFile(
    String path,
  ) async {
    final bytes = await File(path).readAsBytes();
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      throw const FormatException('文件不是有效的 zip/apk 包');
    }
    String? metaRaw;
    final soEntries = <String, List<int>>{};
    // agent-ui 资源条目：assets/www/** 或 www/** → 剥前缀的相对路径
    final wwwEntries = <String, List<int>>{};
    // 全量条目（binary 路由按需取 bin/**；与已加载的整包同内存量级）
    final allEntries = <String, List<int>>{};
    // so 提取目录 = 宿主进程 ABI（桌面回退 arm64，与历史行为一致）
    final hostAbi = DeviceAbis.processAbi() ?? 'arm64-v8a';
    for (final f in archive) {
      if (!f.isFile) continue;
      final name = f.name;
      final content = f.content as List<int>;
      allEntries[name] = content;
      if (name.endsWith('plugin.json')) {
        try {
          metaRaw = utf8.decode(content);
        } catch (_) {}
        continue;
      }
      final wwwRel = _agentUiRelPath(name);
      if (wwwRel != null) {
        wwwEntries[wwwRel] = content;
        continue;
      }
      if (!name.endsWith('.so') && !_isWindowsDllEntry(name)) continue;
      final so = soEntryOf(name);
      if (so != null && so.$1 == hostAbi) {
        soEntries[so.$2] = content;
      } else if (_isWindowsDllEntry(name)) {
        // PC 端 dll 组件包（PC-PLUGIN-DESIGN §4.1-4）：包根或 win32/、
        // x86_64/ 目录下的 *.dll，落盘路由与 so 同链（routeSoTarget 按
        // 文件名特征分流 plugins/qjs）。仅桌面识别——Android 导 dll 包
        // 维持「未找到 so」拒绝
        soEntries[name.replaceAll('\\', '/').split('/').last] = content;
      }
    }
    // —— 防呆（2026-09-09）：按元数据与内容特征拦截不可导入的插件 ——
    final meta = PluginMeta.parse(metaRaw);
    // binary 最高优先级：先于 so 特征/agent 路由判定（设计 §3.1），
    // 校验（包名/平台二进制/穿越/魔数）在 BinaryPluginManager.validatePackage
    if (meta.runtimeBinary) {
      // python 运行时：装前停常驻 worker——运行中的 python.exe 映像锁住
      // bin/，覆盖安装清旧产物删除必拒（errno 5，用户实锤）；停了再装，
      // 装完由下次 py 源调用 ensureStarted 自动拉起新包 worker（更新即时
      // 生效）。未运行则 no-op
      final isPyRuntime =
          BinaryPluginInfo.matchesRuntimeRole(meta.name, PyRuntime.pluginName);
      if (isPyRuntime) await PyWorkerClient.restart();
      final r = await BinaryPluginManager.installFromEntries(
        allEntries,
        metaRaw: metaRaw!,
      );
      return (installed: r.installed, version: r.version, name: meta.name);
    }
    if (meta.installMode == 'apk') {
      throw FormatException(
        '「${meta.name.isEmpty ? '该插件' : meta.name}」仅支持 APK 直接安装'
        '（内含运行时组件，无法以导入方式使用），请从发布页下载后直接安装 APK',
      );
    }
    // 兜底特征：无元数据的包若携带 Python 运行时 so，同样拒绝（防误导入
    // Python 引擎 APK 污染 MPV 组件目录）。按**全量条目名**检测——跨架构
    // 时（32 位壳导 64 位 py 包）宿主 ABI 的 so 提取为空，不能依赖 soEntries
    if (metaRaw == null &&
        allEntries.keys.any((n) => n
            .replaceAll('\\', '/')
            .split('/')
            .last
            .toLowerCase()
            .startsWith('libpython'))) {
      throw const FormatException(
        '检测到 Python 运行时组件：该插件仅支持 APK 直接安装，不支持导入',
      );
    }
    // kind=agent-ui 资源型插件：解压 www/** 落 agent_ui 目录（无 so 载体）。
    // 裸产物 zip（www/ 前缀但无 plugin.json，kind 未知）同样按 agent 分流
    // ——zip 结构即身份，无 so 无 meta 的 www 包不可能是 so 载体插件
    if (meta.kind == 'agent-ui' ||
        (metaRaw == null && wwwEntries.isNotEmpty && soEntries.isEmpty)) {
      if (wwwEntries.isEmpty) {
        throw const FormatException('包内未找到 www 静态资源（请确认是 Agent UI 插件包）');
      }
      final r = await _installAgentUiEntries(wwwEntries, meta: metaRaw);
      return (installed: r.installed, version: r.version, name: '');
    }
    // 服务包（根 server.json）：走服务安装链（解压 server/{node,php} +
    // 自动创建服务配置；2026-10-16 补——此前仅 plugins_page 文件选择
    // 通道可达，plugininstall 动作/import 弹层落 so 分支必失败）
    if (allEntries.containsKey('server.json')) {
      await MarketManager.installServerPackageLocal(
        path,
        name: meta.name.isEmpty ? null : meta.name,
      );
      return (installed: 1, version: meta.version, name: meta.name);
    }
    // 包内 abis 声明终判（MARKET-ABI-ADAPT-DESIGN §五，装错包的最后防线）：
    // 新包声明自身架构（如 32 位补位包 ["armeabi-v7a"]）；旧包无字段不校验
    if (meta.abis.isNotEmpty && !meta.abis.contains(hostAbi)) {
      throw FormatException(
        '插件包架构（${meta.abis.join('/')}）与当前设备（$hostAbi）不匹配，已拒绝安装',
      );
    }
    if (soEntries.isEmpty) {
      throw FormatException('包内未找到 $hostAbi 的 .so（插件包架构与当前设备不匹配？）');
    }
    // 按包内 so 特征路由落盘子目录（qjs 包落 plugins/qjs，其余走 mpv 默认；
    // 与各 PluginManager 的探测路径一一对应，防呆：防止 qjs 组件污染 mpv 目录）
    final targetName = routeSoTarget(soEntries.keys) ?? pluginDirName;
    final dir = await filesPluginDir(plugin: targetName);
    dir.createSync(recursive: true);
    soEntries.forEach((name, data) {
      File('${dir.path}/$name').writeAsBytesSync(data);
    });
    // 元数据随组件落盘（files 模式的插件版本/内核版本展示来源）
    if (metaRaw != null) {
      File('${dir.path}/plugin.json').writeAsStringSync(metaRaw, flush: true);
    } else {
      final legacy = File('${dir.path}/plugin.json');
      if (legacy.existsSync()) legacy.deleteSync();
    }
    return (installed: soEntries.length, version: meta.version, name: '');
  }

  /// so 文件名 → 路由插件目录名（installFromFile 与 inspectImport 共用，
  /// 防双写腐化）；无命中返回 null（调用方走 mpv 默认）
  static String? routeSoTarget(Iterable<String> soNames) {
    for (final name in soNames) {
      final lower = name.toLowerCase();
      for (final e in _soDirRoutes.entries) {
        if (lower.contains(e.key)) return e.value;
      }
    }
    return null;
  }

  /// PC 端 dll 组件条目判定（PC-PLUGIN-DESIGN §4.1-4）：`quickjs_bridge.dll`
  /// 形态（FFI 链按此硬编码名加载，非此名无用防呆）且位于包根、`win32/`
  /// 或 `x86_64/` 目录（`\` 归一）。桌面专属识别
  static bool _isWindowsDllEntry(String name) {
    if (!Platform.isWindows) return false;
    if (!name.toLowerCase().endsWith('.dll')) return false;
    final n = name.replaceAll('\\', '/');
    if (!n.toLowerCase().contains('quickjs')) return false;
    if (!n.contains('/')) return true; // 包根裸名
    final top = n.split('/').first;
    return top == 'win32' || top == 'x86_64';
  }

  /// 导入包预检（UI 按种类分流安装通道用，2026-09-28）：只读包身份不落
  /// 盘——路由判定与 installFromFile 同源；非插件包（垃圾字节/空包）返回
  /// null，错误统一由 installFromFile 出口抛。存在性/运行状态由调用方按
  /// 身份查对应管理器，本方法无状态可离线单测。
  static Future<PluginImportInspect?> inspectImport(String path) async {
    final bytes = await File(path).readAsBytes();
    // 电视源包是裸 JSON（非 zip）：lives 数组即身份，先于 zip 解析判定
    try {
      final asJson = JsonUtils.parse(utf8.decode(bytes, allowMalformed: true));
      if (asJson is Map && asJson['lives'] is List) {
        return (
          meta: const PluginMeta(kind: 'live'),
          kind: PluginImportKind.livePack,
          soTarget: null,
          windowsDll: false,
        );
      }
    } catch (_) {}
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      return null;
    }
    String? metaRaw;
    final soNames = <String>[];
    final tops = <String>{};
    var hasWww = false;
    var hasSourceJson = false;
    var hasServerJson = false;
    var hasBundleAssets = false;
    for (final f in archive) {
      if (!f.isFile) continue;
      final name = f.name;
      if (name == 'source.json') {
        hasSourceJson = true; // 源码包 manifest（type=source 本地形态）
      } else if (name == 'server.json') {
        hasServerJson = true; // 服务包 manifest（type=server 本地形态）
      }
      if (name.startsWith('assets/plugins/') && name.endsWith('.apk')) {
        hasBundleAssets = true; // 整合包独有：内嵌单插件 APK 清单
      }
      if (name.endsWith('plugin.json')) {
        try {
          metaRaw = utf8.decode(f.content as List<int>);
        } catch (_) {}
        continue;
      }
      if (_agentUiRelPath(name) != null) {
        hasWww = true;
        continue;
      }
      // so 载体识别不限架构（架构匹配由 installFromFile 的宿主 ABI 提取 +
      // 包内 abis 声明终判，MARKET-ABI-ADAPT-DESIGN §五）
      final so = soEntryOf(name);
      if (so != null) {
        soNames.add(so.$2);
      } else if (_isWindowsDllEntry(name)) {
        // PC 端 dll 组件包与 installFromFile 同源识别（§4.1-4）
        soNames.add(name.replaceAll('\\', '/').split('/').last);
      }
      if (name.contains('/')) tops.add(name.split('/').first);
    }
    // 源码包身份：根部 manifest 或顶层目录全属本地源集合（裸包无 manifest
    // 只能靠后者识别）
    final sourcePackTops =
        tops.isNotEmpty && tops.every(_sourcePackDirs.contains);
    if (metaRaw == null &&
        soNames.isEmpty &&
        !hasWww &&
        !hasSourceJson &&
        !hasServerJson &&
        !hasBundleAssets &&
        !sourcePackTops) {
      return null; // 无任何可识别特征（含空包）= 非插件包
    }
    final meta = PluginMeta.parse(metaRaw);
    // kind 判定链（优先级对齐 installFromFile + 应用类扩展）：
    // 整合包特征最优先（它的 so/assets 都不该被当组件消费），其次 binary，
    // 再应用类 manifest，最后 so 载体/agent
    final isAgentUi =
        meta.kind == 'agent-ui' || (metaRaw == null && hasWww && soNames.isEmpty);
    final PluginImportKind kind;
    if (hasBundleAssets) {
      kind = PluginImportKind.bundlePack;
    } else if (meta.runtimeBinary) {
      kind = PluginImportKind.binary;
    } else if (hasServerJson) {
      kind = PluginImportKind.serverPack;
    } else if (hasSourceJson || sourcePackTops) {
      kind = PluginImportKind.sourcePack;
    } else if (meta.installMode == 'apk' ||
        (metaRaw == null &&
            soNames.any((n) => n.toLowerCase().startsWith('libpython')))) {
      kind = PluginImportKind.apkOnly; // Python 运行时引擎等仅 APK 直装
    } else if (isAgentUi) {
      kind = PluginImportKind.agentUi;
    } else {
      kind = PluginImportKind.soPack;
    }
    return (
      meta: meta,
      kind: kind,
      soTarget: routeSoTarget(soNames),
      windowsDll: soNames.any((n) => n.toLowerCase().endsWith('.dll')),
    );
  }

  /// agent-ui 资源条目归一：`assets/www/x` / `www/x` → 相对路径 `x`；
  /// 其余（so、meta、res/ 等）返回 null。目录条目（以 / 结尾）也返回 null。
  static String? _agentUiRelPath(String name) {
    var n = name.replaceAll('\\', '/');
    if (n.endsWith('/')) return null;
    for (final p in const ['assets/www/', 'www/']) {
      if (n.startsWith(p)) return n.substring(p.length);
    }
    return null;
  }

  /// agent-ui 资源落盘：www 条目写入 plugins/agent_ui/，meta 随包落盘。
  /// 返回 (安装的文件数, 版本号)。
  static Future<({int installed, String version})> _installAgentUiEntries(
    Map<String, List<int>> entries, {
    String? meta,
  }) async {
    final dir = await filesPluginDir(plugin: agentUiDirName);
    dir.createSync(recursive: true);
    for (final e in entries.entries) {
      if (e.key.isEmpty || e.key.endsWith('/') || e.key.contains('..')) continue;
      final f = File('${dir.path}/${e.key}');
      f.parent.createSync(recursive: true);
      f.writeAsBytesSync(e.value, flush: true);
    }
    if (meta != null) {
      File('${dir.path}/plugin.json').writeAsStringSync(meta, flush: true);
    } else {
      final legacy = File('${dir.path}/plugin.json');
      if (legacy.existsSync()) legacy.deleteSync();
    }
    return (installed: entries.length, version: PluginMeta.parse(meta).version);
  }

  /// 已安装 agent 插件 APK 固化（installFromLibDir 的资源版姊妹方法）：
  /// 把已装 APK 的 sourceDir 当 zip 读，解 assets/www/** 落 files——
  /// MPV 走 nativeLibraryDir（so），agent 走 sourceDir（assets），互不影响。
  /// 返回 (安装的文件数, 版本号)；包内无 www 资源抛 FormatException。
  /// [meta] 优先于包内 plugin.json（APK 直装场景元数据由调用方从
  /// PackageManager 组装，与 MPV/QJS 固化链路对齐）。
  static Future<({int installed, String version})> installFromInstalledApk(
    String apkSourceDir, {
    Map<String, String>? meta,
  }) async {
    final bytes = await File(apkSourceDir).readAsBytes();
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      throw const FormatException('插件 APK 读取失败（不是有效的 zip）');
    }
    String? metaRaw;
    final wwwEntries = <String, List<int>>{};
    for (final f in archive) {
      if (!f.isFile) continue;
      if (f.name.endsWith('plugin.json')) {
        try {
          metaRaw = utf8.decode(f.content as List<int>);
        } catch (_) {}
        continue;
      }
      final rel = _agentUiRelPath(f.name);
      if (rel != null) wwwEntries[rel] = f.content as List<int>;
    }
    if (wwwEntries.isEmpty) {
      throw const FormatException('插件 APK 内未找到 www 静态资源');
    }
    final metaJson = (meta != null && meta.isNotEmpty)
        ? JsonUtils.encode(meta)
        : metaRaw;
    return await _installAgentUiEntries(wwwEntries, meta: metaJson);
  }

  /// files 来源插件的元数据（导入/固化时随包落盘的 plugin.json）
  static Future<PluginMeta> filesMeta({String plugin = pluginDirName}) async {
    try {
      final dir = await filesPluginDir(plugin: plugin);
      final f = File('${dir.path}/plugin.json');
      if (!f.existsSync()) return const PluginMeta();
      return PluginMeta.parse(f.readAsStringSync());
    } catch (_) {
      return const PluginMeta();
    }
  }

  /// 语义化版本比较（'1.2.10' vs '1.2.9'）：数字段逐段比较，缺段/非数字按 0。
  /// 返回 -1/0/1（a<b / a==b / a>b）。并存识别的「APK 有更新」判定用。
  static int compareVersions(String a, String b) {
    List<int> segs(String v) =>
        v.split('.').map((s) => int.tryParse(s.trim()) ?? 0).toList();
    final sa = segs(a);
    final sb = segs(b);
    final n = sa.length > sb.length ? sa.length : sb.length;
    for (var i = 0; i < n; i++) {
      final x = i < sa.length ? sa[i] : 0;
      final y = i < sb.length ? sb[i] : 0;
      if (x != y) return x < y ? -1 : 1;
    }
    return 0;
  }

  /// 卸载 files 来源插件（删除整个插件子目录）
  static Future<void> uninstall({String plugin = pluginDirName}) async {
    final dir = await filesPluginDir(plugin: plugin);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }

  /// 一键转换：把已安装插件 APK 的 nativeLibraryDir 下的 so 复制到
  /// files 插件目录（libDir 跨包可读，dlopen 与文件读取同权限源），
  /// 之后即可卸载插件 APK 免占桌面图标。`plugin` 指定落盘子目录
  /// （qjs 固化传 'qjs'，与 QjsPluginManager 探测路径对齐）。
  /// 返回复制的 so 数；目录无 so 抛异常。
  static Future<int> installFromLibDir(String libDir,
      {Map<String, String>? meta, String plugin = pluginDirName}) async {
    final dir = Directory(libDir);
    if (!dir.existsSync()) {
      throw const FormatException('插件 so 目录不存在（插件可能已卸载）');
    }
    final sos = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.so'))
        .toList();
    if (sos.isEmpty) {
      throw const FormatException('插件目录中未找到 so 文件');
    }
    final target = await filesPluginDir(plugin: plugin);
    target.createSync(recursive: true);
    for (final so in sos) {
      so.copySync('${target.path}/${so.uri.pathSegments.last}');
    }
    // 固化时把 APK 元数据（pluginVersion/component/componentVersion）一并
    // 落盘 plugin.json——否则应用内来源无版本可显（真机实锤：转换后卡片
    // 版本行消失）。meta 由调用方从 APK 元数据组装
    if (meta != null && meta.isNotEmpty) {
      File('${target.path}/plugin.json')
          .writeAsStringSync(JsonUtils.encode(meta), flush: true);
    }
    return sos.length;
  }
}
