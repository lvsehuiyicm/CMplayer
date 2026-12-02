import 'dart:async';
import 'dart:convert' show jsonEncode, jsonDecode, base64Decode;
import 'dart:io' show File, Platform;
import 'dart:isolate' show Isolate, ReceivePort, SendPort;
import 'package:ds_player/services/infra/asset_pack.dart';
import 'package:ds_player/services/drpy3/drpy3_host.dart';
import 'package:ds_player/services/drpy3/drpy3_worker.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/qjs_plugin/qjs_engine_ipc.dart'
    show QjsEngineIpc;
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort, QjsPluginManager;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart' show getTemporaryDirectory;

/// drpy3 源运行时服务门面（2026-09-30 isolate 化：引擎执行搬离主 isolate）。
///
/// **执行位置**：全部 QuickjsEngine 跑在独立 `drpy3_worker` isolate（见
/// drpy3_worker.dart）——此前引擎在主 isolate 直接 FFI 执行，央视频 wasm
/// 代理每段解密同步占死 UI 线程（壳子卡慢根因；cat 版跑在 qjs worker
/// isolate 无此问题）。本文件只剩：worker 生命周期管理、消息 RPC、
/// store 快照持久化（Pref 在主 isolate）、可用性判定（插件探测）。
///
/// **每源一个独立 quickjs runtime**（worker 内池，LRU 上限 4，2026-09-30
/// 用户拍板）：跨源复用同引擎会触发 qjs 随机损坏（诊断存档
/// dr3-qjs-corruption-diagnosis），per-source runtime 釜底抽薪；per-engine
/// 回调表（qjs_ultra DsPlayer 补丁）保证多实例并存安全。
///
/// 调用点契约不变：call 抛 Drpy3Exception（结构化字段）；超时统一走
/// LocalSourceLimits 档位表（call 与 callDynamic 同口径，2026-10-17
/// 本地源限速；网关侧不再包外层超时）。
abstract final class Drpy3Service {
  // ── worker isolate 状态 ──
  static Isolate? _worker;
  static SendPort? _workerSend;
  static ReceivePort? _msgRecv;
  static final _pending = <int, Completer<Object?>>{};
  static int _seq = 0;
  static Future<void>? _spawning;

  /// worker 内已装载源 key（镜像：load 成功 / evicted 主动消息 / worker
  /// 死亡清空——淘汰与 LRU 判定都在 worker，主侧只持镜像）。
  static final _loadedKeys = <String>{};

  static int? _gatewayPort;
  static bool _portHookInstalled = false;

  /// 可用性单点判定（源入口/调用方统一消费）。[reason] 不可用时为可直接展示文案。
  /// dr3 与 dr2/cat js 源同闸（2026-09-29 用户拍板收敛）：**QJS 引擎装载态
  /// 是唯一前提**（Stage 5b 起内置，无停用开关）；fjs 插件已退役与此判定无关。
  static Future<({bool usable, String? reason})> availability() async {
    if (await QjsPluginManager.instance.resolveLibPath() == null) {
      return (
        usable: false,
        // 桌面语境「导入插件包」不成立：内置形态缺 dll = 安装包损坏
        //（PC-PLUGIN-DESIGN §4.1-5）；Android 内置 so 缺失 = 安装包损坏
        reason: Platform.isAndroid || Platform.isIOS
            ? 'QJS 引擎不可用（安装包缺失 quickjs_bridge.so）'
            : 'QJS 引擎不可用（quickjs_bridge.dll 缺失）',
      );
    }
    return (usable: true, reason: null);
  }

  /// 插件元信息（Android APK 安装通道；libDir/pluginVersion 等）。
  static Future<Map<String, dynamic>?> pluginInfo() =>
      QjsPluginManager.instance.pluginInfo();

  /// APK 安装通道是否就位（插件中心卡片）。
  static Future<bool> isApkInstalled() async =>
      Platform.isAndroid && await pluginInfo() != null;

  /// files 目录导入通道是否就位。
  static Future<bool> isFilesInstalled() =>
      QjsPluginManager.instance.isFilesInstalled();

  /// 源 runtime 是否就位（spider client 的装载判定事实源——池淘汰后
  /// 返回 false，下次 _ensureLoaded 自然重装）。镜像判定，零消息开销。
  static bool isLoaded(String key) => _loadedKeys.contains(key);

  /// 主动销毁某源 runtime（本地源热更：源文件变化后销毁，下次访问重装）。
  static Future<void> evict(String key) async {
    // 镜像先摘（发出即视为失效）：回包后再摘会误删期间新 load 加入的 key
    _loadedKeys.remove(key);
    await _rpc('evict', {'key': key}, timeout: const Duration(seconds: 10));
  }

  /// 装载源代码（同 key 重复装载 = 重建该源 runtime，源内容变化后的
  /// 热更路径）。快照恢复在 worker 建好引擎后立即导入（随 load 消息携带）。
  /// drpy2 老源不支持，调用方负责特征过滤。
  /// [localDir]：本地源文件目录（loadAsset 相对资产如 ./cntv-wasm.cjs 的解析根）。
  static Future<void> loadSource(String code, String key,
      {Object? extend, String? localDir}) async {
    // 装载上限随档位（LocalSourceLimits.loadLimit：性能 30s / 常规 60s /
    // 无限制 null）——冷路径不随方法档缩，但「无限制」不再被 30s 截断
    await _rpc('load', {
      'key': key,
      'code': code,
      'extend': ?extend,
      'localDir': ?localDir,
      'snapshot': ?_snapshotFor(key),
    }, timeout: LocalSourceLimits.loadLimit);
    _loadedKeys.add(key);
  }

  /// 六环节调用（method ∈ init/home/homeVod/category/search/detail/play/action）。
  /// 失败抛 Drpy3Exception（stage/error/hint 结构化字段）。
  ///
  /// 方法级超时：统一走 LocalSourceLimits 档位表（2026-10-17 本地源限速，
  /// 用户拍板；此前本处写死 读 10/init·play 15/action 60/其它 30）。
  /// 超时即落错误态/退避自愈——坏站秒拒不陪跑，原 60s 一刀切 = 苦等。
  /// 返回 null = 无限制档（_rpc 不包 .timeout）。
  static Duration? timeoutOf(String method) =>
      LocalSourceLimits.timeoutOf(method);

  /// load（源编译 + 首次含 worker/引擎冷建）上限：见 LocalSourceLimits.loadLimit

  static Future<Map<String, dynamic>> call(
      String key, String method, List<dynamic> args) async {
    final t = timeoutOf(method);
    try {
      final r = await _rpc('call',
          {'key': key, 'method': method, 'args': args},
          timeout: t);
      return (r as Map).cast<String, dynamic>();
    } on TimeoutException {
      throw Drpy3Exception(method, '引擎调用超时（${t?.inSeconds}s）');
    } on Drpy3Exception catch (e) {
      LogBus.instance.log(LogLevel.warn, 'drpy3',
          '${e.stage} 失败: ${e.error}${e.hint == null ? '' : ' · hint=${e.hint}'}');
      rethrow;
    }
  }

  /// 动态返回值调用（proxy 钩子返回五元组 List；网关侧 120s 超时包裹）。
  static Future<dynamic> callDynamic(
          String key, String method, List<dynamic> args) =>
      _rpc('callDynamic', {'key': key, 'method': method, 'args': args},
          timeout: timeoutOf(method));

  /// 网关端口变更推送（LocalGatewayPort.onPortChanged 钩子，网关启动/停止
  /// 时调用）：worker 内 getProxy 拼代理地址的端口事实源（IPC 模式经 _rpc
  /// 分叉自动走引擎进程）。
  static void updateGatewayPort(int? port) {
    _gatewayPort = port;
    if (_useIpc) {
      _ipcConfig = null; // 下次调用重建配置（含新端口）
      unawaited(_rpc('setGatewayPort', {'port': port}).catchError((Object _) => null));
      return;
    }
    _workerSend?.send({'op': 'setGatewayPort', 'port': port});
  }

  /// 退出时调用（当前无调用方，保留给退出清算）：全部源导出快照落盘 →
  /// kill worker（close 即丢，必须先导出）。
  static Future<void> shutdown() async {
    if (_workerSend == null) return;
    try {
      await _rpc('shutdownAll', const {},
          timeout: const Duration(seconds: 10));
    } catch (_) {}
    _killWorker();
  }

  // ────────── worker 生命周期与 RPC ──────────

  /// Android 且 IPC 开启时执行面整体搬进 `:qjs` 引擎进程（2026-10-15
  /// 进程隔离根修）：主进程零 qjs FFI 栈——dr3 源坏 JS 的 unwind 重入
  /// SIGABRT（真机检测高频实锤）物理上不再可能打死主进程，代价只是引擎
  /// 进程死自愈。桌面（无 Service 进程模型，冻结条款）与 IPC 不可用回落
  /// 时维持本进程 worker isolate（源可用性优先）。
  static bool get _useIpc => Platform.isAndroid && Pref.qjsIpcEnabled;

  static bool _ipcDeathHooked = false;

  static void _hookIpcDeath() {
    if (_ipcDeathHooked) return;
    _ipcDeathHooked = true;
    // 引擎进程死亡：dr3 worker 随进程消亡，镜像清空（在途调用由 IPC 层
    // 的会话超时兜底），下次调用重新拉起
    QjsEngineIpc.addDeathListener(() {
      if (_loadedKeys.isNotEmpty) {
        _loadedKeys.clear();
        debugPrint('[drpy3] 引擎进程死亡，dr3 镜像已清空');
      }
    });
  }

  /// IPC 通道的 dr3 引导配置（bundle/libPath/缓存目录——主进程解析后经
  /// 首次 dr3Call 注入引擎进程；worker 常驻期沿用，进程重启生效新值）。
  static Map<String, Object?>? _ipcConfig;

  static Future<Map<String, Object?>> _ipcDr3Config() async {
    final c = _ipcConfig;
    if (c != null) return c;
    final resolved = await QjsPluginManager.instance.resolveLibPath();
    final bundle = await AssetPack.read('assets/drpy3/drpy3-qjs.bundle.js');
    if (bundle == null) {
      throw StateError('drpy3 bundle unavailable');
    }
    // bundle ~300KB，AIDL 同步事务有缓冲上限——经文件中转（app 数据目录
    // 两进程同见），config 只传路径，引擎进程侧读文件还原
    final tmp = await getTemporaryDirectory();
    final transit = File('${tmp.path}/dr3_bundle_transit.js');
    await transit.writeAsString(bundle, flush: true);
    final cacheDir = await _bytecodeCacheDir();
    final tag = await QjsPluginManager.instance.libVersionForCache();
    _gatewayPort ??= LocalGatewayPort.value;
    _installPortHook();
    return _ipcConfig = {
      'bundlePath': transit.path,
      'libPath': resolved ?? '',
      'fjsVersion': 'dsplayer',
      'bytecodeCacheDir': cacheDir,
      'bytecodeCacheTag': tag,
      'gatewayPort': _gatewayPort,
      'poolLimit': Pref.qjsEngineConcurrency,
    };
  }

  /// dr3 RPC 的 IPC 实现：经 QjsEngineIpc 通用 call 通道转发到引擎进程的
  /// dr3 worker（协议与本进程 isolate 版同构：op/key/method/args）。
  /// 超时包整条链（2026-10-15 真机实锤）：此前只包 invokeMethod，前置
  /// 准备段（可用性/引擎拉起/配置）任一 await 挂起 = 调用永不完成，点播页
  /// 永久转圈既不失败也不自愈。整链超时后抛 TimeoutException → 上层走
  /// 错误态/退避自愈。
  static Future<Object?> _rpcIpc(
      String op, Map<String, Object?> extra, Duration? timeout) {
    final stage = <String>['start'];
    // 无限制档（timeout==null）：不包任何外层超时——此前回落 90s 硬上限，
    // 会把「无限制」静默截断成 90s（2026-10-17 评审修）
    if (timeout == null) return _rpcIpcInner(op, extra, stage);
    final t = timeout;
    return _rpcIpcInner(op, extra, stage).timeout(t, onTimeout: () {
      final tag = '$op ${extra['key'] ?? ''}${extra['method'] == null ? '' : '.${extra['method']}'}';
      debugPrint('[drpy3-ipc] ✗ $tag 超时（${t.inSeconds}s），卡在阶段: ${stage.last}');
      throw TimeoutException('dr3 调用超时（${t.inSeconds}s，阶段 ${stage.last}）');
    });
  }

  static Future<Object?> _rpcIpcInner(
      String op, Map<String, Object?> extra, List<String> stage) async {
    stage.add('availability');
    final av = await availability();
    if (!av.usable) throw StateError(av.reason ?? 'dr3 引擎不可用');
    // 引擎 bootstrap 的 cacheRoot 是 qjs 池会话的依赖（与 QjsIpcSession
    // 同款）；dr3 worker 的配置（bundle/libPath 等）随首次 dr3Call 注入
    stage.add('ensureStarted');
    final ok = await QjsEngineIpc.ensureStarted(
        configJson: await QjsEngineIpc.bootstrapConfigJson());
    if (!ok) throw StateError('QJS 引擎进程启动失败');
    _hookIpcDeath();
    stage.add('config');
    final cfg = await _ipcDr3Config();
    final payload = jsonEncode({'op': op, ...extra, 'config': cfg});
    stage.add('binder');
    final raw = await QjsEngineIpc.channel.invokeMethod<Object?>('call', {
      'siteKey': 'dr3',
      'method': 'dr3Call',
      'args': payload,
    });
    stage.add('decode');
    final decoded = jsonDecode(raw?.toString() ?? '');
    final m = decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    if (m == null) throw StateError('dr3 IPC 响应异常');
    // 捎带事件（快照/淘汰/so 过旧）消费——语义与本进程 _onWorkerMessage 一致
    final events = m['events'];
    if (events is List) {
      for (final e in events) {
        if (e is Map) _handleWorkerEvent(e);
      }
    }
    if (m['success'] != true) {
      // 错误还原：worker 序列化的结构化字段（Drpy3Exception 保 stage 等）
      final errRaw = m['error']?.toString() ?? '';
      Map? err;
      try {
        final d = jsonDecode(errRaw);
        if (d is Map) err = d;
      } catch (_) {}
      if (err != null) throw _deserializeError(err);
      throw Drpy3Exception(op, errRaw.isEmpty ? 'dr3 IPC 调用失败' : errRaw);
    }
    // 大结果文件中转（引擎进程 >256KB 落 dr3_transit/，Binder 缓冲上限）：
    // 读完即删，不累积
    final path = m['resultPath'];
    if (path is String && path.isNotEmpty) {
      final f = File(path);
      try {
        return _dr3Decode(await f.readAsString());
      } finally {
        unawaited(f.delete().then((_) {}, onError: (Object _) {}));
      }
    }
    final r = m['result'];
    return r is String ? _dr3Decode(r) : r;
  }

  /// result JSON 解码（含字节标记还原）：引擎进程侧 jsonEncode 时把
  /// `List[int]`（proxy 五元组 body）转 `__bytes64__` 标记对象，此处还原。
  static Object? _dr3Decode(String s) {
    try {
      return _reviveBytes(jsonDecode(s));
    } catch (_) {
      return s;
    }
  }

  static Object? _reviveBytes(Object? v) {
    if (v is Map) {
      if (v.length == 1 && v['__bytes64__'] is String) {
        return base64Decode(v['__bytes64__'] as String);
      }
      return {for (final e in v.entries) e.key: _reviveBytes(e.value)};
    }
    if (v is List) return [for (final e in v) _reviveBytes(e)];
    return v;
  }

  /// worker 主动事件统一消费（本进程 isolate 与 IPC 捎带两路共用）。
  static void _handleWorkerEvent(Map raw) {
    switch (raw['type']) {
      case 'snapshot':
        final key = raw['key']?.toString() ?? '';
        final json = raw['json']?.toString() ?? '';
        if (key.isNotEmpty && json.isNotEmpty) _saveSnapshot(key, json);
        return;
      case 'evicted':
        _loadedKeys.remove(raw['key']?.toString());
        return;
      case 'soOutdated':
        if (raw['outdated'] == true) {
          LogBus.instance.log(LogLevel.warn, 'drpy3',
              'QJS 插件 so 过旧（低于 1.0.5，无栈基线刷新）：请在插件中心升级 QJS 插件，'
              '否则 dr3 源在线程迁移场景可能偶发假 stack overflow');
        }
        return;
    }
  }

  static Future<void> _ensureWorker() {
    if (_workerSend != null) return Future.value();
    return _spawning ??= _spawn();
  }

  static Future<void> _spawn() async {
    try {
      // 统一拦截口：所有执行链（spider client/网关/mcp）进来都先过
      // availability——停用开关与 qjs 依赖在引擎创建前挡下
      final av = await availability();
      if (!av.usable) throw StateError(av.reason ?? 'drpy3 引擎不可用');
      final resolved = await QjsPluginManager.instance.resolveLibPath();
      if (resolved == null) {
        throw StateError(
          Platform.isAndroid || Platform.isIOS
              ? '未安装 QJS 引擎插件，可在「插件」页导入插件包'
              : 'QJS 引擎不可用（quickjs_bridge.dll 缺失）',
        );
      }
      // rootBundle/platform channel 不可跨 isolate——主 isolate 解析好全部
      // 依赖（bundle 源码/缓存目录/库路径/网关端口）再 spawn
      final bundle = await AssetPack.read('assets/drpy3/drpy3-qjs.bundle.js');
      if (bundle == null) {
        throw StateError('drpy3 bundle unavailable');
      }
      final cacheDir = await _bytecodeCacheDir();
      final tag = await QjsPluginManager.instance.libVersionForCache();
      _gatewayPort ??= LocalGatewayPort.value;
      _installPortHook();

      final ready = ReceivePort();
      final exit = ReceivePort();
      _worker = await Isolate.spawn(
        drpy3WorkerMain,
        Drpy3WorkerConfig(
          sendPort: ready.sendPort,
          bundleSource: bundle,
          libPath: resolved,
          fjsVersion: 'dsplayer',
          bytecodeCacheDir: cacheDir,
          bytecodeCacheTag: tag,
          gatewayPort: _gatewayPort,
          poolLimit: Pref.qjsEngineConcurrency,
        ),
        debugName: 'drpy3_worker',
        errorsAreFatal: true,
        onExit: exit.sendPort,
        onError: exit.sendPort,
      );
      // 协议：ready 端口持续接收 worker 全部消息（第一条 ready 握手 + 之后
      // 所有 RPC 响应/快照/淘汰通知）——端口不关闭。曾改为「ready 后 close
      // 换独立端口」形态：worker 回包仍在已关闭的 ready 端口上 → 响应全丢
      // → 主 isolate 等回包挂死、壳子整体无响应（2026-09-30 真机实锤）。
      // 现双保险：ready 端口不关闭持续接收 + 附加回包端口发过去让 worker
      // 切换（worker 切换前的响应走 ready、之后走 _msgRecv，双通道任一可达
      // 即通——两侧消息顺序由同一 SendPort 的 FIFO 保证）。
      SendPort? workerPort;
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      final sub = ready.listen((raw) {
        if (workerPort != null) {
          _onWorkerMessage(raw); // 握手完成后的响应/通知
          return;
        }
        if (raw is Map && raw['type'] == 'ready') {
          workerPort = raw['port'] as SendPort;
          _workerSend = workerPort;
          _msgRecv = ReceivePort()..listen(_onWorkerMessage);
          _workerSend!.send(_msgRecv!.sendPort); // 回包端口切换（双保险）
        }
      });
      while (_workerSend == null) {
        if (DateTime.now().isAfter(deadline)) {
          sub.cancel();
          throw StateError('drpy3 worker 握手超时（bundle 装载卡死？）');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      _watchExit(exit);
    } catch (e) {
      _killWorker();
      rethrow;
    } finally {
      _spawning = null; // 失败允许下次调用重试（装插件后无需重启）
    }
  }

  /// worker 异亡（引擎 FFI 卡死崩溃等）：清空全部挂起调用与镜像，下次
  /// 调用重新 spawn。门面侧超时保护与 worker 存活正交（超时不清 worker，
  /// 源仍 loading 的既有语义不变）。
  static void _watchExit(ReceivePort exit) {
    exit.listen((_) {
      _failAllPending('drpy3 worker 已退出');
      _killWorker();
    });
  }

  static void _onWorkerMessage(dynamic raw) {
    if (raw is! Map) return;
    final id = raw['id'];
    if (id is int) {
      final c = _pending.remove(id);
      if (c == null) return;
      if (raw['ok'] == true) {
        c.complete(raw['result']);
      } else {
        c.completeError(_deserializeError((raw['err'] as Map?) ?? const {}));
      }
      return;
    }
    _handleWorkerEvent(raw);
  }

  static Future<Object?> _rpc(
    String op, Map<String, Object?> extra,
    {Duration? timeout}) async {
    // IPC 路径（Android 且开启）：执行面在引擎进程。失败不回落本进程
    // （引擎起不来属基础设施问题，错误上抛由调用方呈现；防「半程回落」
    // 又把 unwind 崩溃面带回主进程）
    if (_useIpc) return _rpcIpc(op, extra, timeout);
    await _ensureWorker();
    final send = _workerSend!;
    final id = _seq++;
    final c = Completer<Object?>();
    _pending[id] = c;
    send.send({'id': id, 'op': op, ...extra});
    if (timeout == null) return c.future;
    return c.future.timeout(timeout, onTimeout: () {
      _pending.remove(id); // worker 侧调用仍在跑（无法中断），仅放弃等待
      throw TimeoutException('drpy3 worker RPC 超时: $op');
    });
  }

  static Object _deserializeError(Map err) {
    if (err['kind'] == 'drpy3') {
      return Drpy3Exception(
        err['stage']?.toString() ?? '',
        err['error']?.toString() ?? '',
        hint: err['hint']?.toString(),
        rule: err['rule']?.toString(),
      );
    }
    return StateError(err['msg']?.toString() ?? 'drpy3 worker 错误');
  }

  static void _failAllPending(String msg) {
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError(msg));
    }
    _pending.clear();
  }

  static void _killWorker() {
    _workerSend = null;
    _msgRecv?.close();
    _msgRecv = null;
    // beforeNextEvent 而非 immediate：immediate 打断嵌在 quickjs C 帧里的
    // Dart 回调 → unwind 穿 FFI → SIGABRT（见 SpiderRunner.killImmediate）
    _worker?.kill(priority: Isolate.beforeNextEvent);
    _worker = null;
    _loadedKeys.clear();
  }

  static void _installPortHook() {
    if (_portHookInstalled) return;
    _portHookInstalled = true;
    LocalGatewayPort.onPortChanged = updateGatewayPort;
  }

  // ────────── store 快照（per-key，Pref 在主 isolate） ──────────

  static Map<String, String>? _snapshots;

  static Map<String, String> get _snapshotMap {
    if (_snapshots != null) return _snapshots!;
    final raw = Pref.drpy3StoreSnapshots;
    final map = <String, String>{};
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) => map['$k'] = '$v');
        }
      } catch (e) {
        debugPrint('[drpy3] 快照表解析失败（忽略）: $e');
      }
    }
    return _snapshots = map;
  }

  /// per-key 快照优先；无则回落单引擎时代的全局快照（其中 ns 键无源前缀，
  /// 旧架构本就全源共享一份数据——每源恢复全量 = 旧语义等价）。
  static String? _snapshotFor(String key) {
    final own = _snapshotMap[key];
    if (own != null && own.isNotEmpty) return own;
    final legacy = Pref.drpy3StoreSnapshot;
    return legacy.isNotEmpty ? legacy : null;
  }

  static void _saveSnapshot(String key, String snap) {
    final map = _snapshotMap..[key] = snap;
    Pref.drpy3StoreSnapshots = jsonEncode(map);
  }

  /// bytecode 缓存目录：`<系统缓存>/drpy3_bc/`（bytecode 可再生成，无保留
  /// 价值；目录惰性创建失败时返回 null = 退化为不落盘纯内存）。
  static Future<String?> _bytecodeCacheDir() async {
    try {
      final tmp = await getTemporaryDirectory();
      return '${tmp.path}/drpy3_bc';
    } catch (_) {
      return null;
    }
  }
}
