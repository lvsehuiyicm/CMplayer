// drpy3 × qjs_ultra Dart 宿主（原 fjs 版换核改造，bundle 零改包）。
// 职责三件：装配 QuickjsEngine（installDrpy3Shim + bundle 装载）、
// 分发 globalThis.fjs 桥到宿主处理器（req/loadAsset/getProxy/evalModule）、
// 以 JSON 字符串边界转发六环节（协议见 drpy3 仓 hosts/fjs/glue.mjs 头注）。
//
// pdf 四件套/解析/加密/模板全部在 JS 侧 bundle 内实现（cheerio 版 htmlParser 与
// Node 参考宿主同源），Dart 侧不需要任何 HTML 解析依赖；req 用 dart:io HttpClient
// 零依赖实现（语义对齐 cli/node-host.mjs：重定向跟随、出错不抛、buffer 1/2 语义）。
//
// 换核要点（2026-09-27，fjs→qjs_ultra）：
// 1. so 换 libquickjs_bridge.so（与 drpy2 的「QJS 爬虫引擎插件」同一载体，
//    旧 fjs 引擎已退役）；桌面为 quickjs_bridge.dll。
// 2. 异步模型由 qjs_ultra 的异步桥承载（JS 调桥同步返回 pending promise，
//    Dart Future 完成后 settle 并泵微任务），bundle 一字不改。
// 3. evalModule 经 QuickjsEngine.registerModule（quickjs 模块缓存语义同样
//    「一经加载不可替换」——源热更需重建引擎，与 fjs 版一致）。
import 'dart:async';
import 'dart:isolate' show Isolate;
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:ds_player/services/infra/asset_pack.dart';
import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:qjs_ultra/qjs_ultra.dart';
import 'package:flutter/foundation.dart' show debugPrint;

/// 桥协议错误（胶水 drpy3Call 返回 {"__drpy3_error": {...}} 时抛出）。
class Drpy3Exception implements Exception {
  final String stage;
  final String error;
  final String? hint;
  final String? rule;
  Drpy3Exception(this.stage, this.error, {this.hint, this.rule});

  @override
  String toString() => 'Drpy3Exception($stage): $error${hint == null ? '' : '\n  hint: $hint'}';
}

/// 宿主桥处理器：把 JS 侧 fjs.bridge_call({action, ...}) 映射到 Dart 实现。
/// req 之外的 action 返回 null 即"宿主未提供"（胶水走引擎兜底）。
abstract class Drpy3BridgeHandlers {
  /// HTTP（drpy3 req 契约）：返回 {content, headers}；出错不抛。
  Future<Map<String, dynamic>> req(String url, Map<String, dynamic> options);

  /// 读源目录资产（wasm/模块文件）：返回文本或字节；未实现返回 null。
  Future<Object?> loadAsset(String path) async => null;

  /// 本地代理地址；未实现返回 null（bundle 兜底空串——网关地址由宿主注入
  /// 保证，禁止硬编码兜底，见 docs/infra/PY-QJS-DR3-PROXY-INJECTION-AUDIT.md §一）。
  Future<String?> getProxy(bool isPublic) async => null;
}

/// req 默认实现：dart:io HttpClient（零依赖）。gbk 等非 latin1/utf8 编码
/// 请自行替换 handlers（如挂 charset_converter），默认 latin1 兜底。
class Drpy3IoHandlers extends Drpy3BridgeHandlers {
  final HttpClient _client = AppHttpClient.create(
    connectionTimeout: const Duration(seconds: 10),
  );
  final String? Function()? proxyAddress;

  Drpy3IoHandlers({this.proxyAddress});

  @override
  Future<Map<String, dynamic>> req(String url, Map<String, dynamic> options) async {
    try {
      final method = (options['method'] ?? 'GET').toString().toUpperCase();
      final headers = <String, String>{};
      for (final e in ((options['headers'] ?? <String, dynamic>{}) as Map).entries) {
        headers[e.key.toString()] = e.value.toString();
      }
      // data：GET 拼 query；非 GET 序列化为请求体（引擎多数已拼好 body，此处兜底）
      var uri = Uri.parse(url);
      // 源拼 URL 常直接内插中文（fc=电视剧 等）；Node 宿主发请求时自动
      // percent-encode，dart:io 原样字节直发——cntv 等接口会按空数据处理
      // （真机/桌面实锤）。非 ASCII 存在时经 Uri 重建归一化编码。
      if (url.contains(RegExp(r'[^\x00-\x7F]'))) {
        uri = Uri(
          scheme: uri.scheme,
          host: uri.host,
          port: uri.port == 0 ? null : uri.port,
          path: uri.path,
          query: uri.query,
          fragment: uri.fragment,
        );
      }
      var body = options['body']?.toString();
      final data = options['data'];
      if (data is Map && data.isNotEmpty) {
        if (method == 'GET') {
          final q = Map<String, String>.from(uri.queryParameters);
          data.forEach((k, v) => q[k.toString()] = v.toString());
          uri = uri.replace(queryParameters: q);
        } else if (body == null || body.isEmpty) {
          final ct = headers.entries
              .firstWhere((e) => e.key.toLowerCase() == 'content-type',
                  orElse: () => const MapEntry('', ''))
              .value;
          body = ct.contains('json') ? jsonEncode(data) : Uri(queryParameters: _flat(data)).query;
        }
      }
      final auth = withBasicAuthUrl(uri.toString());
      final req = await _client.openUrl(method, Uri.parse(auth.url));
      auth.headers?.forEach(req.headers.set);
      headers.forEach(req.headers.set);
      if (body != null && method != 'GET' && method != 'HEAD') {
        req.add(utf8.encode(body));
      }
      final timeoutMs = (options['timeout'] as num?)?.toInt() ?? 8000;
      final res = await req.close().timeout(Duration(milliseconds: timeoutMs));
      final bytes = await _collect(res, Duration(milliseconds: timeoutMs));

      final outHeaders = <String, dynamic>{'status': 'HTTP/1.1 ${res.statusCode}'};
      res.headers.forEach((name, values) => outHeaders[name] = values.join(', '));

      final buffer = (options['buffer'] as num?)?.toInt() ?? 0;
      Object content;
      if (buffer == 1) {
        content = bytes;
      } else if (buffer == 2) {
        content = base64Encode(bytes);
      } else {
        final charsetRes = outHeaders.entries
            .firstWhere((e) => e.key.toLowerCase() == 'content-type',
                orElse: () => const MapEntry('', ''))
            .value;
        content = _decode(bytes, charsetRes, options['encoding']?.toString());
      }
      return {'content': content, 'headers': outHeaders};
    } catch (e) {
      return {'content': '', 'headers': {'error': e.toString()}}; // 出错不抛（drpy2 契约）
    }
  }

  @override
  Future<String?> getProxy(bool isPublic) async => proxyAddress?.call();

  static Map<String, String> _flat(Map m) =>
      m.map((k, v) => MapEntry(k.toString(), v.toString()));

  static Future<Uint8List> _collect(HttpClientResponse res, Duration timeout) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in res) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static String _decode(Uint8List bytes, String contentType, String? encoding) {
    final m = RegExp(r'charset=([\w-]+)', caseSensitive: false).firstMatch(contentType);
    final encName = (encoding != null && encoding.isNotEmpty ? encoding : m?.group(1)) ?? 'utf-8';
    final name = encName.toLowerCase();
    try {
      return Encoding.getByName(name)?.decode(bytes) ?? utf8.decode(bytes, allowMalformed: true);
    } on FormatException {
      return latin1.decode(bytes, allowInvalid: true);
    }
  }
}

/// drpy3 宿主入口：装配引擎 → 注入 shim + bundle → 暴露六环节 JSON 边界。
class Drpy3Host {
  final QuickjsEngine engine;
  final Drpy3BridgeHandlers handlers;
  bool _closed = false;
  int _moduleSeq = 0;
  _BytecodeModuleLoader? _bytecodeLoader;

  Drpy3Host._(this.engine, this.handlers);

  /// 装载 drpy3 bundle（bundle 源码文本）并完成 setup。
  ///
  /// [libPath]：libquickjs_bridge.so / quickjs_bridge.dll 绝对路径
  /// （跨包 dlopen / 桌面 dll 场景必传；与 drpy2 的 QJS 插件同源同路径）。
  ///
  /// [bytecodeCacheDir] + [bytecodeCacheTag]：bytecode 落盘缓存（可选）。
  /// 两参数同时非空才启用：源模块与 bundle 的编译产物按「内容 sha1 +
  /// so 指纹」键落盘（quickjs bytecode 无跨版本兼容保证，so 换版键失配
  /// 自动失效，对齐 dr2 `.bb.<libVersion>` 架构）——引擎重建/冷启动命中
  /// 免编译。缓存放 `<dir>/*.bb.<tag>`，原子写（tmp+rename），损坏即重编。
  static Future<Drpy3Host> create({
    required String bundleSource,
    Drpy3BridgeHandlers? handlers,
    String fjsVersion = '',
    String libPath = '',
    String? bytecodeCacheDir,
    String? bytecodeCacheTag,
    JsEngineConfig? engineConfig,
  }) async {
    final h = handlers ?? Drpy3IoHandlers();
    final engine = QuickjsEngine.createWith(
      // wasm 源形态（央视频 2.9MB emscripten 胶水 + 16MB wasm 内存）远超
      // 默认配额——内存给足 512MB；栈对齐 dr2（qjs_worker）512MB：
      // quickjs 栈检查基线在引擎创建线程记录，Dart isolate 会迁移 OS 线程，
      // 小栈随机假爆（dr2 实测 64MB 偶发/512MB 零误触，2026-09-30 用户拍板）。
      // [engineConfig] 测试注入（内存边界实验）；生产缺省即本配置
      engineConfig ??
          const JsEngineConfig(
            stackSize: 512 * 1024 * 1024,
            memoryLimit: 512 * 1024 * 1024,
          ),
      libPath: libPath.isEmpty ? null : libPath,
    );
    late final Drpy3Host host;
    host = Drpy3Host._(engine, h);
    try {
      // console 输出接 logcat（缺失时引擎 console.stdout 是默认 throw 函数，
      // 任何 console 调用抛 "When invoke console stuff..."——央视频 wasm 胶水
      // 执行即炸 2026-09-28 实锤；fjs 时代引擎自带输出，换核 qjs 后漏配）。
      // 与 drpy2 路径（qjs_worker setConsoleSink）对齐。
      engine
        ..setConsoleSink((msg) => debugPrint('[drpy3-console] $msg'))
        // shim：globalThis.fjs 桥 + timers + atob/btoa 兜底（bundle 零改包）
        ..installDrpy3Shim(host._dispatch);
      // 源模块 bytecode 表 loader（2026-09-30 根修，见 _dispatch evalModule 注）
      host._bytecodeLoader = _BytecodeModuleLoader(
        cacheDir: bytecodeCacheDir,
        cacheTag: bytecodeCacheTag,
      );
      engine.setModuleLoader(host._bytecodeLoader);
      // bundle 本体同样 bytecode 化装载，统一绕开源码 loader 的文本编译段
      // （registerModule 与自定义 loader 互斥，attach 逻辑复刻
      // loadModuleToGlobals 的默认导出表；含顶层 await，import 等到装载完成）
      host._bytecodeLoader!.modules['drpy3'] = host._bytecodeLoader!
          .compileCached(engine, bundleSource, 'drpy3.js', cacheKey: 'bundle');
      await engine.evaluateAsync('''
(async () => {
  const m = await import('drpy3');
  const g = globalThis;
  g.__drpy3Setup = m.drpy3Setup;
  g.__drpy3Load = m.drpy3Load;
  g.__drpy3Call = m.drpy3Call;
  g.__drpy3Capabilities = m.drpy3Capabilities;
  g.__drpy3Sweep = m.drpy3Sweep;
  g.__drpy3StoreExport = m.drpy3StoreExport;
  g.__drpy3StoreImport = m.drpy3StoreImport;
})()
''');
      await host._call('drpy3Setup', [jsonEncode({'fjsVersion': fjsVersion})]);
      return host;
    } catch (_) {
      engine.dispose();
      rethrow;
    }
  }

  /// 便捷装载：从 Flutter 资产读 bundle 并装配宿主。
  /// bundle 位于本体 assets/drpy3/（drpy3 仓库 build-qjs.mjs 的 qjs so 适配版，
  /// 上游 9978 兜底已修复，无需本地覆盖）。
  static Future<Drpy3Host> createWithAsset({
    String assetPath = 'assets/drpy3/drpy3-qjs.bundle.js',
    Drpy3BridgeHandlers? handlers,
    String fjsVersion = '',
    String libPath = '',
    String? bytecodeCacheDir,
    String? bytecodeCacheTag,
  }) async {
    // 加密资产包（2026-10-21 第二批）：dr3 引擎 bundle 是规则引擎本体
    final bundle = await AssetPack.read(assetPath);
    if (bundle == null) {
      throw StateError('drpy3 bundle unavailable: $assetPath');
    }
    return create(
      bundleSource: bundle,
      handlers: handlers,
      fjsVersion: fjsVersion,
      libPath: libPath,
      bytecodeCacheDir: bytecodeCacheDir,
      bytecodeCacheTag: bytecodeCacheTag,
    );
  }

  /// 桥分发：bundle 的 {action, ...} 消息 → Dart 处理器。
  /// 返回值走 qjs_ultra JSON-like 契约（对齐 fjs JsResult.ok 的载荷语义）。
  Future<Object?> _dispatch(Object? message) async {
    try {
      final msg = message as Map;
      String str(String k) => msg[k]?.toString() ?? '';
      Map<String, dynamic> obj(String k) =>
          ((msg[k] as Map?) ?? const {}).cast<String, dynamic>();

      switch (str('action')) {
        case 'req':
          return await handlers.req(str('url'), obj('options'));
        case 'loadAsset':
          return await handlers.loadAsset(str('path')) ?? '';
        case 'getProxy':
          return await handlers.getProxy(str('isPublic') == 'true') ?? '';
        case 'evalModule':
          // 模式 A（源含 import/export）：**bytecode 化装载**（2026-09-30 根修）。
          // 旧路径 registerModule 存源码文本 → import 时 loader 回调返回文本
          // → C 侧 JS_Eval 文本编译——该管线存在随机损坏（同引擎 30 次新模块
          // import 对照实验：bytecode loader 0/30 vs 源码 loader 15/30，词法/
          // 引用级假错误，与源大小/栈/跨源复用无关）。改为 compileModule 直调
          // 编译（直调路径实测零挂）后经回调返回字节码，C 侧 JS_ReadObject
          // 反序列化，损坏段不在装载路径上。模块机制照常承接 import 依赖树
          // （对齐 dr2 bytecode 优先架构）；quickjs 模块一经加载不可替换——
          // 源热更需重建引擎（与 fjs 版一致的限制）。源真语法错在 compileModule
          // 处显式抛出（确定性错误，与随机损坏可区分）。
          final name = 'drpy3_src_${_moduleSeq++}';
          _bytecodeLoader!.modules[name] = _bytecodeLoader!
              .compileCached(engine, str('code'), '$name.js');
          return name;
        default:
          return null;
      }
    } catch (e) {
      throw StateError('bridge 处理异常: $e'); // 异步桥会把异常转成 JS rejection
    }
  }

  // ────────── 六环节 JSON 边界 ──────────

  /// 装载 drpy3 源。drpy2 老源不支持（无 syncReq 同步桥）。
  Future<Map<String, dynamic>> loadSource(String code, String key,
      {String? path, String? signature, Object? extend}) async {
    final out = await _call('drpy3Load', [
      code, key, path ?? '', extend == null ? '' : jsonEncode(extend), signature ?? '',
    ]);
    return out;
  }

  Future<Map<String, dynamic>> callSource(String key, String method, List<dynamic> args) =>
      _call('drpy3Call', [key, method, jsonEncode(args)]);

  /// 动态返回值调用：proxy 等钩子返回五元组 List（非 Map）的场景。
  /// 错误约定与 [callSource] 一致（__drpy3_error → Drpy3Exception）。
  Future<dynamic> callSourceDynamic(String key, String method, List<dynamic> args) async {
    final raw = await _callRaw('drpy3Call', [key, method, jsonEncode(args)]);
    final decoded = await _decodeLarge(raw);
    if (decoded is Map && decoded['__drpy3_error'] != null) {
      final e = (decoded['__drpy3_error'] as Map).map((k, v) => MapEntry('$k', v));
      throw Drpy3Exception('${e['stage']}', '${e['error']}',
          hint: e['hint']?.toString(), rule: e['rule']?.toString());
    }
    return decoded;
  }

  Future<Map<String, dynamic>> capabilities() => _call('drpy3Capabilities', []);

  /// store 快照：导出全部命名空间（存盘用）/ 导入上次快照（启动时先调）。
  Future<String> storeExport() => _callRaw('drpy3StoreExport', []);
  Future<void> storeImport(String json) async {
    await _callRaw('drpy3StoreImport', [json]);
  }

  Future<Map<String, dynamic>> _call(String fn, List<dynamic> params) async {
    final raw = await _callRaw(fn, params);
    final decoded = await _decodeLarge(raw);
    if (decoded is Map && decoded['__drpy3_error'] != null) {
      final e = (decoded['__drpy3_error'] as Map).map((k, v) => MapEntry('$k', v));
      throw Drpy3Exception('${e['stage']}', '${e['error']}',
          hint: e['hint']?.toString(), rule: e['rule']?.toString());
    }
    return (decoded ?? <String, dynamic>{}) as Map<String, dynamic>;
  }

  /// 大 JSON 解析降载（PERF B1-2）：>256KB 进 isolate。保持 jsonDecode
  /// 语义（坏 JSON 照抛 FormatError——drpy3 的错误通道不可吞成 null）
  Future<dynamic> _decodeLarge(String raw) {
    if (raw.length <= 256 * 1024) return Future.sync(() => jsonDecode(raw));
    return Isolate.run(() => jsonDecode(raw));
  }

  Future<String> _callRaw(String fn, List<dynamic> args) async {
    _ensureRunning();
    final result = await engine.callAsync(
      '__$fn',
      args,
    );
    return result?.toString() ?? '';
  }

  void _ensureRunning() {
    if (_closed || engine.isDisposed) {
      throw StateError('Drpy3Host 已关闭或引擎未初始化');
    }
  }

  /// 后台 JS 错误排空（未 catch 的定时器/Promise 错误），建议周期调用并上报日志。
  List<String> drainJobErrors() => [
        ...engine.drainBackgroundErrors(),
        ...engine.drainUnhandledRejections().errors,
      ];

  /// 内存用量（waker 探针/诊断用）。
  JsMemoryUsage? memoryUsage() => engine.getMemoryUsage();

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    engine.dispose();
  }
}

/// drpy3 源模块 bytecode 表 loader（2026-09-30 根修，机制见 `_dispatch`
/// evalModule 注）：回调只返回 `compileModule` 产物，C 侧 `JS_ReadObject`
/// 反序列化——源码 loader 的「回调文本 → JS_Eval 文本编译」段（随机损坏点，
/// 对照实验 15/30 挂）从此不在装载路径上。`getModuleSource` 恒 null =
/// 强制引擎走 bytecode 分支。
///
/// 可选落盘缓存：[cacheDir]/[cacheTag] 同时非空时，编译产物按
/// `<内容 sha1>.bb.<so指纹>` 原子落盘（tmp+rename），引擎重建/冷启动命中
/// 免编译——quickjs bytecode 无跨版本兼容保证，so 换版键失配自动失效，
/// 对齐 dr2 `.bb.<libVersion>` 架构（W7）。
class _BytecodeModuleLoader implements JsModuleLoader {
  _BytecodeModuleLoader({this.cacheDir, this.cacheTag});

  final modules = <String, Uint8List>{};
  final String? cacheDir;
  final String? cacheTag;

  /// 编译（优先命中落盘缓存）。[cacheKey] 默认取内容 sha1——源码更新
  /// 自然失效；bundle 等固定件可显式传入防撞名。
  Uint8List compileCached(QuickjsEngine engine, String code, String fileName,
      {String? cacheKey}) {
    if (cacheDir == null || cacheTag == null) {
      return engine.compileModule(code, fileName: fileName);
    }
    final key = cacheKey ?? crypto.sha1.convert(utf8.encode(code)).toString();
    final f = File('$cacheDir/$key.bb.$cacheTag');
    if (f.existsSync()) {
      try {
        return f.readAsBytesSync();
      } catch (_) {
        // 读失败（半截/权限）→ 删除坏文件走重编
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
    final bytes = engine.compileModule(code, fileName: fileName);
    try {
      Directory(cacheDir!).createSync(recursive: true);
      File('$cacheDir/.${key}_${DateTime.now().microsecondsSinceEpoch}.tmp')
        ..writeAsBytesSync(bytes, flush: true)
        ..renameSync(f.path); // 原子落位（写半截不留坏缓存）
    } catch (_) {}
    return bytes;
  }

  @override
  Uint8List? getModuleBytecode(String name) => modules[name];

  @override
  String? getModuleSource(String name) => null;

  @override
  String normalizeName(String base, String name) => name;
}
