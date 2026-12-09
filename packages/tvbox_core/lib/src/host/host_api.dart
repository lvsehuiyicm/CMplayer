import 'dart:convert';
import 'dart:io' show File;

import '../js/js_engine.dart';
import 'storage.dart';
import 'sync_http.dart';

/// JS 宿主全局函数集合。
///
/// 这是**整个移植工程里最不能出错的一层**：现成的 JS 爬虫源码直接依赖
/// 这些全局函数名、参数顺序与返回结构。名字写错、参数顺序颠倒、默认值
/// 不一致，表现都是"某个站点抓不到数据"，排查成本极高。
///
/// 下面每个函数都标注了它在参考实现中的出处，改之前请先对照：
/// - `app/src/main/java/com/github/tvbox/osc/util/js/Global.java`
/// - `app/src/main/java/com/github/tvbox/osc/util/js/local.java`
/// - `app/src/main/assets/js/lib/net.js`
class JsHostApi {
  JsHostApi({
    required this.engine,
    required this.siteKey,
    required this.http,
    required this.storage,
    required this.proxyBaseUrl,
    this.localProxyBaseUrl,
    this.logger,
  });

  final JsEngine engine;

  /// 当前站点 key，用于 `local` 的命名空间与代理 URL 拼装。
  final String siteKey;

  final SyncHttpClient http;
  final KeyValueStore storage;

  /// 本地代理基址，`getProxy` 与 `js2Proxy` 在此基础上拼装。
  ///
  /// 需要自带结尾斜杠，例如 `http://127.0.0.1:9978/`。
  final String proxyBaseUrl;

  /// 本地回环地址版本。`js2Proxy` 里 `dynamic` 为假时使用。
  /// 不提供则回退到 [proxyBaseUrl]。
  final String? localProxyBaseUrl;
  final void Function(String message)? logger;

  /// 把全部宿主函数注册到引擎的全局对象上。
  ///
  /// 必须在 evaluate 爬虫源码**之前**调用。
  void install() {
    // Global.java —— 网络
    engine.registerFunction('_http', _http);
    // 对齐原版 Connect.cancelByTag：取消正在执行的同 tag 同步请求。
    engine.registerFunction('cancelByTag', _cancelByTag);

    // Global.java —— 代理
    engine.registerFunction('getProxy', _getProxy);
    engine.registerFunction('js2Proxy', _js2Proxy);
    // local.java —— 存储
    engine.setGlobalProperty('local', <String, Object?>{
      'get': engine.registeredFunctionFor(_localGet),
      'set': engine.registeredFunctionFor(_localSet),
      'delete': engine.registeredFunctionFor(_localDelete),
    });
    // 对齐 assets/js/lib/http.js：req/http 由宿主内置，不再依赖 net.js。
    // 同步路径（async:false）直接返回响应对象；异步路径经 complete 回调包成
    // Promise。另补 global/window/self 别名（对齐 http.js 末尾的 safeDef）。
    engine.evaluate(_httpShimCode, fileName: 'http.js');
  }

  // ---------- 网络 ----------

  /// 对齐 `Global._http`：
  /// - options 里没有 `complete` → 同步返回 `{headers, content}`
  /// - 有 `complete` → 请求完成后回调它，自身返回 null
  ///   （net.js 的 `http()` 会把这个回调包成 Promise）
  Object? _http(List<Object?> args) {
    // 对齐 Global.java：http(options) 单对象形式（url 在 options 里），
    // 同时兼容 http(url, options) 双参形式。
    final Map<String, Object?> options;
    final String url;
    final first = args.isNotEmpty ? args[0] : null;
    if (first is Map) {
      options = first.cast<String, Object?>();
      url = (options['url'] ?? '').toString();
    } else {
      url = _str(args, 0);
      options = _map(args, 1) ?? const {};
    }
    final complete = options['complete'];

    // file:// 本地文件：dr2 规则源的 ext 走引擎 init 的 is_file 分支，
    // 文本拉取仍经 request() 到这里——dart:io HttpClient 不支持 file
    // scheme，宿主直接读盘包成伪响应（status 404=不存在，对齐 Connect.error
    // 的「失败不抛」语义）。同步读盘毫秒级，FFI 栈内可接受。
    if (url.startsWith('file://')) {
      final resp = _readLocalFile(
          url, HttpBufferMode.from(_asInt(options['buffer'])));
      if (complete == null) return resp;
      engine.callFunction(complete, [resp]);
      return null;
    }

    final request = SyncHttpRequest(
      url: url,
      method: (options['method'] as String?) ?? 'get',
      headers: _stringMap(options['headers']),
      data: options['data'],
      body: options['body'] as String?,
      postType: _postType(options['postType']),
      buffer: HttpBufferMode.from(_asInt(options['buffer'])),
      timeoutMs: _asInt(options['timeout']) ?? 10000,
      followRedirects: (_asInt(options['redirect']) ?? 1) == 1,
      // 对齐原版 Req.tag：JS 侧可通过 options.tag 打标签，配合 cancelByTag 取消。
      tag: options['tag'],
    );

    if (complete == null) {
      final sw = Stopwatch()..start();
      Object? resp;
      try {
        final result = http.execute(request);
        resp = _toJsResponse(result, request.buffer);
        // 诊断（2.2.34）：日志里补 HTTP 状态码 + 响应字节数——源把失败吞了只
        // 返回空，之前看不到握手到底是连不上（0）、被拒（4xx/5xx）还是回了
        // 200 但解不开。URL 去 query/fragment，防 token 进日志。
        logger?.call('[http] ${request.method.toUpperCase()} ${syncHttpLogUrl(url)} -> ${result.status} (${sw.elapsedMilliseconds}ms, ${syncHttpResponseBytes(result, request.buffer)}B)');
      } catch (e) {
        logger?.call('[http] ${syncHttpLogUrl(url)} -> EXC ${e.toString().substring(0, e.toString().length.clamp(0, 120))} (${sw.elapsedMilliseconds}ms)');
        rethrow;
      }
      return resp;
    }

    final response = http.execute(request);
    logger?.call('[http] ${request.method.toUpperCase()} ${syncHttpLogUrl(url)} -> ${response.status} (${syncHttpResponseBytes(response, request.buffer)}B)');
    engine.callFunction(complete, [_toJsResponse(response, request.buffer)]);
    return null;
  }

  Object? _cancelByTag(List<Object?> args) {
    if (args.isNotEmpty && args.first != null) {
      http.cancelByTag(args.first as Object);
    }
    return null;
  }

  /// file:// 本地文件读取 → 伪 HTTP 响应 `{code, headers, content}`。
  ///
  /// 路径还原：`file:///sdcard/x.js` → `/sdcard/x.js`（Windows 盘符形态
  /// `file:///C:/x` → `C:/x`）；容忍尾随 query（引擎 init 已剥，这里兜底）
  /// 与百分号编码字符（中文/方括号文件名）。
  Object? _readLocalFile(String url, HttpBufferMode buffer) {
    try {
      var path = url.substring('file://'.length);
      final q = path.indexOf('?');
      if (q >= 0) path = path.substring(0, q);
      // 仅含 % 时才做百分号解码——未编码的中文/方括号路径原样可用
      // （decodeComponent 对非法序列抛 "Illegal percent encoding"，
      // 真机实锤把整条 file 链路炸穿）
      if (path.contains('%')) {
        try {
          path = Uri.decodeComponent(path);
        } catch (_) {}
      }
      // Windows: file:///C:/x 剥 scheme 后为 /C:/x，去掉前导斜杠。
      if (path.length > 2 && path.startsWith('/') && path[2] == ':') {
        path = path.substring(1);
      }
      final f = File(path);
      if (!f.existsSync()) {
        logger?.call('[file] not found: $path');
        return const {'code': 404, 'headers': {}, 'content': ''};
      }
      final bytes = f.readAsBytesSync();
      logger?.call('[file] $path (${bytes.length}B)');
      return {
        'code': 200,
        'headers': const {},
        'content': buffer == HttpBufferMode.text
            ? utf8.decode(bytes, allowMalformed: true)
            : bytes,
      };
    } catch (e) {
      logger?.call('[file] read failed: $e');
      return const {'code': 404, 'headers': {}, 'content': ''};
    }
  }
  /// 对齐 `Connect.success`：返回 `{code, headers, content}`。
  Object? _toJsResponse(SyncHttpResponse res, HttpBufferMode buffer) => {
        'code': res.status,
        'headers': res.headers.map(
          (k, v) => MapEntry<String, Object?>(k, v.length == 1 ? v.first : v),
        ),
'content': buffer == HttpBufferMode.text
            ? res.contentAsString
            : res.content,
      };
  // ---------- 代理 ----------

  /// 三引擎统一注入形态（2026-09-15 用户拍板）：`{base}proxy?do=js&siteKey=<key>`
  /// ——do 引擎标识 + siteKey 源 key 完整成对，网关路径段优先、query 兜底。
  ///
  /// [local] 为 true 走本地回环地址，false 走局域网地址
  /// （对应原版 `ControlManager.get().getAddress(local)`）。
  /// [proxyBaseUrl] 与 [localProxyBaseUrl] 都需要自带结尾斜杠。
  String _proxyJsUrl(bool local) =>
      '${local ? (localProxyBaseUrl ?? proxyBaseUrl) : proxyBaseUrl}'
      'proxy?do=js&siteKey=${Uri.encodeComponent(siteKey)}';

  Object? _getProxy(List<Object?> args) => _proxyJsUrl(_bool(args, 0));

  /// 对齐 `Global.js2Proxy`，参数顺序与 URL 编码都必须一致：
  /// `&from=catvod&siteType=&siteKey=&header=&url=`。
  /// 源传 siteKey 为空时（drpy2 环境无壳注入的 siteKey 全局，实测恒空）
  /// 回落宿主 [siteKey]——注入地址的 siteKey 恒为真值。
  Object? _js2Proxy(List<Object?> args) {
    // 原版：boolean local = dynamic == null || !dynamic;
    final dynamic_ = _bool(args, 0);
    final siteType = _str(args, 1);
    final siteKeyArg = _str(args, 2);
    final url = _str(args, 3);
    final headers = _map(args, 4) ?? const {};

    final encodedHeaders = Uri.encodeComponent(_jsonOf(headers));
    final encodedUrl = Uri.encodeComponent(url);
    final effectiveKey = siteKeyArg.isEmpty ? siteKey : siteKeyArg;
    return '${_proxyJsUrl(!dynamic_)}'
        '&from=catvod'
        '&siteType=$siteType'
        '&siteKey=${Uri.encodeComponent(effectiveKey)}'
        '&header=$encodedHeaders'
        '&url=$encodedUrl';
  }

   // ---------- local ----------
  /// 对齐 `Local.java.getKey`：key 前缀为 `cache_{rule}_{key}`（rule 为空时 `cache_{key}`）。
  String _localKey(String rule, String key) =>
      'cache_${rule.isEmpty ? '' : '${rule}_'}$key';
  Object? _localGet(List<Object?> args) => storage.get(
      siteKey, _localKey(_str(args, 0), _str(args, 1)));
  Object? _localSet(List<Object?> args) {
    storage.set(siteKey, _localKey(_str(args, 0), _str(args, 1)),
        _str(args, 2));
    return null;
  }
  Object? _localDelete(List<Object?> args) {
    storage.delete(siteKey, _localKey(_str(args, 0), _str(args, 1)));
    return null;
  }

  // ---------- 参数工具 ----------

  static String _str(List<Object?> args, int i) {
    final v = i < args.length ? args[i] : null;
    return v?.toString() ?? '';
  }

  static bool _bool(List<Object?> args, int i) {
    final v = i < args.length ? args[i] : null;
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) return v == 'true' || v == '1';
    return false;
  }

  static Map<String, Object?>? _map(List<Object?> args, int i) {
    final v = i < args.length ? args[i] : null;
    return v is Map ? v.cast<String, Object?>() : null;
  }

  static int? _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }

  static Map<String, String> _stringMap(Object? v) {
    if (v is! Map) return const {};
    return v.map((k, val) => MapEntry(k.toString(), val?.toString() ?? ''));
  }

  static HttpPostType _postType(Object? v) => switch (v?.toString()) {
        'form' => HttpPostType.form,
        'form-data' => HttpPostType.formData,
        _ => HttpPostType.json,
      };

  String _jsonOf(Object? v) => engine.stringify(v);
}

/// 对齐原版 `assets/js/lib/http.js` 的宿主内置 shim。
///
/// `_http` 由 [JsHostApi._http] 注册；本段脚本定义：
/// - `http(url, options)`：async:false → 同步返回响应对象；否则包装成
///   Promise（complete 回调），失败返回 `{ok:false, status:500, url}`；
/// - `req(url, options)` = `http(url, {async:false, ...options})`；
/// - `global` / `window` / `self` 别名（safeDef）。
const String _httpShimCode = '''
req = (url, options) => http(url, Object.assign({ async: false }, options));
function http(url, options = {}) {
    if (options?.async === false) return _http(url, options);
    return new Promise(resolve => _http(url, Object.assign({
        complete: res => resolve(res)
    }, options))).catch(err => {
        console.error(err.name, err.message, err.stack);
        return { ok: false, status: 500, url };
    });
}
function safeDef(prop, desc) {
  if (!Object.prototype.hasOwnProperty.call(globalThis, prop)) {
    Object.defineProperty(globalThis, prop, desc);
  }
}
safeDef('global', { enumerable: true, get() { return globalThis; }, set() {} });
safeDef('window', { enumerable: true, get() { return globalThis; }, set() {} });
safeDef('self',   { enumerable: true, get() { return globalThis; }, set() {} });
''';
