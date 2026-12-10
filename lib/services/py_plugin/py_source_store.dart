import 'dart:convert' show base64Encode, utf8;
import 'dart:isolate' show Isolate;
import 'dart:typed_data' show BytesBuilder;
import 'dart:io';

import 'package:collection/collection.dart' show ListEquality;
import 'package:crypto/crypto.dart' show sha256;
import 'package:ds_player/http/app_http_client.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/gateway/local_gateway.dart'
    show PyProxySlot;
import 'package:ds_player/services/py_plugin/py_binary_source.dart';
import 'package:ds_player/services/py_plugin/py_file_header.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/recursive_list.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart' show LocalGatewayPort;
import 'package:ds_player/utils/storage.dart';

/// 本地源一次扫描的纯数据产物（可跨 isolate 传输）：
/// path=真实路径（子目录源已解析）、stem=文件名去源后缀、
/// sha=内容哈希、site=[T4Site.toDbMap] 快照、headerTitle=文件头 title
///（名称旧规则迁移判定）。
typedef PyScannedSource = ({
  String path,
  String stem,
  String sha,
  Map<String, dynamic> site,
  String headerTitle,
});

/// py 源存储（docs/plugin/PY-PLUGIN-DESIGN.md §二/§6.4/§6.5；docs/ui/IMPORT-AUTO-ROUTE-DESIGN.md §二）。
///
/// 文件位置语义（严禁混用）：
/// - py-online 缓存：`<appSupport>/py_cache/<sha256>.py`，索引存 site box
///   `pyCacheIndex`（siteKey → sha256/cachedAt/size/url）；清理/更新由管理页驱动
/// - py-local 真源：`/storage/emulated/0/cmplayer/spider/hipy/<name>.py`，直接读，
///   外部改动经 (mtime,size) 指纹检测后 loadSource 新 key 实时生效
///   （原 spider/py 目录已取消：py 源统一归 hipy 目录，2026-09-14 用户拍板，
///   旧目录存量由用户自行迁移）
/// - 插件运行时缓存：插件 filesDir/sources/（loadSource 落盘），本类不感知
abstract final class PySourceStore {
  /// py-local 真源目录：Android = sdcard 公共区；PC = appSupport 下
  /// `sdcard/cmplayer/spider/hipy`（与 qjs/dr3 的桌面 sdcard 模拟根同构，且与
  /// LocalGateway._initDesktopRoots 的 fileProxyRoot 同根，file:// 语义自洽；
  /// PC-PY-EXEC-DESIGN §5.5-1。引用点对路径只做字符串拼接，getter 化零扩散）
  static String get localDirPath => PlatformUtils.isWindows
      ? '$appSupportDirPath/sdcard/cmplayer/spider/hipy'
      : '/storage/emulated/0/cmplayer/spider/hipy';
  static const localKeyPrefix = 'local_py_';

  /// 本地源显示名后缀（用户定稿）：换源列表里与线上源的 (hipy) 对仗，
  /// 一眼区分 sdcard 本地源
  static const displayNameSuffix = '(PY)';
  static const _cacheIndexKey = 'pyCacheIndex';
  static const _appliedShaKey = 'pyAppliedHeaderSha';

  static const _bytesEq = ListEquality<int>();

  /// 已 loadSource 到插件的 key（进程内会话缓存；插件被杀后 call 报
  /// unknown-key，由 PySpiderClient 错误驱动清空重灌）
  static final _loadedKeys = <String>{};

  /// 本地源路径 → key；指纹 = mtime+size（外部改动 → 指纹变 → 强制重算 key 实时生效）
  static final _localFingerprints = <String, String>{};
  static final _localFingerprintMtimes = <String, String>{};

  static Directory? _cacheDir;

  static Future<Directory> cacheDir() async {
    if (_cacheDir != null) return _cacheDir!;
    // 走 appSupportDirPath（main 启动统一赋值）而非直调 path_provider：
    // 与其它服务同源，且 live 测试可注入（t4_integration_test 同款基座）
    final base = appSupportDirPath;
    return _cacheDir = Directory('$base/py_cache')..createSync(recursive: true);
  }

  /// 确保 sdcard 本地源目录存在（授权后/外部打开安装前调用）——
  /// 用户授权完就能直接往里放文件，不必等第一次导入
  static Directory ensureLocalDir() =>
      Directory(localDirPath)..createSync(recursive: true);

  /// 最近一次扫描的 key → 真实路径（含子目录）。
  /// 管理页/风险扫描等高频调用方命中后直接返回，避免每次调用都递归列目录
  ///（sdcard FUSE 上单次深扫可达数十 ms，build 期逐条调用会明显掉帧）。
  static final Map<String, String> _resolvedPaths = {};

  /// 是否已有一次成功扫描（区分「空目录」与「从未扫描」）
  static bool _pathsResolved = false;

  /// 用一次扫描结果整体刷新路径索引（[syncPyLocalSources] 调用）
  static void setResolvedPaths(Map<String, String> paths) {
    _pathsResolved = true;
    _resolvedPaths
      ..clear()
      ..addAll(paths);
  }

  /// 该 key 的源文件在最近一次扫描中存在（管理页「文件已丢失」判定用）。
  /// null = 尚未扫描过，调用方回落到 IO 探测。
  static bool? isLocalSourcePresent(String key) =>
      _pathsResolved ? _resolvedPaths.containsKey(key) : null;

  /// 已解析的真实路径（仅内存索引；未扫描过返回 null，不做 IO 探测——
  /// _rebuildSites 高频调用，探测会掉帧。Stage 7 文件夹归属判定用）。
  static String? resolvedPathOf(String key) => _resolvedPaths[key];

  /// 源形态（py/pyc/so）：优先用扫描解析到的路径后缀（纯内存），
  /// 未扫描过按明文返回——管理页 build 期禁止再走目录探测。
  static String localSourceKindOf(String key) {
    final path = _resolvedPaths[key];
    return path == null ? 'py' : localSourceKind(path);
  }

  /// py-local key（local_py_<文件名去后缀>）→ sdcard 真源路径。
  /// 三形态（py/pyc/so）并存时按装载优先级 so > pyc > py 取最强保护的那份
  ///（同 stem 只暴露一条，docs/plugin/PY-SOURCE-PROTECT-RESEARCH.md §四.1）。
  /// 顶层未命中时递归子目录兜底（扫描是 listFilesDeep 递归的，用户按
  /// todo4#16 建子目录放源；查找不同步递归会让子目录源「入库即丢失」，
  /// 删除/装载/失效判定全部落空——资源管理源删不掉实锤的伴生缺口）。
  /// 扫描已解析过真实路径时直接命中（免递归，见 [_resolvedPaths]）。
  static String localSourcePath(String key) {
    // 扫描刚解析过真实路径：直接命中（子目录源也已是最终路径）
    final known = _resolvedPaths[key];
    if (known != null) return known;
    final stem = key.substring(localKeyPrefix.length);
    final dir = Directory(localDirPath);
    if (dir.existsSync()) {
      for (final ext in const ['.so', '.pyc', '.py']) {
        final f = File('${dir.path}/$stem$ext');
        if (f.existsSync()) return f.path;
      }
      // 子目录兜底（顶层无同 stem 三形态才走；按形态优先级跨目录归一）
      final deep = listFilesDeep(dir, maxDepth: 2);
      for (final ext in const ['.so', '.pyc', '.py']) {
        for (final f in deep) {
          if (f.uri.pathSegments.last == '$stem$ext') return f.path;
        }
      }
    }
    return '$localDirPath/$stem.py'; // 不存在时按明文缺省（调用点会判 exists）
  }

  /// py-local 源的真实文件路径（2.1.30）：key 解析 + 记录 api 回落。
  /// 冷启动时文件夹同步还没填内存索引，hipy 默认路径又不存在，api（2.1.21
  /// 起写入文件绝对路径）是唯一知道真文件在哪的记录；存在才用，不存在时
  /// 按原缺省返回，调用点报原来的「本地源文件不存在」。
  static String localSourcePathForSite(T4Site site) {
    final byKey = localSourcePath(site.key);
    if (File(byKey).existsSync()) return byKey;
    final api = site.api;
    if (api.isNotEmpty && api.startsWith('/') && File(api).existsSync()) {
      return api;
    }
    return byKey;
  }

  /// 源文件形态（'py' / 'pyc' / 'so'）——按路径后缀判定（文件已按形态命名）。
  /// 供管理页角标与诊断用；文件不存在按明文返回。
  static String localSourceKind(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.so')) return 'so';
    if (lower.endsWith('.pyc')) return 'pyc';
    return 'py';
  }

  /// call 时传给插件的 env（六方法与网关 /proxy 转发共用本函数——
  /// instance key = sha256(script_path|proxyUrl|ext)，两路 env 必须同形，
  /// docs/infra/PY-QJS-DR3-PROXY-INJECTION-AUDIT.md §一条款 6）。
  ///
  /// proxyUrl = 三引擎统一完整形态
  /// `/api/<siteKey>/proxy?do=py&siteKey=<key>&extend=<ext>`
  /// （2026-09-15 用户拍板：do 引擎标识 + siteKey 源 key 完整成对，
  /// CLAUDE.md 框架发展原则：历史形态零兼容，影图系源的错误用法改源
  /// 适配），对齐 drpy-node rule-env.js getEnv 的字段集：源内
  /// getProxyUrl()（T4 分支 → t4_api）恒拿到可路由的完整地址；
  /// 网关未启动回落空串（源侧自行降级）。
  static String envFor(T4Site site) {
    final base = LocalGatewayPort.proxyBase(site.key);
    // 网关未就绪的明确错误态（docs/infra/PY-QJS-DR3-PROXY-INJECTION-AUDIT.md §P2）：
    // proxyUrl 空串会让源侧静默降级（拼出死链或走直连），日志里看不出原因——
    // 这里显式记一条，排查「源能加载但解析全空」时第一眼可见
    if (base == null) {
      debugPrint('[py_env] 本地网关未就绪（siteKey=${site.key}）：'
          'proxyUrl 以空串注入，源内 getProxyUrl() 将降级');
    }
    // &siteKey= 影图系源兼容字段：大量源从注入地址 split('siteKey=') 提取
    // 后自行重拼代理 URL（影图壳 t4_api 是 query 形态
    // http://127.0.0.1:9978/proxy?do=py&siteKey=<key>），不提供则提取置空、
    // 源拼出 siteKey= 空值的死链。网关按路径段优先路由，query 仅兜底。
    final proxyUrl = base == null
        ? ''
        : '${base}proxy?do=py&siteKey=${Uri.encodeComponent(site.key)}'
            '&extend=${Uri.encodeComponent(site.ext)}';
    final requestHost = LocalGatewayPort.requestHost() ?? '';
    final mediaProxy = LocalGatewayPort.mediaProxyUrl() ?? '';
    // slotDir（PERF A1 大载荷直传能力协商）：非空 = 本体网关支持 toBytes=4
    // 槽文件语义（py 端 >=64KB 的 proxy 体写该目录、回 file:// 引用，免
    // base64 双向编解码）；旧本体不注入此字段 → py 端恒走 base64 旧路径。
    // PC 已放开（桌面槽目录在 LocalGateway._initDesktopRoots 就位，
    // worker 同机读写与 Android 同构，PC-PY-EXEC-DESIGN §5.5-6）
    final slotDir = PyProxySlot.dir;
    return '{"proxyUrl":"$proxyUrl","requestHost":"$requestHost",'
        '"mediaProxyUrl":"$mediaProxy","slotDir":"$slotDir",'
        '"ext":${_jsonQuote(site.ext)}}';
  }

  static String _jsonQuote(String s) {
    final escaped = s
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll('\n', r'\n')
        .replaceAll('\r', r'\r')
        .replaceAll('\t', r'\t');
    return '"$escaped"';
  }

  // ============ py-local：扫描 / 导入 / 删除 ============

  /// 外部打开（MT 管理器/QQ 分享「用 DsPlayer 打开」）的文件名是否为可安装
  /// 的 py 源：`.py`/`.pyc`/`.so` 三形态（大小写不敏感），并剥掉路径成分
  static bool isInstallablePyName(String rawName) =>
      PyBinarySource.isSourceName(rawName);

  /// 以字节形式安装外部打开的 py 源（docs/plugin/PY-PLUGIN-DESIGN.md §6.4 扩展）：
  /// 校验 → 写入 sdcard 真源目录 → 由 [sync] 扫描入库成 local_py 源。
  /// 返回落盘后的显示名；校验失败抛 [PyPluginException]。
  static Future<String> installFromBytes(String rawName, List<int> bytes) async {
    if (!isInstallablePyName(rawName)) {
      throw PyPluginException('仅支持 .py/.pyc/.so 源文件');
    }
    final name = rawName.split('/').last.split('\\').last;
    if (bytes.isEmpty) throw PyPluginException('文件内容为空');
    // 「源脚本应为纯文本」防御 → magic 白名单分流（pyc/so 必含 null 字节，
    // 逐个放开会让坏下载蒙混过关；白名单外仍拒）
    if (bytes.contains(0) && !PyBinarySource.isAcceptedBinary(bytes)) {
      throw PyPluginException('文件内容异常（含空字节，非 py/pyc/so 源）');
    }
    final dir = Directory(localDirPath);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final dst = File('${dir.path}/$name');
    if (dst.existsSync() &&
        _bytesEq.equals(bytes, dst.readAsBytesSync())) {
      return name; // 同名同内容幂等
    }
    dst.writeAsBytesSync(bytes);
    return name;
  }


  /// 扫描 sdcard 真源目录内全部源文件（未授权/无目录返回空）。
  /// 递归最多 3 层目录（2026-09-19 todo4#16：用户常建子目录放源）。
  /// 三形态并存时**同 stem 只保留优先级最高的那份**（so > pyc > py，
  /// docs/plugin/PY-SOURCE-PROTECT-RESEARCH.md §四.1），避免同源多条目。
  /// PC 跳过 .so（ARM ELF 架构不兼容永不可执行，直接不入库不留禁用态，
  /// PC-PY-EXEC-DESIGN §5.5-3；.pyc 是 CPython 字节码跨平台保留）。
  /// 目录内候选源文件按 stem 归并（so > pyc > py）。扫描主链与后台
  /// isolate 解析共用同一规则，避免两处判定漂移。
  static Map<String, File> _collectLocalSourceFiles(Directory dir) {
    final all = listFilesDeep(dir, maxDepth: 2);
    final candidates = all
        .whereType<File>()
        .where((f) =>
            PyBinarySource.isSourceName(f.path) &&
            !f.path.endsWith('.tmp') &&
            !(PlatformUtils.isWindows && f.path.toLowerCase().endsWith('.so')))
        .toList();
    // 同 stem 归并：目录内先按 stem 分组，取优先级最高者（so > pyc > py）
    final byStem = <String, File>{};
    for (final f in candidates) {
      final stem = PyBinarySource.stemOf(f.uri.pathSegments.last);
      final prev = byStem[stem];
      if (prev == null ||
          PyBinarySource.priorityOf(f.path) >
              PyBinarySource.priorityOf(prev.path)) {
        byStem[stem] = f;
      }
    }
    return byStem;
  }

  static Future<List<File>> scanLocalSources() async {
    final dir = Directory(localDirPath);
    final exists = dir.existsSync();
    debugPrint('[py_local] dir=$localDirPath exists=$exists');
    if (!exists) return const [];
    final byStem = _collectLocalSourceFiles(dir);
    debugPrint('[py_local] entries=${byStem.length}');
    return byStem.values.toList();
  }

  /// 扫描 + 逐文件读取 + sha256 + 文件头解析，全部在后台 isolate 完成
  ///（UI 线程零磁盘 IO）。返回纯数据，状态写入/Hive 落库留在主 isolate。
  static Future<List<PyScannedSource>> scanLocalSourcesParsed() =>
      scanLocalSourcesParsedIn([localDirPath]);

  /// 多目录扫描 + 解析（文件夹导入的同步入口）：内置目录 + 导入文件夹列表。
  /// 各目录在独立后台 isolate 扫描；同 stem 跨目录撞 key 时后扫的目录
  /// 覆盖（列表越靠后优先级越高）；不存在的目录跳过。
  /// 目录路径必须是主 isolate 求值后的 String：子 isolate 里
  /// appSupportDirPath 等 late final 是另一份未初始化变量。
  static Future<List<PyScannedSource>> scanLocalSourcesParsedIn(
      List<String> dirPaths) async {
    final merged = <String, PyScannedSource>{};
    for (final dirPath in dirPaths) {
      if (!Directory(dirPath).existsSync()) continue;
      final scanned = await Isolate.run(() => _scanLocalSourcesParsed(dirPath));
      for (final s in scanned) {
        merged[s.stem] = s; // 后扫覆盖先扫
      }
    }
    return merged.values.toList();
  }

  /// 把 sdcard 上的文件包装成 py-local 站点条目（默认元数据，三开关全关，§6.3）
  /// 把 sdcard 上的文件包装成 py-local 站点条目（docs/plugin/PY-PLUGIN-DESIGN.md §6.5）。
  /// [header] 为源文件头 @header 元数据（[PyFileHeader.parse] 结果）：有声明则
  /// 采纳（名称用 title、类型/图标/三开关照抄），否则按默认规则（名称=文件名
  /// 去 .py、三开关全关、类型影视）。名称统一带 (PY) 后缀与线上源 (hipy) 对仗。
  /// [filePath] 为真源文件绝对路径（2.1.21）：扫描入口传入，写入 api 并持久
  /// 化进记录——启动首遍 _rebuildSites 靠它认文件夹归属；此前 api 恒空串，
  /// 路径只在内存索引里，首遍重建认不出 py 源，记住的首页源被删、回落首个源。
  static T4Site siteFromLocalFile(
    String fileName, {
    PyFileHeaderMeta? header,
    String? filePath,
  }) {
    final stem = PyBinarySource.stemOf(fileName);
    // 名称恒用文件名去 .py（用户定稿+七猫[书]实锤）：@header.title 只供
    // 线上源命名，本地源若采用 title 会丢掉文件名的 [书] 等标识成分。
    // 头声明仍采纳：三开关/类型/图标。
    return T4Site(
      key: '$localKeyPrefix$stem',
      // 名称带 (PY) 后缀（用户定稿）：换源列表与线上源 (hipy) 对仗，一眼区分 sdcard 本地源
      name: '$stem$displayNameSuffix',
      api: filePath ?? '',
      searchable: header?.searchable ?? 0,
      quickSearch: header?.quickSearch ?? 0,
      filterable: header?.filterable ?? 0,
      icon: header?.logo ?? '',
      sourceType: 'py-local',
      category: (header?.category.isNotEmpty ?? false) ? header!.category : '影视',
    );
  }

  /// 解析本地源文件字节 → (站点条目含头元数据, 内容 sha)。
  /// 扫描入库与「按文件头重置」共用，保证两处对 @header 的应用规则一致。
  /// 二进制形态（pyc/so）docstring 不可读 → 元数据改读侧车 `<stem>.json`
  ///（编译工具链产出；缺侧车回退默认元数据，三开关全关）。
  /// [baseDir] 供后台 isolate 显式传入扫描根（isolate 内 localDirPath 的
  /// late final 依赖不可用）；主链缺省用 [localDirPath]。
  /// [filePath] 为真源文件绝对路径（2.1.21）：扫描入口传入，见
  /// [siteFromLocalFile]；不传则 api 仍为空（旧行为）。
  static ({T4Site site, String sha, PyFileHeaderMeta? header}) parseLocalSource(
      String fileName, List<int> bytes, {String? baseDir, String? filePath}) {
    final kind = PyBinarySource.kindOf(bytes);
    PyFileHeaderMeta? header;
    if (kind == 'py') {
      header = PyFileHeader.parse(utf8.decode(bytes, allowMalformed: true));
    } else {
      final sidecar = _readSidecarByName(fileName, baseDir: baseDir);
      if (sidecar != null) header = PyFileHeaderMeta.fromJson(sidecar);
    }
    final site =
        siteFromLocalFile(fileName, header: header, filePath: filePath);
    return (site: site, sha: sha256.convert(bytes).toString(), header: header);
  }

  /// 按文件名读 sdcard 目录内同名侧车 json（`<stem>.json`）
  static Map<String, dynamic>? _readSidecarByName(String fileName,
      {String? baseDir}) {
    try {
      final stem = PyBinarySource.stemOf(fileName);
      final f = File('${baseDir ?? localDirPath}/$stem.json');
      if (!f.existsSync()) return null;
      return JsonUtils.parseMap(f.readAsStringSync());
    } catch (_) {
      return null;
    }
  }

  /// 存量升级判断：条目名是否为旧规则生成的纯文件名（无 (PY) 后缀）——
  /// 用户改过名的（与文件名不同）不参与自动补后缀
  /// 已入库条目最后应用的源文件 sha（key→sha256）：文件 sha 与此一致 =
  /// 头元数据已应用且文件未变（管理页用户设置保留）；不一致 = 重读头刷新。
  /// 持久化于 site box（重启后不丢）。
  static Map<String, String> _appliedShaMap() {
    final raw = GStorage.site.get(_appliedShaKey) as Map? ?? {};
    return raw.map((k, v) => MapEntry(k.toString(), v.toString()));
  }

  static String? appliedSha(String siteKey) => _appliedShaMap()[siteKey];

  /// appliedSha 全量快照（批量扫描一次取，循环内查内存不重复读 box）
  static Map<String, String> appliedShaSnapshot() => _appliedShaMap();

  static void markAppliedSha(String siteKey, String sha) {
    final m = _appliedShaMap();
    m[siteKey] = sha;
    GStorage.site.put(_appliedShaKey, m);
  }

  /// 批量写 appliedSha（首装几十个本地源时把 N 次 Hive 写合并为 1 次）
  static void markAppliedShas(Map<String, String> shas) {
    if (shas.isEmpty) return;
    final m = _appliedShaMap()..addAll(shas);
    GStorage.site.put(_appliedShaKey, m);
  }

  /// SAF 批量导入：拷贝到 sdcard 真源目录（目录即唯一事实源，扫描自动发现）。
  /// 同名文件已在导入文件夹里时，key 会撞（key 只认文件名），同步后仍算
  /// 文件夹源、单源卡里看不见（2.2.5 实锤）；此时改一个不重的名字再拷，
  /// 让它单独成一个单源。返回 (导入数, 失败原因列表)。
  static Future<({int imported, List<String> errors})> importFromSaf(
    List<String> paths, {
    List<String> avoidClashDirs = const [],
  }) async {
    var imported = 0;
    final errors = <String>[];
    final dir = Directory(localDirPath);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    for (final p in paths) {
      final name = p.split('/').last.split('\\').last;
      try {
        final src = File(p);
        if (!name.toLowerCase().endsWith('.py')) {
          errors.add('$name：不是 .py 文件');
          continue;
        }
        final srcBytes = src.readAsBytesSync();
        final dstName =
            uniqueImportName(name, srcBytes, dir.path, avoidClashDirs);
        if (dstName == null) continue; // 已有同内容副本，幂等跳过
        src.copySync('${dir.path}/$dstName');
        imported++;
      } catch (e) {
        errors.add('$name：$e');
      }
    }
    return (imported: imported, errors: errors);
  }

  /// 导入目标文件名（2.2.5）：原名不跟导入文件夹撞 → 原名（内置目录已有
  /// 同内容副本时返回 null，跳过）；撞了 → stem 后加 " (1)"、" (2)"…
  /// 直到在内置目录与各导入文件夹里都不重名（候选已在内置目录且同内容
  /// 也返回 null，保证重导幂等）。
  /// 注意顺序（2.2.5 补丁）：必须先看撞不撞文件夹——2.2.4 已把同名文件
  /// 拷进内置目录，旧版重导时原名下的内置副本与源文件同内容，先判同内容
  /// 会直接跳过、永远拿不到不重的名字，导入 0 个。
  static String? uniqueImportName(
    String name,
    List<int> srcBytes,
    String destDir,
    List<String> avoidClashDirs,
  ) {
    bool inClash(String n) {
      for (final d in avoidClashDirs) {
        if (File('$d/$n').existsSync()) return true;
      }
      return false;
    }

    if (!inClash(name)) {
      final direct = File('$destDir/$name');
      if (direct.existsSync() &&
          _bytesEq.equals(srcBytes, direct.readAsBytesSync())) {
        return null;
      }
      return name;
    }
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    var i = 1;
    while (true) {
      final cand = '$stem ($i)$ext';
      final candFile = File('$destDir/$cand');
      if (candFile.existsSync()) {
        if (_bytesEq.equals(srcBytes, candFile.readAsBytesSync())) {
          return null;
        }
        i++;
        continue;
      }
      if (inClash(cand)) {
        i++;
        continue;
      }
      return cand;
    }
  }

  /// 删除 py-local 源：sdcard 文件 + 插件缓存逐出（站点条目由 SiteController.removeSite 处理）
  static Future<void> deleteLocal(String key) async {
    final path = localSourcePath(key);
    _resolvedPaths.remove(key);
    final keyOf = _localFingerprints.remove(path);
    _loadedKeys.remove(keyOf);
    final f = File(path);
    if (f.existsSync()) f.deleteSync();
    // 头 sha 基线同步清（map 只增不清会残留已删源的比较记录）
    final applied = _appliedShaMap();
    if (applied.remove(key) != null) {
      GStorage.site.put(_appliedShaKey, applied);
    }
    if (keyOf != null) {
      try {
        await PyPluginManager.unloadSource(keyOf);
      } catch (_) {}
    }
  }

  /// 调试钩子（DebugAutomation pyseed）：以 app 身份在本地源目录写入测试源。
  /// Android 11+ FUSE 下 app 对其他 uid 创建的目录/文件无读写权限（真机实锤），
  /// 本地源目录必须由 app 自己建立——SAF 导入天然满足，此钩子用于自动化验证。
  static Future<void> seedLocalTest() async {
    final dir = Directory(localDirPath)..createSync(recursive: true);
    const demo = '''
# -*- coding: utf-8 -*-
"""本地链路验证源：固定数据，不依赖网络。"""


class Spider:
    def __init__(self, t4_api=""):
        self.t4_api = t4_api

    def init(self, ext=""):
        return {"status": "local ok"}

    def homeContent(self, filter):
        return {"class": [{"type_id": "loc", "type_name": "本地分类"}], "filters": {}}

    def homeVideoContent(self):
        return {"list": [{"vod_id": "loc1", "vod_name": "本地验证影片", "vod_pic": "", "vod_remarks": "本地"}]}

    def categoryContent(self, tid, pg, filter, extend):
        return {"list": [], "pagecount": 1}

    def detailContent(self, ids):
        return {"list": []}

    def searchContent(self, wd, quick, pg):
        return {"list": []}

    def playerContent(self, flag, id, vipFlags):
        return {"url": "", "jx": "", "parse": 0, "header": {}}

    def localProxy(self, params):
        return {}
''';
    File('${dir.path}/本地测试源.py').writeAsStringSync(demo);
  }

  // ============ 源就绪（PySpiderClient 每次调用前必经） ============

  /// 会话内确定性脚本错误缓存（2026-10-13 用户需求「坏源第一时间反馈」）：
  /// site.key → 错误文案。ImportError/语法错误类是确定性失败（重试/重下载
  /// 恒失败），命中直接秒抛——短路 VodController 自愈链的 30s×N 连环重试
  /// （每轮重拉变毫秒级失败，UI 立即稳定显示错误）。仅会话内存不持久化
  /// （重启再试一次，源可能已被修复）；本地源文件变更（指纹失配）时清除
  static final Map<String, String> _scriptErrors = {};

  /// 记录确定性脚本错误（PySpiderClient 收到 isScriptContentError 类错误
  /// 时调用；文案用 _friendlyScriptError 转译后的用户可读版）
  static void markScriptError(String siteKey, String message) =>
      _scriptErrors[siteKey] = message;

  /// 在线源重下载防重（2026-10-14）：在线源不前置秒抛（保留自愈通道）
  /// 后，已确认坏脚本的源在自愈重试轮里不再重复真下载——引擎侧确定性
  /// 错误本就毫秒级秒回
  static bool hasScriptError(String siteKey) => _scriptErrors.containsKey(siteKey);

  /// 确保源已 loadSource 到插件，返回 call 用 key（sha256）。
  /// 失败抛 PyPluginException（在线源下载失败/本地文件丢失/确定性脚本
  /// 错误缓存命中秒抛等）。
  ///
  /// 前置秒抛顺序（2026-10-14 修「改完源文件点重试没反应」实锤）：
  /// **本地源先验文件指纹再抛**——清除缓存的逻辑在 _ensureLocal 内部，
  /// 前置秒抛挡在它前面会导致用户修完源文件重试时毫秒级又抛旧错误
  /// （文案不变酷似点击无效）；**在线源不前置**——保留 isScriptContentError
  /// 的重下载自愈通道（引擎侧确定性错误本就秒回，不自愈也不慢）
  static Future<String> ensureReady(T4Site site) {
    if (site.sourceType == 'py-local') {
      final path = localSourcePathForSite(site);
      final f = File(path);
      if (f.existsSync()) {
        final st = f.statSync();
        final fingerprint = '${st.modified.millisecondsSinceEpoch}:${st.size}';
        if (_localFingerprintMtimes[path] != fingerprint) {
          _scriptErrors.remove(site.key);
        }
      }
      final cachedErr = _scriptErrors[site.key];
      if (cachedErr != null) throw PyPluginException(cachedErr);
      return _ensureLocal(site);
    }
    return _ensureOnline(site);
  }

  /// call 报 unknown key（插件进程被杀丢缓存）后的会话态清理：
  /// 清空已加载记录，下次 ensureReady 自动重灌
  static void markSessionUnloaded() {
    _loadedKeys.clear();
    _localFingerprints.clear();
    _localFingerprintMtimes.clear();
  }

  static Future<String> _ensureLocal(T4Site site) async {
    final path = localSourcePathForSite(site);
    final f = File(path);
    if (!f.existsSync()) throw PyPluginException('本地源文件不存在：$path');
    final st = f.statSync();
    final fingerprint = '${st.modified.millisecondsSinceEpoch}:${st.size}';
    final cached = _localFingerprints[path];
    if (cached != null &&
        _localFingerprintMtimes[path] == fingerprint &&
        _loadedKeys.contains(cached)) {
      return cached;
    }
    // 指纹失配 = 用户改过源文件：清确定性错误缓存给新内容一次机会
    _scriptErrors.remove(site.key);
    final key = await PyPluginManager.loadSource(path);
    _localFingerprints[path] = key;
    _localFingerprintMtimes[path] = fingerprint;
    _loadedKeys.add(key);
    return key;
  }

  static Future<String> _ensureOnline(T4Site site) async {
    final info = cacheInfo(site.key);
    if (info != null) {
      final key = info['sha256'].toString();
      final f = File('${(await cacheDir()).path}/$key.py');
      if (f.existsSync()) {
        // 内容自愈：旧版本破坏性下载可能留下含 null 字节的坏文件——
        // 校验失败即清索引重下（源脚本应为纯文本）
        if (!f.readAsBytesSync().contains(0)) {
          if (_loadedKeys.contains(key)) return key;
          await PyPluginManager.loadSource(f.path);
          _loadedKeys.add(key);
          return key;
        }
        f.deleteSync();
        _removeCacheIndex(site.key);
      } else {
        _removeCacheIndex(site.key); // 索引在、文件丢：重新下载
      }
    }
    return downloadToCache(site);
  }

  // ============ py-online：下载 / 更新 / 清理（§6.4/§6.5） ============

  /// 已缓存总体积（字节）：累加索引记录的 size（下载时写入，与文件一致）
  static int cachedTotalSize() => cachedTotalSizeIn(_index());

  /// 索引快照的总体积（管理页一次取快照后复算，避免构建期反复读 Hive）
  static int cachedTotalSizeIn(Map<String, dynamic> index) {
    var total = 0;
    for (final info in index.values) {
      total += (info is Map ? info['size'] as int? : null) ?? 0;
    }
    return total;
  }

  /// pyCacheIndex 全量快照（管理页构建期用：一次拷贝替代逐 tile Hive 读）
  static Map<String, dynamic> cacheIndexSnapshot() => _index();

  // 脚本内容类失败触发的强制重下载单飞：home+homeVod 并行（T16）双双失败时
  // 只下载一次（同 site 并发合并等待）
  static final Map<String, Future<String>> _redownloadInflight = {};

  /// 强制重新下载在线源并重载引擎（脚本内容类失败的自愈通道，红果漫剧
  /// (hipy) 双 docstring 坏缓存实锤：下发站修复后设备上的历史坏缓存靠它
  /// 自动恢复，无需用户手动「检查更新」）。失败抛原异常；同 site 并发合并。
  static Future<String> redownloadOnce(T4Site site) {
    final existing = _redownloadInflight[site.key];
    if (existing != null) return existing;
    // ⚠️ 回调必须块体：箭头体把 remove 返回的 fut（即本 whenComplete 结果）
    // 交给 whenComplete 等待 = 自己等自己永不完成（drpy3 同款实锤 2026-10-15）
    final fut = downloadToCache(site).whenComplete(() {
      _redownloadInflight.remove(site.key);
    });
    return _redownloadInflight[site.key] = fut;
  }

  // 超时自愈单飞：home/homeVod 并行（T16）超时会双触发，只逐出一次
  static final Map<String, Future<void>> _evictInflight = {};

  /// 引擎调用超时后的实例自愈（配套插件 1.1.2 实例锁带上限）：逐出插件侧
  /// 该源实例 + 清本会话已装载记录，下次 ensureReady 重新 loadSource——
  /// 模块名带时间戳，重载必然得到全新模块类与全新实例锁，源立即恢复可用；
  /// 被长任务（整盘扫描/无超时网络）占死的旧实例由失控任务孤儿化收场
  /// （资源管理源「繁忙很久救不回」实锤）。同 site 并发合并。
  static Future<void> evictInstanceOnce(T4Site site) {
    final existing = _evictInflight[site.key];
    if (existing != null) return existing;
    final fut = () async {
      try {
        final key = _loadedKeyOf(site);
        if (key != null) {
          try {
            await PyPluginManager.unloadSource(key);
          } catch (_) {}
          _loadedKeys.remove(key);
        }
        final path = localSourcePath(site.key);
        _localFingerprints.remove(path);
        _localFingerprintMtimes.remove(path);
      } finally {
        _evictInflight.remove(site.key);
      }
    }();
    return _evictInflight[site.key] = fut;
  }

  /// 当前会话该源是否已装载（公开只读判定：py 客户端据此区分
  /// 「首次调用（含模块 import+init 冷启动）」与「热调用」——冷启动在
  /// 单解释器下会被其它源慢任务拖慢，2026-10-17 切源体验修用）
  static bool isLoaded(T4Site site) => _loadedKeyOf(site) != null;

  /// 当前会话该源已装载的插件 key（未装载过返回 null）
  static String? _loadedKeyOf(T4Site site) {
    if (site.sourceType == 'py-local') {
      return _localFingerprints[localSourcePath(site.key)];
    }
    final sha = cacheInfo(site.key)?['sha256']?.toString();
    return (sha != null && _loadedKeys.contains(sha)) ? sha : null;
  }

  /// 字节数 human 化（管理页展示）：1024 以下 KB、以上 MB
  static String humanSize(int bytes) {
    if (bytes < 1024) return '${bytes}B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)}KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)}MB';
  }

  static Map<String, dynamic> _index() =>
      Map<String, dynamic>.from(GStorage.site.get(_cacheIndexKey) as Map? ?? {});

  static void _saveIndex(Map<String, dynamic> idx) =>
      GStorage.site.put(_cacheIndexKey, idx);

  static Map<String, dynamic>? cacheInfo(String siteKey) {
    final v = _index()[siteKey];
    return v is Map ? Map<String, dynamic>.from(v) : null;
  }

  static void _removeCacheIndex(String siteKey) {
    final idx = _index();
    if (idx.remove(siteKey) != null) _saveIndex(idx);
  }

  /// 下载在线源到缓存：GET site.api → sha256 → py_cache 落盘 → loadSource → 记索引。
  /// 已有有效缓存走 [_ensureOnline]，本方法始终重新下载。
  static Future<String> downloadToCache(T4Site site) async {
    if (site.api.isEmpty) throw PyPluginException('源地址为空');
    final bytes = await _fetchBytes(site.api);
    final key = sha256.convert(bytes).toString();
    final f = File('${(await cacheDir()).path}/$key.py');
    if (!f.existsSync()) f.writeAsBytesSync(bytes);
    await PyPluginManager.loadSource(f.path);
    _loadedKeys.add(key);
    final idx = _index();
    idx[site.key] = {
      'sha256': key,
      'cachedAt': DateTime.now().millisecondsSinceEpoch,
      'size': bytes.length,
      'url': site.api,
    };
    _saveIndex(idx);
    return key;
  }

  /// URL 嵌账号密码 → 摘 userinfo 改 Authorization: Basic 头
  /// （与 lib/http/init.dart _withBasicAuth 同口径；账号邮箱含裸
  /// '@' 按最后一个 '@' 拆）。
  static ({String url, Map<String, String>? headers}) _withBasicAuth(
    String url,
  ) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.userInfo.isNotEmpty && uri.host.isNotEmpty) {
      return _basicAuthFromUserInfo(uri.userInfo, uri.replace(userInfo: ''));
    }
    final schemeEnd = url.indexOf('://');
    if (schemeEnd < 0) return (url: url, headers: null);
    final authStart = schemeEnd + 3;
    var authEnd = url.length;
    for (final sep in ['/', '?', '#']) {
      final i = url.indexOf(sep, authStart);
      if (i >= 0 && i < authEnd) authEnd = i;
    }
    final at = url.lastIndexOf('@', authEnd - 1);
    if (at < authStart) return (url: url, headers: null);
    final cleanUri =
        Uri.tryParse('${url.substring(0, authStart)}${url.substring(at + 1)}');
    if (cleanUri == null || cleanUri.host.isEmpty) {
      return (url: url, headers: null);
    }
    return _basicAuthFromUserInfo(url.substring(authStart, at), cleanUri);
  }

  static ({String url, Map<String, String>? headers}) _basicAuthFromUserInfo(
    String userInfo,
    Uri cleanUri,
  ) {
    final colon = userInfo.indexOf(':');
    String decode(String s) {
      try {
        return Uri.decodeComponent(s);
      } catch (_) {
        return s;
      }
    }

    final user = decode(colon < 0 ? userInfo : userInfo.substring(0, colon));
    final pass = colon < 0 ? '' : decode(userInfo.substring(colon + 1));
    return (
      url: cleanUri.toString(),
      headers: {
        'authorization': 'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
      },
    );
  }

  static Future<List<int>> _fetchBytes(String url) async {
    // file:// api 经网关 /file 代理转 http（FILE-PROXY §C5）：裸 HttpClient
    // 只认 http/https，file:// 直抛 Unsupported scheme；转代理后字节语义
    // 不变（网关流式回原始字节，无 utf8 decoder 破坏面）
    final fetchUrl = LocalGatewayPort.gatewayUrlOf(url);
    // URL 嵌账号密码（坚果云 WebDAV 接口形态）时裸 HttpClient 不会
    // 把 userinfo 变 Authorization 头，下载被 401 打回——py 源整源
    // 死（2026-12-10 trace_181）。与配置拉取同口径拆 auth 头。
    final auth = _withBasicAuth(fetchUrl);
    // 不走 T4Request.dio：全局 responseDecoder 会把响应 utf8 解码成 String，
    // 源脚本的原始字节（中文内容）会被破坏成 null bytes（真机实锤）——
    // 这里用裸 HttpClient 取原始字节，不带 accept-encoding（无解压问题）
    final client = AppHttpClient.create();
    try {
      final req = await client.getUrl(Uri.parse(auth.url));
      req.headers.set(HttpHeaders.userAgentHeader, 'CMplayer/2.0');
      auth.headers?.forEach(req.headers.set);
      final res = await req.close();
      if (res.statusCode != HttpStatus.ok) {
        throw PyPluginException('下载源脚本失败：HTTP ${res.statusCode}');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in res) {
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty) throw PyPluginException('下载源脚本为空');
      // 「源脚本应为文本」防御 → magic 白名单分流：pyc/so 合法放行，
      // 白名单外含 null 字节仍拒（保留「误下载了二进制/错误响应」的原始防御）
      if (bytes.contains(0) && !PyBinarySource.isAcceptedBinary(bytes)) {
        throw PyPluginException('源脚本内容异常（含空字节）');
      }
      debugPrint(
        '[py_source] GET $url → ${bytes.length}B: '
        '${PyBinarySource.preview(bytes)}',
      );
      return bytes;
    } on PyPluginException {
      rethrow;
    } catch (e) {
      throw PyPluginException('下载源脚本失败：$e');
    } finally {
      client.close();
    }
  }

  /// 手动检查更新（§6.5）：GET 远程比对 sha256。
  /// 有变 → 替换缓存 + 逐出旧实例 + 更新索引，返回 true；无变返回 false；
  /// 网络失败抛 PyPluginException 供 UI 展示。
  static Future<bool> checkUpdate(T4Site site) async {
    final oldKey = cacheInfo(site.key)?['sha256']?.toString() ?? '';
    final bytes = await _fetchBytes(site.api);
    final newKey = sha256.convert(bytes).toString();
    if (newKey == oldKey) return false;
    final f = File('${(await cacheDir()).path}/$newKey.py');
    if (!f.existsSync()) f.writeAsBytesSync(bytes);
    await PyPluginManager.loadSource(f.path);
    _loadedKeys.add(newKey);
    final idx = _index();
    idx[site.key] = {
      'sha256': newKey,
      'cachedAt': DateTime.now().millisecondsSinceEpoch,
      'size': bytes.length,
      'url': site.api,
    };
    _saveIndex(idx);
    if (oldKey.isNotEmpty) {
      _loadedKeys.remove(oldKey);
      try {
        await PyPluginManager.unloadSource(oldKey);
      } catch (_) {}
      final oldFile = File('${(await cacheDir()).path}/$oldKey.py');
      if (oldFile.existsSync()) oldFile.deleteSync();
    }
    return true;
  }

  /// 清理在线源缓存：删缓存文件 + 逐出旧实例；站点条目保留（下次使用自动重新下载）
  static Future<void> clearCache(T4Site site) async {
    final info = cacheInfo(site.key);
    _removeCacheIndex(site.key);
    if (info == null) return;
    final key = info['sha256'].toString();
    _loadedKeys.remove(key);
    final f = File('${(await cacheDir()).path}/$key.py');
    if (f.existsSync()) f.deleteSync();
    try {
      await PyPluginManager.unloadSource(key);
    } catch (_) {}
  }
}

/// 后台 isolate 入口：目录扫描 + 逐文件读取 + sha256 + 文件头解析。
/// 顶层函数，不捕获主 isolate 状态；单文件失败跳过，不拖垮整批。
List<PyScannedSource> _scanLocalSourcesParsed(String dirPath) {
  final dir = Directory(dirPath);
  if (!dir.existsSync()) return const [];
  final files = PySourceStore._collectLocalSourceFiles(dir);
  final out = <PyScannedSource>[];
  for (final f in files.values) {
    final fileName = f.uri.pathSegments.last;
    try {
      final parsed = PySourceStore.parseLocalSource(
        fileName,
        f.readAsBytesSync(),
        baseDir: dirPath,
        filePath: f.path,
      );
      out.add((
        path: f.path,
        stem: PyBinarySource.stemOf(fileName),
        sha: parsed.sha,
        site: parsed.site.toDbMap(),
        headerTitle: parsed.header?.title ?? '',
      ));
    } catch (_) {
      // 损坏/权限异常：跳过，下次扫描重试
    }
  }
  return out;
}
