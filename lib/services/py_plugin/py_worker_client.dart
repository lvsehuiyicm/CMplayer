import 'dart:async';
import 'dart:collection';
import 'dart:convert' show jsonEncode, utf8, LineSplitter, Utf8Decoder;
import 'dart:io';

import 'package:crypto/crypto.dart' show md5;
import 'package:flutter/foundation.dart';

import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/services/binary_plugin/py_runtime.dart';
import 'package:ds_player/services/infra/port_reaper.dart' show PortReaper;
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart'
    show PyPluginException;
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';

/// PC 端 py 源执行 worker 客户端（docs/plugin/PC-PY-EXEC-DESIGN.md §5.2/§六）。
///
/// Windows 专属通道：把 python-win 包内的常驻 HTTP worker（127.0.0.1，端口段
/// 57591~57610 探测递补）适配成 PyPluginManager 的引擎契约。Android 路径永不
/// 进入本类（平台分叉收敛在 PyPluginManager，§5.3）。
///
/// 端口两步走（§5.2 评审定稿）：先全段收养扫描（残留 worker ping 命中即复用，
/// 严格单实例），无命中才从段头 bind 试探选口 spawn。端口不持久化——每次启动
/// 重扫即可，残留 worker 靠收养扫描自然归位。
abstract final class PyWorkerClient {
  /// python-win 包实体名（插件卡开关消费；PyRuntime.locate 经
  /// matchesRuntimeRole 双形态互认，不受本常量影响）
  static const pluginName = 'python-win';

  /// 候选端口段（与 5757 drpys / 5758 PyT4 / 9978 网关 / 57574 mediaProxy
  /// 错开起步；运行期动态递补，不持久化）
  static const portStart = 57591;
  static const portEnd = 57610;

  /// worker 身份标识（/ping 响应 role 字段，收养扫描判定依据）
  static const workerRole = 'dsplayer-py-worker';

  static Process? _proc;
  static int? _activePort;
  static bool _running = false;
  static Future<String?>? _starting;
  static final ListQueue<String> _logs = ListQueue();
  static Map<String, dynamic>? _pingInfo;

  /// /ping 缓存的版本信息（python = CPython 版本、engine = manager 引擎版本）
  static String? get pythonVersion => _pingInfo?['python']?.toString();
  static String? get engineVersion => _pingInfo?['engine']?.toString();
  static bool get isRunning => _running;
  static int? get activePort => _activePort;

  static void _log(String line) {
    final clean = line.trimRight();
    if (clean.isEmpty) return;
    final now = DateTime.now();
    final ts = '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';
    _logs.addFirst('$ts $clean');
    while (_logs.length > 500) {
      _logs.removeLast();
    }
  }

  /// 运行日志快照（≤500 行，诊断导出用，对齐 BinaryPluginManager.logsOf 形态）
  static List<String> logsOf() => List.unmodifiable(_logs);

  /// 确保 worker 进程在跑（单飞）。成功返回 null，失败返回用户可读原因
  /// （对齐 PyPluginManager.ensureBound 的返回语义）。开关检查在状态标志之前
  /// （停用后已在跑的 worker 也要拒绝后续调用，Android 同款语义）。
  static Future<String?> ensureStarted() async {
    final gate = gateFn();
    if (gate != null) return gate;
    if (_running) return null;
    return _starting ??= _doStart().whenComplete(() => _starting = null);
  }

  static Future<String?> _doStart() async {
    final rt = await locateFn();
    if (rt == null) {
      return '未安装 Python 运行时（python-win）';
    }
    final workerScript = '${rt.dir.path}/bin/py_worker_server.py';
    if (!File(workerScript).existsSync()) {
      return 'python-win 包缺少 worker 脚本（bin/py_worker_server.py），请更新插件';
    }
    // 步骤 1：收养扫描（先于一切 spawn，严格单实例——否则残留 worker 在段内
    // 后段、前段端口空闲时会直接 spawn 出双 worker 泄漏）。带引擎指纹版本
    // 检查：插件升级后残留的旧 worker 引擎不匹配时不收养（换口起新，旧
    // 进程泄漏到手动清理——比用错版本引擎好；1.1.5 slot 修复实测踩到）
    final adopted = await scanAdoptable(
        expectedEngineMd5: _expectedEngineMd5(rt));
    if (adopted != null) {
      _activePort = adopted;
      _running = true;
      _log('[adopt] 残留 worker 收养 127.0.0.1:$adopted');
      final info = await ping();
      if (info != null) _pingInfo = info;
      return null;
    }
    // 步骤 2：选口 spawn——v4 loopback bind 试探（不用 BinaryPluginManager
    // portBusy 的双栈语义：worker 恒绑 v4 loopback，v6 被占不影响），第一个
    // 成功口即选定
    int? port;
    for (var p = portStart; p <= portEnd; p++) {
      if (await canBindFn(p)) {
        port = p;
        break;
      }
    }
    if (port == null) {
      return '$portStart~$portEnd 端口段均被占用，请释放后重试';
    }
    Process proc;
    try {
      proc = await spawnFn(
          rt.pythonBin, [workerScript, '--port', '$port'], rt.dir.path);
    } catch (e) {
      _log('[error] spawn failed: $e');
      return 'Python worker 启动失败：$e';
    }
    _proc = proc;
    _activePort = port;
    _log('[start] spawn pid=${proc.pid} port=$port');
    proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_log);
    proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_log);
    unawaited(proc.exitCode.then((code) {
      _log('[proc] exited ($code)');
      // restart 换代后旧进程的退出不得复位新一代状态
      if (_proc == proc) {
        _proc = null;
        _running = false;
      }
    }));
    // 探活 6 轮（首轮 500ms + 5×3s，对齐 BinaryPluginManager 节奏）
    var healthy = false;
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration(milliseconds: i == 0 ? 500 : 3000));
      if (_proc != proc) return 'worker 探活期间进程退出';
      healthy = await probePingFn(port) != null;
      if (healthy) break;
    }
    if (!healthy) {
      await _killWorker();
      _activePort = null;
      return 'Python worker 启动超时（/ping 无响应）';
    }
    _running = true;
    final info = await ping();
    if (info != null) _pingInfo = info;
    _log('[state] running port=$port');
    return null;
  }

  /// 端口段收养扫描：逐口 GET /ping，命中 worker role **且引擎指纹匹配**才
  /// 返回该端口（[expectedEngineMd5] null = 跳过指纹检查，兼容旧包/读不
  /// 到包内 manager.py 的异常场景）。指纹不匹配的旧 worker 视同不可收养。
  @visibleForTesting
  static Future<int?> scanAdoptable({String? expectedEngineMd5}) async {
    for (var p = portStart; p <= portEnd; p++) {
      final info = await probePingFn(p);
      if (info == null) continue;
      if (expectedEngineMd5 != null &&
          (info['engine_md5']?.toString() ?? '') != expectedEngineMd5) {
        _log('[adopt] 127.0.0.1:$p 引擎指纹不匹配（旧版残留），不收养');
        continue;
      }
      return p;
    }
    return null;
  }

  /// 包内引擎指纹（bin/engine/manager.py 的 md5）。null = 不可读（异常
  /// 场景跳过收养版本检查）
  static String? _expectedEngineMd5(PyRuntimeInfo rt) {
    try {
      final f = File('${rt.dir.path}/bin/engine/manager.py');
      if (!f.existsSync()) return null;
      return md5.convert(f.readAsBytesSync()).toString();
    } catch (_) {
      return null;
    }
  }

  // ============ 调用（§六协议） ============

  /// 引擎调用统一入口：返回 envelope JSON 字符串（对齐 PyPluginManager
  /// _callRaw 的返回契约）。连接失败（worker 进程死亡/端口漂移）→ 重启
  /// worker 一次 → 重试一次 → 仍失败抛 PyPluginException（对齐 NOT_BOUND
  /// 重试语义）；单请求超时由调用方已有的 .timeout 承担，此处不叠。
  static Future<String> callRaw(String method, Map<String, dynamic> args) =>
      callRawFn(method, args);

  @visibleForTesting
  static Future<String> Function(String method, Map<String, dynamic> args)
      callRawFn = _callRawDefault;

  static Future<String> _callRawDefault(
      String method, Map<String, dynamic> args) async {
    final err = await ensureStarted();
    if (err != null) throw PyPluginException(err);
    try {
      return await _postMethod(method, args);
    } on SocketException catch (_) {
      // 连接拒绝/进程死亡 → 走重启重试
    } on HttpException catch (_) {}
    _log('[retry] $method 连接失败，重启 worker 重试');
    await restart();
    final err2 = await ensureStarted();
    if (err2 != null) throw PyPluginException(err2);
    try {
      return await _postMethod(method, args);
    } on SocketException catch (e) {
      throw PyPluginException('Python worker 连接失败：$e');
    } on HttpException catch (e) {
      throw PyPluginException('Python worker 连接失败：$e');
    }
  }

  static Future<String> _postMethod(
      String method, Map<String, dynamic> args) async {
    final port = _activePort;
    if (port == null) throw PyPluginException('Python worker 未运行');
    if (method == 'ping') {
      final info = await ping();
      return jsonEncode(info ?? {'success': false, 'error': 'ping 无响应'});
    }
    final (route, body) = _routeOf(method, args);
    try {
      final req = await _client
          .postUrl(Uri.parse('http://127.0.0.1:$port$route'))
          .timeout(const Duration(seconds: 10));
      req.headers.set(HttpHeaders.contentTypeHeader,
          'application/json; charset=utf-8');
      req.add(utf8.encode(jsonEncode(body)));
      final res = await req.close();
      return await res.transform(const Utf8Decoder(allowMalformed: true)).join();
    } on SocketException {
      // worker 死亡/重启换口：keep-alive 池里的旧连接失效——丢弃旧客户端
      // 重建（连接池按 client 隔离），异常上抛走 callRaw 的重启重试链
      _resetClient();
      rethrow;
    }
  }

  /// 长连接复用客户端（1.2.1 性能改造）：此前每调用 create()+close(force)
  /// 每请求新建 TCP 连接（127.0.0.1 握手也是固定开销）——单例 HttpClient
  /// 复用 keep-alive 连接；worker 重启后由 SocketException 分支重建
  static HttpClient _client = AppHttpClient.create();

  static void _resetClient() {
    try {
      _client.close(force: true);
    } catch (_) {}
    _client = AppHttpClient.create();
  }

  /// method → (路由, body) 映射（§六协议表；路由名与 Kotlin AIDL 方法语义
  /// 一一对应，snake_case）
  static (String, Map<String, dynamic>) _routeOf(
      String method, Map<String, dynamic> args) {
    switch (method) {
      case 'loadSource':
        return ('/load_source', {'path': args['path']});
      case 'call':
        return ('/call', args);
      case 'unloadSource':
        return ('/unload_source', {'key': args['key']});
      case 'setConfigAuth':
        // PC worker 的 requests 自带 userinfo 认证；记账注入走同一
        // http_pool 接口（worker 侧 /set_config_auth 桩，未实现时
        // applyConfigAuth 静默消费失败）
        return ('/set_config_auth',
            {'host': args['host'], 'header': args['header']});
      case 'setFsGuardMode':
        // PC 无 fs_guard 概念，worker 返回 success 桩（applyFsGuardMode 静默消费）
        return ('/set_fs_guard', {'mode': args['mode']});
      default:
        throw PyPluginException('Python worker 不支持的方法：$method');
    }
  }

  /// 顶层 ping（版本信息采集）；连接失败返回 null 不抛（收养扫描与探活共用
  /// probePingFn，本方法供状态展示与重启后刷新）
  static Future<Map<String, dynamic>?> ping() async {
    final port = _activePort;
    if (port == null) return null;
    final info = await probePingFn(port);
    if (info != null) _pingInfo = info;
    return info;
  }

  // ============ 生命周期 ============

  /// 杀进程 + 复位状态（pip 装卸 / python-win 覆盖安装前调用——worker 锁着
  /// 插件 bin/，停了才能删旧产物；下次调用 ensureStarted 自动拉起新包
  /// worker）。本会话 spawn 的进程直接持句柄 kill；**收养态**（app 重启后
  /// ping 收养的残留 worker，无句柄）按端口找 PID kill——否则杀不掉、
  /// bin/ 锁不解除（覆盖安装又撞 errno 5）。
  static Future<void> restart() async {
    await _killWorker();
    _running = false;
    _activePort = null;
  }

  /// app 退出清算（shell_page 退出链 / debug_automation exit action）：
  /// kill 常驻进程。窗口直关 X 等未走清算的路径靠下次启动的收养扫描兜底。
  static Future<void> shutdown() async {
    await _killWorker();
    _running = false;
    _activePort = null;
    _pingInfo = null;
    _logs.clear();
  }

  static Future<void> _killWorker() async {
    final p = _proc;
    _proc = null;
    if (p != null) {
      p.kill();
      try {
        await p.exitCode.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        p.kill(ProcessSignal.sigkill);
        // SIGKILL 后退出码等待超时：kill 已发即达目的
      } catch (_) {}
      return;
    }
    // 收养态：无句柄，按监听端口找 PID kill（Windows netstat；POSIX
    // /proc。端口是收养时 ping 通 worker role 的，误杀面收敛）
    final port = _activePort;
    if (port == null || !_running) return;
    await killPortOwnerFn(port);
  }

  /// 杀掉监听 [port] 的残留 worker 进程，确认端口释放（进程终止即监听
  /// socket 关闭）。复用 PortReaper 的端口→PID 解析；非 Windows 平台
  /// py worker 本就不存在，恒成功。
  static Future<void> _defaultKillPortOwner(int port) async {
    if (!Platform.isWindows) return;
    for (var i = 0; i < 3; i++) {
      final pids = await PortReaper.listenerPids(port);
      if (pids.isEmpty) return;
      for (final p in pids) {
        if (p == pid) continue; // 永不杀自己
        Process.killPid(p, ProcessSignal.sigterm);
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  // ============ 默认实现（测试经下方注入点替换） ============

  static Future<Map<String, dynamic>?> _defaultProbePing(int port) async {
    final client = AppHttpClient.create(connectionTimeout: const Duration(milliseconds: 800));
    try {
      final rq = await client
          .getUrl(Uri.parse('http://127.0.0.1:$port/ping'))
          .timeout(const Duration(milliseconds: 800));
      final res = await rq.close().timeout(const Duration(milliseconds: 800));
      final text =
          await res.transform(const Utf8Decoder(allowMalformed: true)).join();
      final v = JsonUtils.parse(text);
      if (v is Map && v['role'] == workerRole) {
        return Map<String, dynamic>.from(v);
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> _defaultCanBindV4(int port) async {
    ServerSocket? s;
    try {
      s = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
      return true;
    } on SocketException {
      return false;
    } finally {
      await s?.close();
    }
  }

  static String? _defaultGate() {
    if (!Pref.binaryPluginEnabled(pluginName)) {
      return 'Python 运行时（python-win）插件已停用';
    }
    return null;
  }

  static Future<Process> _defaultSpawn(
      String exe, List<String> args, String workDir) {
    // includeParentEnvironment: true——Windows 父环境继承安全（OneShotRunner
    // 同款）；embeddable _pth 隔离忽略 PYTHONPATH，spawn 不传它（§5.1）
    return Process.start(exe, args,
        workingDirectory: workDir, includeParentEnvironment: true);
  }

  // ============ 测试注入点（生产恒默认实现，勿在业务代码触碰） ============

  @visibleForTesting
  static Future<PyRuntimeInfo?> Function() locateFn = PyRuntime.locate;
  @visibleForTesting
  static Future<Map<String, dynamic>?> Function(int port) probePingFn =
      _defaultProbePing;
  @visibleForTesting
  static Future<bool> Function(int port) canBindFn = _defaultCanBindV4;
  @visibleForTesting
  static Future<Process> Function(String exe, List<String> args, String workDir)
      spawnFn = _defaultSpawn;
  @visibleForTesting
  static String? Function() gateFn = _defaultGate;
  @visibleForTesting
  static Future<void> Function(int port) killPortOwnerFn =
      _defaultKillPortOwner;

  /// 测试状态注入（静态类跨用例隔离用）
  @visibleForTesting
  static void debugInject({int? port, bool running = false}) {
    _activePort = port;
    _running = running;
  }

  /// 测试状态复位（同时恢复全部默认注入实现）
  @visibleForTesting
  static void debugReset() {
    _proc = null;
    _activePort = null;
    _running = false;
    _starting = null;
    _pingInfo = null;
    _logs.clear();
    locateFn = PyRuntime.locate;
    probePingFn = _defaultProbePing;
    canBindFn = _defaultCanBindV4;
    spawnFn = _defaultSpawn;
    gateFn = _defaultGate;
    callRawFn = _callRawDefault;
    killPortOwnerFn = _defaultKillPortOwner;
  }
}
