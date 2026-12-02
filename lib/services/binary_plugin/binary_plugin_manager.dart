import 'dart:async';
import 'dart:collection';
import 'dart:convert' show JsonEncoder, LineSplitter, Utf8Decoder;
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:ds_player/services/log/log_record.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:path_provider/path_provider.dart';

/// 二进制插件运行时（docs/plugin/BINARY-PLUGIN-DESIGN.md §四）：单例静态管理器，
/// 按插件名（= `plugins/<name>` 目录名）管理子进程生命周期。
///
/// 目录布局（getApplicationSupportDirectory()/plugins 下）：
/// ```
/// plugins/<name>/
/// ├── plugin.json   包元数据（升级覆盖）
/// ├── config.json   用户配置（升级不覆盖）
/// ├── bin/<binary>  可执行文件（chmod 700 后 Process.start）
/// └── run.log       运行日志（256KB 滚动）
/// ```
abstract final class BinaryPluginManager {
  static final _handles = <String, _BinaryPluginHandle>{};
  static final _events = StreamController<BinaryPluginEvent>.broadcast();

  /// 全部事件广播（UI 订阅刷新卡片状态）
  static Stream<BinaryPluginEvent> get stream => _events.stream;

  /// 单插件事件流
  static Stream<BinaryPluginEvent> events(String name) =>
      _events.stream.where((e) => e.name == name);

  static _BinaryPluginHandle _handleOf(String name) =>
      _handles.putIfAbsent(name, () => _BinaryPluginHandle(name));

  /// 插件目录（getApplicationSupportDirectory()/plugins/`<name>`；
  /// 本目录规则与旧 files 导入路径保持一致）
  static Future<Directory> pluginDir(String name) async {
    final base = await getApplicationSupportDirectory();
    return Directory('${base.path}/plugins/$name');
  }

  // ============ 扫描 ============

  static List<BinaryPluginInfo> _scanCache = const [];

  /// 最近一次 scan 结果（插件页卡片数据源；probe 时刷新）
  static List<BinaryPluginInfo> get scanned => _scanCache;

  static void invalidateScan() => _scanCache = const [];

  /// 遍历 plugins/*/plugin.json，runtime=="binary" 即二进制插件
  static Future<List<BinaryPluginInfo>> scan() async {
    final out = <BinaryPluginInfo>[];
    try {
      final root = Directory(
          '${(await getApplicationSupportDirectory()).path}/plugins');
      if (!root.existsSync()) {
        _scanCache = out;
        return out;
      }
      for (final e in root.listSync()) {
        if (e is! Directory) continue;
        final f = File('${e.path}/plugin.json');
        if (!f.existsSync()) continue;
        final info = BinaryPluginInfo.parse(f.readAsStringSync());
        if (info != null) out.add(info);
      }
    } catch (e) {
      debugPrint('[binary] scan failed: $e');
    }
    _scanCache = out;
    return out;
  }

  // ============ 导入（binary 包落盘入口）============

  /// 纯校验（无 IO，可离线单测）：包名合法 / 平台二进制存在 / 全条目名
  /// 无 `..` 穿越 / 魔数匹配。失败抛 FormatException。
  static void validatePackage(
    BinaryPluginInfo info,
    Map<String, List<int>> entries,
  ) {
    final name = info.name;
    if (name.isEmpty ||
        name.contains('/') ||
        name.contains('\\') ||
        hasPathTraversal(name)) {
      throw const FormatException('插件包 plugin.json 的 name 非法');
    }
    final platform = BinaryPluginInfo.platformKey();
    if (platform == null) {
      throw const FormatException('当前平台不支持二进制插件');
    }
    final binRel = info.resolveBinary(platform);
    if (binRel == null) {
      throw FormatException('包内未声明 $platform 平台的二进制（binaries 字段）');
    }
    for (final entry in entries.keys) {
      if (hasPathTraversal(entry)) {
        throw FormatException('包内条目名含路径穿越：$entry');
      }
    }
    final data = _findEntry(entries, binRel);
    if (data == null) {
      throw FormatException('包内未找到二进制文件 bin/$binRel');
    }
    if (!magicMatches(platform, data)) {
      throw const FormatException('二进制文件魔数校验失败（不是有效的可执行文件）');
    }
  }

  /// zip 条目解析：先查 `bin/<file>` 再查包根 `<file>`（兼容 drpy-node
  /// 裸布局）；APK 形态容忍 `assets/` 前缀；`\` 归一为 `/`。
  static List<int>? _findEntry(Map<String, List<int>> entries, String rel) {
    for (final cand in <String>['bin/$rel', rel]) {
      for (final e in entries.entries) {
        var n = e.key.replaceAll('\\', '/');
        if (n.startsWith('assets/')) n = n.substring('assets/'.length);
        if (n == cand) return e.value;
      }
    }
    return null;
  }

  /// 从整合包 APK 字节中提取内置的 binary 插件包（assets/plugins/*.zip）。
  /// 返回 文件名 → zip 字节；无内置插件包返回空表（旧版整合包）。
  /// 提取产物交给 [installFromEntries] 走标准校验/落盘，本方法不做内容校验。
  static Map<String, List<int>> extractPluginZipsFromBundle(List<int> apkBytes) {
    final Archive bundle;
    try {
      bundle = ZipDecoder().decodeBytes(apkBytes);
    } catch (_) {
      throw const FormatException('整合包 APK 读取失败（不是有效的 zip）');
    }
    final out = <String, List<int>>{};
    for (final f in bundle) {
      if (!f.isFile) continue;
      final n = f.name;
      if (n.startsWith('assets/plugins/') && n.endsWith('.zip')) {
        out[n.split('/').last] = f.content as List<int>;
      }
    }
    return out;
  }

  /// binary 包落盘：plugin.json 原样写 + 当前平台二进制落 bin/（其余平台
  /// 项不落盘减体积）+ chmod 补执行位。**已有 config.json 不触碰**（升级保配置）。
  /// 运行时插件（runtime=="binary-runtime"，docs/plugin/SERVICES-DESIGN.md §5.2）
  /// 例外：**zip 整包解压落位**（php 的 libs/ 动态库、sites2/ 源数据都要随包就位），
  /// 声明的二进制额外补执行位。
  static Future<({int installed, String version})> installFromEntries(
    Map<String, List<int>> entries, {
    required String metaRaw,
  }) async {
    final info = BinaryPluginInfo.parse(metaRaw);
    if (info == null) {
      throw const FormatException('binary 插件包 plugin.json 解析失败');
    }
    validatePackage(info, entries);
    final platform = BinaryPluginInfo.platformKey()!;
    final binRel = info.resolveBinary(platform)!;
    final dir = await pluginDir(info.name);
    // 运行时插件目录内容完全由包决定：覆盖安装先清旧产物再整包落位
    //（保留 config.json 用户配置）——否则旧布局文件（如 php8 包的 php/
    // 动态库目录）残留占体积且新 `bin/php` + 旧 `php/php` 双布局并存
    //（批次 #6：覆盖安装不共存）。binary（非 runtime）不受影响，其
    // 「config.json 不触碰」语义保持。可能锁 bin/ 的常驻子进程（py
    // worker）由调用方装前停掉，此处无需兜底
    if (info.isRuntime && dir.existsSync()) {
      for (final e in dir.listSync()) {
        final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (name == 'config.json') continue;
        e.deleteSync(recursive: true);
      }
    }
    final binDir = Directory('${dir.path}/bin')..createSync(recursive: true);
    // binRel 可带子目录（如 php 包的 php/php），落盘前补父目录
    final binFile = File('${binDir.path}/$binRel');
    await binFile.parent.create(recursive: true);
    // 运行中的同名插件先停再写：Linux 拒写执行中的 ELF（ETXTBSY），直接
    // 覆写必报「Text file busy」安装失败（2026-10-16 filebrowser 运行中
    // 升级真机实锤；runtime 类插件走上方「先清目录」（unlink）分支故未
    // 踩过）。①stop 还保证旧进程不持旧 inode 继续跑（否则「已装新版」
    // 名不副实）；②停后仍 unlink 一次兜底（进程未及退出/外部拉起的残留
    // 锁），删除不受 ETXTBSY 限制。装完状态保持 stopped，由用户重新启动。
    if (_handles.containsKey(info.name)) {
      await stop(info.name);
    }
    if (binFile.existsSync()) {
      try {
        binFile.deleteSync();
      } catch (_) {}
    }
    await binFile.writeAsBytes(_findEntry(entries, binRel)!, flush: true);
    if (info.isRuntime) {
      // 整包解压：条目名归一（\→/、剥 assets/ 前缀）后落 dir 根，跳过
      // plugin.json（下方原样写）与已落的 bin/<rel>；穿越名在 validatePackage
      // 已整体拒绝，此处对每个名字再判一次双保险
      for (final e in entries.entries) {
        var n = e.key.replaceAll('\\', '/');
        if (n.startsWith('assets/')) n = n.substring('assets/'.length);
        if (n == 'plugin.json' || n == 'bin/$binRel' || n.endsWith('/')) {
          continue;
        }
        if (hasPathTraversal(n)) continue;
        final f = File('${dir.path}/$n');
        await f.parent.create(recursive: true);
        await f.writeAsBytes(e.value, flush: true);
      }
    }
    await File('${dir.path}/plugin.json').writeAsString(metaRaw, flush: true);
    await ensureExecutable('${binDir.path}/$binRel');
    // 运行时包 bin/ 下其余 ELF 一并补执行位：loader 形态插件的辅助程序
    //（如 python 包的 bin/python3.12）不经 binaries 声明，execve 同样需要
    // x 位（zip 解包不保留权限位）
    if (info.isRuntime && binDir.existsSync()) {
      for (final e in binDir.listSync()) {
        if (e is! File) continue;
        final head = List<int>.filled(4, 0);
        try {
          final raf = e.openSync();
          try {
            raf.readIntoSync(head, 0, 4);
          } finally {
            raf.closeSync();
          }
        } catch (_) {
          continue;
        }
        if (head[0] == 0x7F && head[1] == 0x45 && head[2] == 0x4C && head[3] == 0x46) {
          await ensureExecutable(e.path);
        }
      }
    }
    // python 运行时形态（含 sitecustomize.py 的 musl 包）：宿主直接写
    // bin/py.sh wrapper——sitecustomize 的自愈要等 python 首跑，而外部
    // 消费方（drpy-node 的 PYTHON_PATH fs.existsSync 检查）在首次跑
    // python 之前就要引用它，必须安装即存在
    final sitecustomize = File(
        '${dir.path}/lib/python3.12/site-packages/sitecustomize.py');
    if (info.isRuntime && sitecustomize.existsSync()) {
      final pySh = File('${binDir.path}/py.sh');
      await pySh.writeAsString(
          '#!/system/bin/sh\nexec "${dir.path}/bin/$binRel" '
          '"${dir.path}/bin/python3.12" "\$@"\n',
          flush: true);
      await ensureExecutable(pySh.path);
    }
    invalidateScan();
    return (installed: 1, version: info.version);
  }

  /// 落盘后补执行位（zip 解包不保留 exec 位，必须补否则 exec 报
  /// Permission denied）。Android 走 MethodChannel chmod；Windows 无执行位
  /// 概念跳过；Linux 桌面走系统 chmod。失败静默——留给 Process.start 报错。
  static Future<void> ensureExecutable(String path) async {
    try {
      if (Platform.isAndroid) {
        await const MethodChannel('com.dsplayer/kernel_plugin')
            .invokeMethod('chmod', {'path': path, 'mode': 448}); // 0o700
      } else if (Platform.isLinux) {
        await Process.run('chmod', <String>['700', path]);
      }
    } catch (e) {
      debugPrint('[binary] chmod failed: $e');
    }
  }

  // ============ 配置 ============

  /// 读用户配置；config.json 缺失时从包默认值派生（不落盘，首次保存才写）
  static Future<BinaryConfig> loadConfig(String name,
      {BinaryPluginInfo? info}) async {
    final meta = info ?? await _infoOf(name);
    final dir = await pluginDir(name);
    final f = File('${dir.path}/config.json');
    final raw = f.existsSync() ? f.readAsStringSync() : null;
    return BinaryConfig.parse(raw, fallback: meta);
  }

  static Future<void> saveConfig(String name, BinaryConfig c) async {
    final dir = await pluginDir(name);
    dir.createSync(recursive: true);
    await File('${dir.path}/config.json')
        .writeAsString(const JsonEncoder.withIndent('  ').convert(c.toJson()),
            flush: true);
  }

  static Future<BinaryPluginInfo> _infoOf(String name) async {
    final dir = await pluginDir(name);
    final f = File('${dir.path}/plugin.json');
    final info = BinaryPluginInfo.parse(f.existsSync() ? f.readAsStringSync() : null);
    if (info == null) {
      throw const FormatException('插件不存在或 plugin.json 非法');
    }
    return info;
  }

  // ============ 状态查询 ============

  static BinaryPluginStatus statusOf(String name) =>
      _handles[name]?.status ?? BinaryPluginStatus.stopped;

  static int? pidOf(String name) => _handles[name]?.pid;

  static int? portOf(String name) => _handles[name]?.port;

  /// 已安装且启用插件的配置端口清单（PortReaper 对账/快捷清理用，
  /// 2026-09-27）：运行中/starting 的排除——自己管理中的端口占用是
  /// 合法态，绝不可当异常清杀。[includeRunning] = true 供「强杀全部」
  /// 取全集（含运行中端口，2026-10-13）
  static Future<List<({String kind, String name, int port})>>
      configuredPorts({bool includeRunning = false}) async {
    final out = <({String kind, String name, int port})>[];
    for (final info in _scanCache.isEmpty ? await scan() : _scanCache) {
      if (!Pref.binaryPluginEnabled(info.name)) continue;
      if (!includeRunning &&
          statusOf(info.name) != BinaryPluginStatus.stopped) {
        continue;
      }
      final config = await loadConfig(info.name, info: info);
      final port = info.resolvePort(config.params);
      if (port != null) {
        out.add((kind: 'plugin', name: info.displayTitle, port: port));
      }
    }
    return out;
  }

  static String? exitNoteOf(String name) => _handles[name]?.exitNote;

  static String? lastErrorOf(String name) => _handles[name]?.lastError;

  /// 内存环形日志快照（≤500 行，带时间戳前缀）
  static List<String> logsOf(String name) =>
      List.unmodifiable(_handleOf(name).logs);

  static void clearLogs(String name) => _handleOf(name).logs.clear();

  // ============ 启停 ============

  /// 启动：config 合成 → 端口预检 → Process.start（不经 shell）→ 探活。
  /// 失败抛异常（文案已用户可读），进程不拉起；状态机回 stopped。
  static Future<void> start(String name) async {
    final h = _handleOf(name);
    if (h.status == BinaryPluginStatus.starting ||
        h.status == BinaryPluginStatus.running) {
      throw '服务已在运行';
    }
    final info = await _infoOf(name);
    final dir = await pluginDir(name);
    final platform = BinaryPluginInfo.platformKey();
    final binRel = platform == null ? null : info.resolveBinary(platform);
    if (binRel == null) {
      throw '插件未声明当前平台的二进制';
    }
    // 落盘恒在 bin/ 下；包根兜底（手工放置的裸布局）
    var binPath = '${dir.path}/bin/$binRel';
    if (!File(binPath).existsSync()) binPath = '${dir.path}/$binRel';
    if (!File(binPath).existsSync()) {
      throw '二进制文件缺失，请重新导入插件包';
    }
    final config = await loadConfig(name, info: info);
    final port = info.resolvePort(config.params);
    if (port != null && await portBusy(port)) {
      throw '端口 $port 已被占用，请修改启动参数或释放端口后重试';
    }
    await ensureExecutable(binPath);

    final env = <String, String>{
      ...info.env,
      ...config.env,
      'DS_PLUGIN_DIR': dir.path,
    };
    if (Platform.isWindows) {
      // Windows 运行时必需项透传：白名单语义不变（不放全量父环境），只补
      // 子进程运行时硬需求——**SYSTEMROOT 缺失会让 Go/部分 C 程序秒退
      // exit 0**（crypto/net 初始化失败；2026-10-10 mediaProxy-win 实锤：
      // banner 打完 3ms 内干净退出，补 SYSTEMROOT 即活）；TEMP/TMP 供
      // 子进程临时文件操作，缺省也常炸
      for (final k in const ['SYSTEMROOT', 'TEMP', 'TMP']) {
        final v = Platform.environment[k];
        if (v != null && v.isNotEmpty) env.putIfAbsent(k, () => v);
      }
    }
    final args = splitArgs(config.params);
    h
      ..status = BinaryPluginStatus.starting
      ..exitNote = null
      ..lastError = null
      ..port = port
      ..manualStop = false;
    _log(h, '[start] spawn bin/$binRel ${config.params}'.trim());
    _emit(h, 'start', 'spawn bin/$binRel');

    Process proc;
    try {
      proc = await Process.start(
        binPath,
        args,
        environment: env,
        workingDirectory: dir.path,
        // 白名单式 env：不继承宿主全量环境（设计 §八）
        includeParentEnvironment: false,
      );
    } catch (e) {
      h
        ..status = BinaryPluginStatus.stopped
        ..lastError = '$e';
      _log(h, '[error] spawn failed: $e');
      _emit(h, 'error', '$e');
      rethrow;
    }
    h
      ..proc = proc
      ..pid = proc.pid;
    _log(h, '[proc] pid=${proc.pid}');

    proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) => _log(h, line));
    proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) => _log(h, line));

    unawaited(proc.exitCode.then((code) {
      h
        ..proc = null
        ..pid = null;
      // 手动停止 / 优雅退出 → stopped；异常退出 → crashed
      final next = (h.manualStop || code == 0)
          ? BinaryPluginStatus.stopped
          : BinaryPluginStatus.crashed;
      if (next == BinaryPluginStatus.crashed) {
        h.exitNote = '退出码 $code';
      }
      h.status = next;
      _log(h, '[proc] exited ($code)');
      _emit(h, 'exit', '进程退出（$code）');
    }));

    // 探活：声明 healthCheck → 最多 6 轮（首轮 0.5s + 5×3s ≈ 15.5s）；
    // 未声明 → 1s 存活即 running
    if (info.hasHealthCheck) {
      var healthy = false;
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(
            Duration(milliseconds: i == 0 ? 500 : 3000));
        if (h.manualStop || h.pid == null) break; // 已停/已退出
        healthy = await probeHealth(
          type: info.healthType!,
          path: info.healthPath,
          port: port ?? 0,
          timeoutMs: info.healthTimeoutMs,
        );
        _log(h,
            '[health] ${info.healthType} 127.0.0.1:${port ?? '-'}${info.healthPath} → ${healthy ? 'OK' : 'no'}');
        if (healthy) break;
      }
      if (h.pid == null) return; // 探活期间进程已退出（exit 回调已定状态）
      h.status = healthy
          ? BinaryPluginStatus.running
          : BinaryPluginStatus.unhealthy;
    } else {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (h.pid == null) return;
      h.status = BinaryPluginStatus.running;
    }
    _log(h, '[state] ${h.status.name}${port != null ? ' · port $port' : ''}');
    _emit(h, 'status', binaryStatusText(h.status));
  }

  /// 单次探活：http GET（有响应即健康，状态码不限）/ tcp 连通
  static Future<bool> probeHealth({
    required String type,
    required String path,
    required int port,
    int timeoutMs = 3000,
  }) async {
    if (port <= 0) return false;
    try {
      if (type == 'tcp') {
        final s = await Socket.connect('127.0.0.1', port,
            timeout: Duration(milliseconds: timeoutMs));
        s.destroy();
        return true;
      }
      final client =
          AppHttpClient.create(connectionTimeout: Duration(milliseconds: timeoutMs));
      try {
        final rq = await client
            .getUrl(Uri.parse('http://127.0.0.1:$port$path'))
            .timeout(Duration(milliseconds: timeoutMs));
        final resp =
            await rq.close().timeout(Duration(milliseconds: timeoutMs));
        await resp.listen(null).cancel();
        return true; // 有响应即健康（404 也证明服务在）
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      return false;
    }
  }

  /// 停止：SIGTERM 优雅等待 3s，超时 SIGKILL
  static Future<void> stop(String name) async {
    final h = _handles[name];
    if (h == null || h.proc == null) {
      if (h != null && h.status != BinaryPluginStatus.stopped) {
        h.status = BinaryPluginStatus.stopped;
        _emit(h, 'status', binaryStatusText(BinaryPluginStatus.stopped));
      }
      return;
    }
    h.manualStop = true;
    final proc = h.proc!
      ..kill();
    try {
      await proc.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
      try {
        await proc.exitCode.timeout(const Duration(seconds: 2));
      } catch (_) {
        // SIGKILL 后等待 exitCode 超时：kill 已发即达目的，后续状态由
        // exit 回调统一收口
      }
    } catch (_) {
      // 等待 exitCode 抛非超时异常（进程已死句柄失效）：视为已停止
    }
    h
      ..proc = null
      ..pid = null
      ..status = BinaryPluginStatus.stopped;
    _log(h, '[proc] stopped');
    _emit(h, 'status', binaryStatusText(BinaryPluginStatus.stopped));
  }

  static Future<void> restart(String name) async {
    await stop(name);
    await start(name);
  }

  /// 模拟外部强杀（DebugAutomation kill9 通道）：SIGKILL 且不走 manualStop
  /// 标记 → exit 回调按信号死亡落 crashed，验收状态机用
  static bool killHard(String name) {
    final h = _handles[name];
    final pid = h?.pid;
    if (pid == null || h?.proc == null) return false;
    return Process.killPid(pid, ProcessSignal.sigkill);
  }

  /// 应用退出钩子：全部 stop（Go 服务无子进程树，kill 即净）
  static Future<void> stopAll() async {
    for (final name in _handles.keys.toList()) {
      try {
        await stop(name);
      } catch (e) {
        // 批量退出钩子：单个 stop 失败不能中断其余插件停止，留痕排障
        debugPrint('[binary] $name stopAll 停止失败: $e');
      }
    }
  }

  /// 网关启动钩子：遍历 autoStart 且启用的插件依次 start。
  /// 失败 toast + 徽标（卡片 lastError），不阻塞网关。
  static Future<void> autoStartAll() async {
    for (final info in _scanCache.isEmpty ? await scan() : _scanCache) {
      if (!Pref.binaryPluginEnabled(info.name)) continue;
      final config = await loadConfig(info.name, info: info);
      if (!config.autoStart) continue;
      if (statusOf(info.name) != BinaryPluginStatus.stopped) continue;
      try {
        await start(info.name);
      } catch (e) {
        _handleOf(info.name).lastError = '$e';
        _emit(_handleOf(info.name), 'error', '$e');
        // 网关启动早于 runApp 的场景 SmartDialog 可能未就绪：静默兜底，
        // 徽标/卡片仍能看到失败态
        try {
          SmartDialog.showToast('${info.displayTitle} 自启失败：$e');
        } catch (_) {
          // SmartDialog 未就绪（网关早于 runApp）时的静默兜底：徽标/卡片
          // 已有 lastError 失败态可看
        }
      }
    }
  }

  // —— 端口冲突预检：ServerSocket.bind 试探，立即释放（服务管理器同用）——
  /// 双栈探测：IPv4/IPv6 loopback 任一被占即视为占用。只探 IPv4 会漏掉
  /// IPv6-only 监听者（2026-10-10 drpys 5757 实锤：外部占用者绑 IPv6 →
  /// 预检放行 → 子进程 EADDRINUSE 反复重启，原因只进 run.log）。
  /// IPv6 栈不存在的环境（bind 报 EADDRNOTAVAIL 族）按该栈空闲处理
  static Future<bool> portBusy(int port) async {
    for (final addr in [
      InternetAddress.loopbackIPv4,
      InternetAddress.loopbackIPv6,
    ]) {
      ServerSocket? s;
      try {
        s = await ServerSocket.bind(addr, port);
      } on SocketException catch (e) {
        // EADDRNOTAVAIL：该地址族在本机不可用（Win 10049/Linux 99/mac 49）
        const familyUnavailable = {10049, 99, 49};
        final code = e.osError?.errorCode;
        if (code == null || !familyUnavailable.contains(code)) {
          // bind 失败≠真占用：Dart bind 不设 SO_REUSEADDR，探活连接残留
          // 的 TIME_WAIT 也会 EADDRINUSE（沙盒 httpd 实锤：tcp 表无监听、
          // nc 带 REUSEADDR 能 bind，Dart bind 报占用）。connect 复核：
          // 能连上才是真有服务在听；连接拒绝 = TIME_WAIT 假阳性放行
          if (await _connectable(addr, port)) return true;
        }
      } finally {
        await s?.close();
      }
    }
    return false;
  }

  /// connect 复核：目标端口真有 LISTENER 时连通（本机 RST/超时都算不通）
  static Future<bool> _connectable(InternetAddress addr, int port) async {
    try {
      final s = await Socket.connect(addr, port,
          timeout: const Duration(milliseconds: 800));
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  static void _log(_BinaryPluginHandle h, String line) {
    final clean = line.trimRight();
    if (clean.isEmpty) return;
    final stamped = '${LogRecord.formatTime(DateTime.now())} $clean';
    h.logs.addFirst(stamped);
    while (h.logs.length > 500) {
      h.logs.removeLast();
    }
    _appendRunLog(h.name, stamped);
  }

  /// run.log 落盘（256KB 滚动截断；IO 失败静默——日志通道不能反噬主流程）
  static void _appendRunLog(String name, String line) {
    unawaited(() async {
      try {
        final dir = await pluginDir(name);
        final f = File('${dir.path}/run.log');
        if (f.existsSync() && f.lengthSync() > 256 * 1024) {
          await f.writeAsString('');
        }
        await f.writeAsString('$line\n', mode: FileMode.append);
      } catch (_) {
        // 日志落盘失败静默：日志通道不能反噬插件主流程
      }
    }());
  }

  static void _emit(_BinaryPluginHandle h, String kind, String message) {
    if (!_events.isClosed) {
      _events.add(BinaryPluginEvent(h.name, kind, message, DateTime.now()));
    }
  }
}

class _BinaryPluginHandle {
  final String name;
  BinaryPluginStatus status = BinaryPluginStatus.stopped;
  Process? proc;
  int? pid;
  int? port;
  String? exitNote;
  String? lastError;
  bool manualStop = false;
  final ListQueue<String> logs = ListQueue();

  _BinaryPluginHandle(this.name);
}
