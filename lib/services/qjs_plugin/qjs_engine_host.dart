import 'dart:async' show Completer, Future;
import 'dart:convert' show base64Encode, jsonDecode, jsonEncode, utf8;
import 'dart:isolate' show Isolate, ReceivePort, SendPort;
import 'dart:io'
    show Directory, File, FileSystemEntity, FileSystemEntityType, Platform;

import 'package:ds_player/models/t4/t4.dart' show T4Site;
import 'package:ds_player/services/drpy3/drpy3_worker.dart'
    show Drpy3WorkerConfig, drpy3WorkerMain;
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/qjs_plugin/engine_log_drain.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter/widgets.dart'
    show WidgetsFlutterBinding, runApp, SizedBox;

/// `:qjs` 引擎进程的 Dart 入口（docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md
/// §3.1）。
///
/// 由 `QjsEngineService`（android:process=":qjs"）以 headless FlutterEngine
/// 引导：本函数不起实际界面，只注册 MethodChannel 指令监听，把主进程经
/// Binder 转发的指令落到本进程内的执行层。
///
/// **执行层零改动**：[QjsRunnerPool] 与 `qjsWorkerMain` / tvbox_core 原样复用
/// ——本进程内跑的还是那套 isolate worker，只是它现在处于 `:qjs` 进程而非
/// 宿主主进程。执行栈对宿主环境的全部依赖收敛为 [QjsSpawnConfig] 的六个值，
/// 由主进程解析后经 IPC 注入（引擎进程没有 MethodChannel 插件注册，
/// `QjsPluginManager.resolveLibPath` 等在此不可用）。
///
/// Phase A：通道 + 就绪握手 + bootstrap。
/// Phase B（本文件现状）：openSession / call / closeSession 接入 pool。
/// Phase C：proxy（大载荷文件中转）+ eval（agent）。
/// 引擎进程启动实现。
///
/// **入口函数本体在 root library**（`lib/main.dart` 的 `qjsMain`）——Flutter 解析
/// entrypoint 只在 root library 查顶层函数（Dart_RootLibrary + Dart_GetClosure），
/// 把 `@pragma('vm:entry-point')` 的函数定义在本库会报
/// "Could not resolve main entrypoint function"、永不执行（2026-09-20 模拟器实锤）。
void runQjsEngine() {
  WidgetsFlutterBinding.ensureInitialized();
  QjsEngineHost().install();
  // headless engine 不渲染 UI，但需保持 root isolate 存活以持续分发方法调用
  runApp(const SizedBox.shrink());
}

/// 引擎进程侧主机：持有与主进程的 MethodChannel，接受指令。
class QjsEngineHost {
  static const channel = MethodChannel('com.dsplayer/qjs_engine');

  /// 宿主注入的配置（bootstrap 传入；引擎进程不调 path_provider）
  Map<String, dynamic>? config;

  int _pid = -1;

  int get pid => _pid;

  /// 每个源的 spawn 配置（宿主解析后随 openSession 注入）
  final _siteConfigs = <String, QjsSpawnConfig>{};

  /// 每个源 openSession 时的 ext（宿主已预取为内容形态）
  final _siteExts = <String, String>{};

  void install() {
    _pid = _readPid();
    // 关键接线：把注入钩子挂到 QjsRunnerPool —— 本进程内 pool 的 spawn 不再
    // 调 QjsPluginManager（无插件注册），改用宿主注入的配置
    QjsRunnerPool.injectSpawnConfig =
        (site) => _siteConfigs[site.key] ?? _fallbackConfig(site);
    // 容量兜底（bootstrap 带宿主 Pref 值后覆盖）：本进程无 Hive，不能读 Pref
    QjsRunnerPool.injectMaxIdle = 8;
    // 诊断日志捎带（2.2.35）：本进程内 pool 的 `[http]` 行经此钩子攒进
    // _logDrain，随下次 `call` 响应回主进程。主进程不跑本入口，钩子只在
    // 引擎进程生效。
    QjsRunnerPool.injectLogSink = _logDrain.add;
    channel.setMethodCallHandler(_onCall);
    channel.invokeMethod('ready', {
      'pid': _pid,
      'platform': Platform.operatingSystem,
    });
  }

  /// 兜底配置（宿主未注入时）：仅用于诊断，实际调用必然失败并报明确错误
  QjsSpawnConfig _fallbackConfig(T4Site site) => QjsSpawnConfig(
        libPath: '',
        cacheDir: '${config?['cacheRoot'] ?? ''}/${site.key}',
        proxyBaseUrl: '',
        api: site.api,
      );

  /// 读 /proc/self/stat 首字段即 pid（dart:io 无 pid API；仅诊断用）
  int _readPid() {
    if (!Platform.isAndroid) return -1;
    try {
      final stat = File('/proc/self/stat').readAsStringSync();
      final sp = stat.indexOf(' ');
      return sp > 0 ? int.tryParse(stat.substring(0, sp)) ?? -1 : -1;
    } catch (_) {
      return -1;
    }
  }

  /// 响应统一序列化为 JSON 字符串（2026-10-15 实锤）：Kotlin 侧
  /// QjsEngineService.invoke 对结果取 `toString()` 经 AIDL String 回传——
  /// 直接返回 Map 会变成 Java `{success=true, ...}` 形态，主进程 JSON 解析
  /// 必失败 → openSession 误判「引擎会话创建失败」→ 整体静默回落进程内
  ///（IPC 从未真正生效的根因）。
  Future<Object?> _onCall(MethodCall call) async {
    final r = await _dispatch(call);
    if (r is Map || r is List) {
      try {
        return jsonEncode(r, toEncodable: (o) => '$o');
      } catch (e) {
        return jsonEncode({'success': false, 'error': 'encode failed: $e'});
      }
    }
    return r;
  }

  Future<Object?> _dispatch(MethodCall call) async {
    switch (call.method) {
      case 'bootstrap':
        final raw = call.arguments;
        // 宿主传的是 JSON 字符串（IQjsEngine.bootstrap(String)），兼容 Map
        config = raw is Map
            ? raw.cast<String, dynamic>()
            : (raw is String && raw.isNotEmpty
                ? (jsonDecode(raw) as Map?)?.cast<String, dynamic>()
                : null);
        final mi = config?['maxIdle'];
        if (mi is int && mi > 0) QjsRunnerPool.injectMaxIdle = mi;
        _log('bootstrap ok: ${config?.keys.join(",") ?? "null"}');
        return {'success': true, 'pid': _pid};

      case 'openSession':
        return _openSession(call.arguments);

      case 'call':
        return _callMethod(call.arguments);

      case 'closeSession':
        return _closeSession(call.arguments);

      case 'proxy':
        return _proxy(call.arguments);

      case 'eval':
        return _eval(call.arguments);

      default:
        return {'success': false, 'error': 'unknown:${call.method}'};
    }
  }

  // ── dr3 worker（drpy3 引擎隔离区，2026-10-15 进程隔离根修）──
  //
  // 主进程 [Drpy3Service] 把 load/call/callDynamic/evict 经通用 IPC 通道
  // 转发进来；本进程内 Isolate.spawn(drpy3WorkerMain)（原主进程 worker
  // 原样复用——引擎池/消息协议/超时语义零改动），全部 QuickjsEngine 跑在
  // 本进程：主进程零 qjs FFI 栈，unwind 重入类 SIGABRT 物理消失（本进程
  // 崩 = 子进程死，主进程 DeathRecipient 感知重绑自愈）。
  // 快照/淘汰/so 过旧等主动消息积压后随下次 dr3Call 响应捎带回主进程
  //（Pref 持久化在主进程侧，见 [_dr3Events]）。
  Isolate? _dr3Worker;
  SendPort? _dr3Send;
  final _dr3Pending = <int, Completer<Object?>>{};
  int _dr3Seq = 0;
  bool _dr3Spawning = false;

  /// dr3 worker 主动消息积压（快照/淘汰/so 过旧）——MethodChannel 只连
  /// 本进程 Kotlin，主进程收不到；改为随每次 dr3Call 响应捎带回传，
  /// 主进程侧消费后落盘（快照延迟到下次调用，可接受——本就是持久化
  /// 优化而非实时语义）
  final _dr3Events = <Map<String, Object?>>[];

  /// 诊断日志捎带（2.2.35）：本进程内 pool 的 `[http]` 行经 `injectLogSink`
  /// 攒到这里，随下次 `call` 响应（`logs` 字段）回主进程（同 `_dr3Events`
  /// 的捎带范式）。主进程侧消费后写进悬浮日志 LogBus。
  final _logDrain = QjsLogDrain();

  Future<Object?> _dr3Call(Object? args) async {
    final m = (args as Map).cast<String, dynamic>();
    final sw = Stopwatch()..start();
    final tag = '${m['op']} ${m['key'] ?? ''}${m['method'] == null ? '' : '.${m['method']}'}';
    try {
      await _ensureDr3Worker(m);
      final send = _dr3Send!;
      final op = m['op']?.toString() ?? '';
      // setGatewayPort：worker 协议对该 op 不回包（纯设置），不进等待
      if (op == 'setGatewayPort') {
        send.send(m);
        return {'success': true};
      }
      final id = _dr3Seq++;
      final c = Completer<Object?>();
      _dr3Pending[id] = c;
      send.send({'id': id, ...m});
      // op 级超时由调用方（Drpy3Service 档位表 LocalSourceLimits）管，
      // 此处不重复包
      final r = await c.future;
      final events = List.of(_dr3Events);
      _dr3Events.clear();
      final encoded = _dr3Encode(r);
      // 大结果走文件中转（2026-10-15 真机实锤：央视频d3 的 proxy 五元组
      // 带整段 TS 字节，base64 后 MB 级，超 Binder 事务缓冲 ~1MB →
      // 「Transaction failed on small parcel」，每段 TS 必挂）。与 qjs
      // proxy 槽文件同款：落 cacheRoot 下文件，响应只带路径，主进程读后即删
      final path = encoded.length > _dr3InlineMax
          ? _dr3WriteTransit(encoded)
          : null;
      return {
        'success': true,
        if (path != null) 'resultPath': path else 'result': encoded,
        if (events.isNotEmpty) 'events': events,
      };
    } on _Dr3WorkerError catch (e) {
      // 源级错误（worker 结构化），error 字段为 JSON 便于主进程还原
      _log('dr3 $tag err ${sw.elapsedMilliseconds}ms: ${e.err['msg'] ?? e.err}');
      return {'success': false, 'error': jsonEncode(e.err)};
    } catch (e, st) {
      _log('dr3 $tag failed ${sw.elapsedMilliseconds}ms: $e');
      return {'success': false, 'error': '$e', 'stack': '$st'};
    }
  }

  /// 结果序列化：Map/List/dynamic 过 jsonEncode；Uint8List（proxy 五元组
  /// 的 body）转 base64 标记对象，主进程侧 [Drpy3Service] 解码——Binder
  /// String 通道不能裸传字节。
  /// Binder 内联上限：超出走文件中转（事务缓冲 ~1MB 进程共享，留足余量）
  static const _dr3InlineMax = 256 * 1024;
  int _dr3TransitSeq = 0;

  /// 大结果落文件（cacheRoot/dr3_transit/），返回路径；写失败返回 null
  /// 退回内联（让 Binder 报错可见，而非静默丢结果）
  String? _dr3WriteTransit(String data) {
    try {
      final root = config?['cacheRoot']?.toString() ?? '';
      if (root.isEmpty) return null;
      final dir = Directory('$root/dr3_transit');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      _dr3TransitSeq = (_dr3TransitSeq + 1) % 1000000;
      final f = File('${dir.path}/r_${_pid}_$_dr3TransitSeq.json')
        ..writeAsStringSync(data, flush: true);
      return f.path;
    } catch (e) {
      _log('dr3 transit write failed: $e');
      return null;
    }
  }

  String _dr3Encode(Object? r) {
    try {
      return jsonEncode(r, toEncodable: (o) =>
          o is List<int> ? {'__bytes64__': base64Encode(o)} : '$o');
    } catch (_) {
      return '$r';
    }
  }

  Future<void> _ensureDr3Worker(Map<String, dynamic> m) async {
    if (_dr3Send != null) {
      // bootstrap 配置更新（libPath/缓存目录随插件升级变化）：网关端口
      // 之外的字段变化忽略（worker 常驻期沿用创建时配置，重启进程生效）
      if (m['op'] == 'setGatewayPort') _dr3Send!.send(m);
      return;
    }
    if (_dr3Spawning) {
      // 并发首调合流：轮询等 spawn 完成（单线程消息循环，简单轮询够用）
      while (_dr3Spawning) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (_dr3Send != null) return;
      throw StateError('dr3 worker 启动失败（见引擎日志）');
    }
    _dr3Spawning = true;
    try {
      final cfg = m['config'];
      final cm = cfg is Map
          ? cfg.cast<String, Object?>()
          : (cfg is String && cfg.isNotEmpty
              ? (jsonDecode(cfg) as Map).cast<String, Object?>()
              : const <String, Object?>{});
      // bundle 经文件中转（AIDL 缓冲上限）：主进程写 transit 文件传路径，
      // 此处读回。读取失败回退空串（worker 装载 bundle 时报明确错误）
      final bundlePath = cm['bundlePath']?.toString() ?? '';
      var bundle = '';
      if (bundlePath.isNotEmpty) {
        try {
          bundle = File(bundlePath).readAsStringSync();
        } catch (e) {
          _log('dr3 bundle transit read failed: $e');
        }
      }
      final ready = ReceivePort();
      final exit = ReceivePort();
      _dr3Worker = await Isolate.spawn(
        drpy3WorkerMain,
        Drpy3WorkerConfig(
          sendPort: ready.sendPort,
          bundleSource: bundle,
          libPath: cm['libPath']?.toString() ?? '',
          fjsVersion: cm['fjsVersion']?.toString() ?? 'dsplayer',
          bytecodeCacheDir: cm['bytecodeCacheDir']?.toString(),
          bytecodeCacheTag: cm['bytecodeCacheTag']?.toString(),
          gatewayPort: cm['gatewayPort'] as int?,
          poolLimit: (cm['poolLimit'] as int?) ?? QjsRunnerPool.maxIdle,
        ),
        debugName: 'drpy3_worker',
        errorsAreFatal: true,
        onExit: exit.sendPort,
        onError: exit.sendPort,
      );
      SendPort? workerPort;
      final sub = ready.listen((raw) {
        if (workerPort != null) {
          _onDr3Message(raw);
          return;
        }
        if (raw is Map && raw['type'] == 'ready') {
          workerPort = raw['port'] as SendPort;
          _dr3Send = workerPort;
        }
      });
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (_dr3Send == null) {
        if (DateTime.now().isAfter(deadline)) {
          sub.cancel();
          throw StateError('dr3 worker 握手超时');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      exit.listen((_) {
        for (final c in _dr3Pending.values) {
          if (!c.isCompleted) c.completeError(StateError('dr3 worker 已退出'));
        }
        _dr3Pending.clear();
        _dr3Worker?.kill();
        _dr3Worker = null;
        _dr3Send = null;
        _log('dr3 worker exited（下次调用重新拉起）');
      });
    } finally {
      _dr3Spawning = false;
    }
  }

  /// worker 回包 + 主动消息（snapshot/evicted/soOutdated → 入积压队列，
  /// 随下次 dr3Call 响应捎带回主进程）。
  void _onDr3Message(dynamic raw) {
    if (raw is! Map) return;
    final type = raw['type'];
    if (type != null) {
      if (_dr3Events.length < 64) {
        // 上限防积压失控（快照大时丢新保旧——快照可再导出）
        _dr3Events.add({
          'type': '$type',
          'key': raw['key']?.toString() ?? '',
          'json': raw['json']?.toString() ?? '',
          'outdated': raw['outdated'] == true,
        });
      }
      return;
    }
    final id = raw['id'];
    if (id is int) {
      final c = _dr3Pending.remove(id);
      if (c == null) return;
      if (raw['ok'] == true) {
        c.complete(raw['result']);
      } else {
        // 结构化错误原样透传（主进程 _deserializeError 还原 Drpy3Exception）
        c.completeError(_Dr3WorkerError(
            (raw['err'] as Map?)?.cast<String, Object?>() ?? const {}));
      }
    }
  }

  /// agent 临时脚本求值（Phase C）：进程内 pool 的 eval 路径原样复用
  /// （eval worker 与源 worker 的 trampoline 互斥逻辑在 pool 内生效）
  Future<Object?> _eval(Object? args) async {
    try {
      final m = (args as Map).cast<String, dynamic>();
      final code = m['code']?.toString() ?? '';
      if (code.isEmpty) return {'success': false, 'error': 'code required'};
      final r = await QjsRunnerPool.instance.evalScript(code);
      return {'success': true, 'result': jsonEncode(r)};
    } catch (e) {
      _log('eval failed: $e');
      return {'success': false, 'error': '$e'};
    }
  }

  /// 开会话：登记该源的 spawn 配置 + 触发 pool 的 init。
  /// 宿主传入的 configJson 是 [QjsSpawnConfig] 的 JSON（含 api/libPath 等）。
  Future<Object?> _openSession(Object? args) async {
    try {
      final m = (args as Map).cast<String, dynamic>();
      // 档位随会话创建注入（本进程无 Hive/Pref；openSession 内的 pool.init
      // 会走 spawn 上限判定）——call/proxy 后续每次再刷，切换即时生效
      final li = m['limit'];
      if (li is int && li >= 0 && li < LocalSourceLimit.values.length) {
        LocalSourceLimits.injectLimit = LocalSourceLimit.values[li];
      }
      final siteKey = m['siteKey']?.toString() ?? '';
      final ext = m['ext']?.toString() ?? '';
      final api = m['api']?.toString() ?? '';
      final cfgRaw = m['config'];
      final cfgMap = cfgRaw is Map
          ? cfgRaw
          : (cfgRaw is String
              ? (jsonDecode(cfgRaw) as Map? ?? const {})
              : const {});
      if (siteKey.isEmpty) {
        return {'success': false, 'error': 'siteKey required'};
      }
      final cfg = QjsSpawnConfig.fromJson(cfgMap);
      _siteConfigs[siteKey] = cfg;
      _siteExts[siteKey] = ext;
      // api 优先取宿主显式传的；缺失则回退 cfg.api（drpy2 bundle 解析结果）
      final effApi = api.isNotEmpty ? api : cfg.api;
      _log('openSession cfg: libPath=${cfg.libPath} cacheDir=${cfg.cacheDir} '
          'api=${effApi.isEmpty ? "<EMPTY>" : effApi} ext=$ext');
      final site =
          T4Site(key: siteKey, name: siteKey, api: effApi, ext: ext);
      await QjsRunnerPool.instance.init(site);
      _log('session opened: $siteKey libPath=${cfg.libPath}');
      return {'success': true, 'sessionKey': siteKey};
    } catch (e) {
      _log('openSession failed: $e');
      return {'success': false, 'error': '$e'};
    }
  }

  /// 六方法分发（SpiderRunner 同构面）。args 为 JSON 数组字符串。
  Future<Object?> _callMethod(Object? args) async {
    // catch 里读不到 try 内声明的 method——dr3 标记放 try 外（失败的 dr3
    // 响应不捎带 `logs`，见下面 catch）。
    var isDr3 = false;
    try {
      final m = (args as Map).cast<String, dynamic>();
      // 本地源限速档位随调用注入（宿主实时值；本进程无 Hive/Pref）——
      // 池内层超时与宿主同档（2026-10-17）
      final li = m['limit'];
      if (li is int && li >= 0 && li < LocalSourceLimit.values.length) {
        LocalSourceLimits.injectLimit = LocalSourceLimit.values[li];
      }
      final siteKey = m['siteKey']?.toString() ?? '';
      final method = m['method']?.toString() ?? '';
      final argsRaw = m['args']?.toString() ?? '[]';
      // dr3 引擎隔离区（Drpy3Service 经通用 call 通道转发）：不走 openSession
      // 登记，必须在会话检查之前分发（否则恒报 unknown session: dr3）
      if (method == 'dr3Call') {
        isDr3 = true;
        return await _dr3Call(argsRaw.isNotEmpty && argsRaw != '[]'
            ? jsonDecode(argsRaw)
            : const <String, dynamic>{});
      }
      final cfg = _siteConfigs[siteKey];
      if (cfg == null) {
        return {'success': false, 'error': 'unknown session: $siteKey'};
      }
      final site = T4Site(
        key: siteKey,
        name: siteKey,
        api: cfg.api,
        // AIDL call 只有 siteKey/method/args 三参，ext 到不了这里——用
        // openSession 登记的内容形态 ext（runner 被 LRU 逐出重建时必需）
        ext: _siteExts[siteKey] ?? '',
      );
      final list = (jsonDecode(argsRaw) as List?) ?? const [];
      final pool = QjsRunnerPool.instance;
      final String result;
      switch (method) {
        case 'home':
          result = await pool.homeContent(site, list.isEmpty || list[0] == true);
        case 'homeVideo':
          result = await pool.homeVideoContent(site);
        case 'category':
          result = await pool.categoryContent(
            site,
            list.isNotEmpty ? '${list[0]}' : '',
            list.length > 1 ? '${list[1]}' : '1',
            list.length > 2 ? list[2] == true : true,
            _extendOf(list.length > 3 ? list[3] : null),
          );
        case 'detail':
          result = await pool.detailContent(
            site,
            (list.isNotEmpty && list[0] is List)
                ? (list[0] as List).map((e) => '$e').toList()
                : list.map((e) => '$e').toList(),
          );
        case 'search':
          result = await pool.searchContent(
            site,
            list.isNotEmpty ? '${list[0]}' : '',
            list.length > 1 ? list[1] == true : false,
            list.length > 2 ? '${list[2]}' : null,
          );
        case 'play':
          result = await pool.playerContent(
            site,
            list.isNotEmpty ? '${list[0]}' : '',
            list.length > 1 ? '${list[1]}' : '',
          );
        case 'action':
          // Spider.action 返回可空（源未实现该动作）
          return attachQjsLogs({
            'success': true,
            'result': await pool.action(
              site,
              list.isNotEmpty ? '${list[0]}' : '',
            ) ??
                '',
          }, _logDrain.drain());
        default:
          return {'success': false, 'error': 'unknown method: $method'};
      }
      return attachQjsLogs(
        {'success': true, 'result': result},
        _logDrain.drain(),
      );
    } catch (e, st) {
      _log('call failed: $e');
      final err = {'success': false, 'error': '$e', 'stack': '$st'};
      // dr3 的响应主进程不消费 `logs`——只给蜘蛛调用（六方法 + action）捎带，
      // 否则行被 drain 掉却没人读。失败的蜘蛛调用也捎带（主进程成功失败都先读日志）。
      return isDr3 ? err : attachQjsLogs(err, _logDrain.drain());
    }
  }

  /// 大载荷通道（Phase C）：proxyLocal 的字节结果经文件中转回主进程。
  /// 一期：把四元组写入 cacheDir/qjs_proxy/slot_N.bin，只回元数据。
  Future<Object?> _proxy(Object? args) async {
    try {
      final m = (args as Map).cast<String, dynamic>();
      // 档位注入同 _callMethod（池内层 proxy 超时同档）
      final li = m['limit'];
      if (li is int && li >= 0 && li < LocalSourceLimit.values.length) {
        LocalSourceLimits.injectLimit = LocalSourceLimit.values[li];
      }
      final siteKey = m['siteKey']?.toString() ?? '';
      final cfg = _siteConfigs[siteKey];
      if (cfg == null) {
        return {'success': false, 'error': 'unknown session: $siteKey'};
      }
      final paramsRaw = m['request'];
      final params = <String, String>{};
      if (paramsRaw is Map) {
        paramsRaw.forEach((k, v) => params['$k'] = '$v');
      } else if (paramsRaw is String && paramsRaw.isNotEmpty) {
        final decoded = jsonDecode(paramsRaw);
        if (decoded is Map) {
          decoded.forEach((k, v) => params['$k'] = '$v');
        }
      }
      final site =
          T4Site(key: siteKey, name: siteKey, api: cfg.api, ext: '');
      final out = await QjsRunnerPool.instance.proxyLocal(site, params);
      if (out == null) {
        return {'success': false, 'error': 'proxy returned null'};
      }
      // out 约定：[status, contentType, bytes, headers?]
      final status = out.isNotEmpty ? out[0] : 200;
      final contentType = out.length > 1 ? out[1] : '';
      final body = out.length > 2 ? out[2] : null;
      final headers = out.length > 3 ? out[3] : null;
      return _writeProxySlot(siteKey, status, contentType, body, headers);
    } catch (e) {
      _log('proxy failed: $e');
      return {'success': false, 'error': '$e'};
    }
  }

  /// 把代理响应写入槽文件，返回元数据（主进程读文件后回写 HttpResponse）。
/// 消费方按 [status, contentType, len, path, headers] 取用。
  /// 每次唯一文件名（主进程读完即删）：网关对 HLS 分段并发发 proxy，
  /// 双槽轮换会在主进程读之前被下一个请求覆盖。
  Object? _writeProxySlot(
      String siteKey, Object? status, Object? contentType, Object? body,
      Object? headers) {
    try {
      final root = config?['cacheRoot']?.toString() ?? '';
      final dirPath = '$root/qjs_proxy';
      // ⚠️ 必须 Directory：旧实现误用 File(...).createSync 建出同名普通
      // 文件，之后所有槽写入报「Not a directory」（2026-10-15 真机实锤，
      // IPC 首次真正生效才暴露）。残留的同名文件先清掉
      if (FileSystemEntity.typeSync(dirPath) == FileSystemEntityType.file) {
        File(dirPath).deleteSync();
      }
      final dir = Directory(dirPath);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      // String body 按 UTF-8 编码（codeUnits 是 UTF-16 码元，非 ASCII 必损坏）
      final bodyBytes = body is List<int>
          ? body
          : (body is String ? utf8.encode(body) : const <int>[]);
      _slotIndex = (_slotIndex + 1) % 1000000;
      final f = File('${dir.path}/slot_${_pid}_$_slotIndex.bin')
        ..writeAsBytesSync(bodyBytes, flush: true);
      return {
        'success': true,
        'status': status,
        'contentType': contentType,
        'len': bodyBytes.length,
        'path': f.path,
        'headers': headers is Map
            ? {for (final e in headers.entries) '${e.key}': '${e.value}'}
            : <String, String>{},
      };
    } catch (e) {
      return {'success': false, 'error': 'slot write failed: $e'};
    }
  }

  int _slotIndex = 0;

  Map<String, String> _extendOf(Object? raw) {
    if (raw is Map) {
      return {for (final e in raw.entries) '${e.key}': '${e.value}'};
    }
    return const {};
  }

  /// 关会话：杀该源 worker + 清配置（换源/空闲释放）
  Future<Object?> _closeSession(Object? args) async {
    try {
      final m = (args as Map).cast<String, dynamic>();
      final siteKey = m['siteKey']?.toString() ?? '';
      QjsRunnerPool.instance.unload(siteKey);
      _siteConfigs.remove(siteKey);
      _siteExts.remove(siteKey);
      return {'success': true};
    } catch (e) {
      return {'success': false, 'error': '$e'};
    }
  }

  void _log(String msg) {
    try {
      channel.invokeMethod('log', '[qjs-host] $msg');
    } catch (_) {
      // 日志通道失败不影响功能
    }
  }

  /// 供诊断：当前登记的会话（DebugAutomation dump 用）
  String dumpSessions() => jsonEncode({
        'pid': _pid,
        'sessions': _siteConfigs.keys.toList(),
        'cacheRoot': config?['cacheRoot'],
      });
}

/// dr3 worker 回包的结构化错误（kind/msg/stage 等），经 IPC 以 JSON 透传。
class _Dr3WorkerError implements Exception {
  _Dr3WorkerError(this.err);
  final Map<String, Object?> err;
  @override
  String toString() => 'Dr3WorkerError(${jsonEncode(err)})';
}
