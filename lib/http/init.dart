import 'dart:async' show Timer;
import 'dart:convert' show base64Encode, utf8;
import 'dart:io';

import 'package:archive/archive.dart' show GZipDecoder;
import 'package:ds_player/http/basic_auth_url.dart' show ConfigAuthStore;
import 'package:brotli/brotli.dart' show BrotliDecoder;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:ds_player/http/retry_interceptor.dart';
import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode, listEquals, visibleForTesting;

/// T4 接口客户端（2026-10-19 为 Pro 商业化清洁化重写，行为与旧实现等价：
/// h1 适配器 / 手动 gzip·br 解压 / 重试 / 2xx-3xx 视为成功 / 网络切换重建池）。
///
/// 约束来源：
/// - CLAUDE.md「HTTP 层固定 IOHttpClientAdapter」——Http2Adapter 对 h1-only
///   源握手失败，勿换回；
/// - `HttpClient.autoUncompress=false` + 自带 responseDecoder：gzip/br
///   解压统一收口（cms_client 复用 [responseBytesDecoder]）；
/// - `file://` 接口配置走本地读盘短路（dio 无 file 适配器）。
abstract final class T4Request {
  static const _gzip = GZipDecoder();
  static const _brotli = BrotliDecoder();

  static late final Dio dio;
  static bool _initialized = false;
  static Timer? _netDebounce;

  // ---- 组装 ----

  static HttpClient _newHttpClient() => HttpClient()
    ..idleTimeout = const Duration(seconds: 15)
    // 解压由 responseDecoder 统一做，HttpClient 层不再动 body
    ..autoUncompress = false
    // 用户「允许不安全连接」开关（自建源/内网源常见）
    ..badCertificateCallback = Pref.badCertificateCallback
        ? (cert, host, port) => true
        : null;

  static IOHttpClientAdapter _newAdapter() =>
      IOHttpClientAdapter(createHttpClient: _newHttpClient);

  static void init() {
    if (_initialized) return;
    _initialized = true;

    dio = Dio(
      BaseOptions(
        connectTimeout: Duration(seconds: Pref.requestTimeout),
        receiveTimeout: Duration(seconds: Pref.requestTimeout),
        headers: const {
          'user-agent': 'CMplayer/2.0',
          'connection': 'keep-alive',
          'accept-encoding': 'br,gzip',
          'accept': 'application/json',
        },
        responseDecoder: _decodeBody,
        persistentConnection: true,
      ),
    )..httpClientAdapter = _newAdapter();

    if (Pref.retryCount != 0) {
      dio.interceptors.add(
        RetryInterceptor(dio, Pref.retryCount, Pref.retryDelay),
      );
    }
    if (kDebugMode) {
      dio.interceptors.add(
        LogInterceptor(
          request: false,
          requestHeader: false,
          responseHeader: false,
        ),
      );
    }
    dio
      ..transformer = BackgroundTransformer()
      // 3xx 由重定向跟随消化；带 Location 的 30x 留给 RetryInterceptor 手工跟
      ..options.validateStatus =
          (int? status) => status != null && status >= 200 && status < 400;
  }

  // ---- 请求 ----

  /// URL 里嵌了账号密码（`https://user:pass@host/…`，坚果云 WebDAV
  /// 接口就是这种形态）时，Dart HttpClient 不会自己把 userinfo 变成
  /// Authorization 头，请求裸奔出去被服务器 401 打回（2026-12-10
  /// xu 坚果云接口「刷新失败」实锤）。这里统一拆：userinfo 从 URL
  /// 摘掉，改成 `Authorization: Basic …` 头带上。无 userinfo 时
  /// 原样返回。存的配置地址不动（相对 jar 地址归一仍靠它带 userinfo
  /// 传播），只在发请求这一层转换。
  static ({String url, Map<String, String>? headers}) _withBasicAuth(
    String url,
  ) {
    // 配置认证记账：配置地址带账号密码时记下 host→Basic 头，供
    // 配置里补全出的干净源地址同 host 请求自动补头（微光
    // ConfigAuth 同机制，见 basic_auth_url.dart）。
    ConfigAuthStore.rememberFromUrl(url);
    final uri = Uri.tryParse(url);
    if (uri != null && uri.userInfo.isNotEmpty && uri.host.isNotEmpty) {
      return _basicAuthFromUserInfo(uri.userInfo, uri.replace(userInfo: ''));
    }
    // 2.2.53：账号本身是邮箱时 userinfo 里带裸 '@'
    // （https://a@b.com:pass@host/…，坚果云账号即邮箱，xu
    // 2026-12-10 截图实锤），Uri.tryParse 会把第一个 '@' 当
    // 分隔符、端口段解析失败返回 null，验证头带不上、主机名
    // 也解析不出（trace_127：host=? auth=false）。按最后一个
    // '@' 手工拆：它之前全是 userinfo，之后是 host[:port]。
    final manual = _splitRawUserInfo(url);
    if (manual == null) return (url: url, headers: null);
    return _basicAuthFromUserInfo(manual.userInfo, manual.cleanUri);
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

  /// 手工拆裸 '@' userinfo：`scheme://userinfo@host[:port]/path`，
  /// 以 authority 里最后一个 '@' 为界。拆不出（无 scheme、无 '@'、
  /// 重组后 host 仍为空）返回 null，调用方原样放行。
  static ({String userInfo, Uri cleanUri})? _splitRawUserInfo(String url) {
    final schemeEnd = url.indexOf('://');
    if (schemeEnd < 0) return null;
    final authStart = schemeEnd + 3;
    var authEnd = url.length;
    for (final sep in ['/', '?', '#']) {
      final i = url.indexOf(sep, authStart);
      if (i >= 0 && i < authEnd) authEnd = i;
    }
    final at = url.lastIndexOf('@', authEnd - 1);
    if (at < authStart) return null;
    final clean =
        '${url.substring(0, authStart)}${url.substring(at + 1)}';
    final cleanUri = Uri.tryParse(clean);
    if (cleanUri == null || cleanUri.host.isEmpty) return null;
    return (userInfo: url.substring(authStart, at), cleanUri: cleanUri);
  }

  /// 测试入口（test/t4_basic_auth_test.dart）。
  @visibleForTesting
  static const withBasicAuthForTest = _withBasicAuth;

  /// GET：成功返回解码后的 JSON（Map/List）或文本；失败返回 null。
  /// `file://` 前缀 = 本地接口配置（sdcard json），读盘短路。
  static Future<dynamic> get(String url) async {
    if (kDebugMode) debugPrint('T4REQ: $url');
    final dynamic local = await _readLocalIfFileUrl(url);
    if (!identical(local, _noLocal)) return local;
    final auth = _withBasicAuth(url);
    try {
      return (await dio.get(
        auth.url,
        options: auth.headers == null
            ? null
            : Options(headers: auth.headers),
      ))
          .data;
    } on DioException catch (e) {
      if (kDebugMode) debugPrint('T4Request error: $url -> ${e.message}');
      return null;
    }
  }

  /// 在线接口配置拉取专用 UA：壳子拉配置的标准身份（Koreplay 实测同款）。
  /// 部分接口站按 UA 分流（Vary: User-Agent），默认 CMplayer/2.0 会被
  /// 302 到主页拿不到配置；只改配置拉取，不动全局默认 UA。
  static const configUserAgent = 'okhttp/3.12.11';

  /// GET（在线接口配置专用）：与 [get] 同口径，唯独 UA 换成壳子身份。
  /// `file://` 本地配置同样走读盘短路（UA 无意义但口径一致）。
  /// 追踪用主机名：只取 host，永不把带账号密码的完整地址写进追踪。
  static String _configHostForTrace(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isNotEmpty) return host;
    // 裸 '@' userinfo 的地址 Uri 解析不出 host（见 _withBasicAuth
    // 2.2.53 注），用同一手工拆法兜底，追踪行才有主机名可看。
    return _splitRawUserInfo(url)?.cleanUri.host ?? '?';
  }

  @visibleForTesting
  static const configHostForTrace = _configHostForTrace;

  static Future<dynamic> getConfig(String url) => _getConfigHop(url, 0);

  static Future<dynamic> _getConfigHop(String url, int hop) async {
    if (kDebugMode) debugPrint('T4REQ-CFG: $url');
    final dynamic local = await _readLocalIfFileUrl(url);
    if (!identical(local, _noLocal)) return local;
    final auth = _withBasicAuth(url);
    // 2.2.50 取证：配置拉取成败记进追踪（只记 host 与状态码，
    // 不记完整地址——地址可能带账号密码）。坚果云这类带凭据的
    // 接口拉不到时，靠这行分清是验证被打回（401）还是网络问题。
    final host = _configHostForTrace(auth.url);
    DetailTrace.line(
      'config-fetch',
      'start host=$host auth=${auth.headers != null}',
    );
    try {
      final res = await dio.get(
        auth.url,
        options: Options(
          headers: {'user-agent': configUserAgent, ...?auth.headers},
        ),
      );
      DetailTrace.line(
        'config-fetch',
        'ok host=$host status=${res.statusCode} '
        'len=${res.data?.toString().length} '
        'ctype=${res.headers.value('content-type')}',
      );
      // 网盘分享页（坚果云外链等）：回的不是 JSON 而是分享页 HTML，
      // JSON 藏 <pre> 里或要跟跳转链接再拉一次（微光 ConfigFetcher
      // 同机制）。只在响应确是 HTML 时介入，正常 JSON 原样返回。
      final html = _htmlConfigPayload(
          res.data, res.headers.value('content-type'), auth.url);
      if (html != null) {
        if (html.json != null) return html.json;
        if (hop < 3 &&
            html.redirect != null &&
            html.redirect != auth.url) {
          return await _getConfigHop(html.redirect!, hop + 1);
        }
      }
      return res.data;
    } on DioException catch (e) {
      DetailTrace.line(
        'config-fetch',
        'fail host=$host status=${e.response?.statusCode} type=${e.type.name}',
      );
      if (kDebugMode) {
        debugPrint('T4Request getConfig error: $url -> ${e.message}');
      }
      return null;
    }
  }

  /// 分享页 HTML 挖配置：响应是 HTML 时，从 <pre> 抽 JSON，或找
  /// 跳转/直链（meta refresh、JS location、.json 链接）继续拉。
  /// 非 HTML 返回 null（正常 JSON 不介入）。返回 (json, redirect)
  /// 二选一或双 null 表示挖不出。
  static ({String? json, String? redirect})? _htmlConfigPayload(
    dynamic data,
    String? contentType,
    String baseUrl,
  ) {
    if (data is! String) return null;
    final head = data.trimLeft().replaceFirst('\uFEFF', '');
    if (head.startsWith('{') || head.startsWith('[')) return null;
    final isHtml = (contentType?.toLowerCase().contains('html') ?? false) ||
        head.startsWith('<');
    if (!isHtml) return null;
    String unescape(String s) => s
        .replaceAll('&quot;', '"')
        .replaceAll('&#34;', '"')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&');
    bool isJson(String s) {
      final t = s.trimLeft();
      return t.startsWith('{') || t.startsWith('[');
    }

    final pre = RegExp(r'<pre[^>]*>([\s\S]*?)</pre>', caseSensitive: false)
        .firstMatch(data);
    if (pre != null) {
      final text = unescape(pre.group(1)!).trim();
      if (isJson(text)) return (json: text, redirect: null);
    }
    String? link;
    final meta = RegExp(
            r'''<meta[^>]+http-equiv=["']?refresh["']?[^>]+content=["'][^"']*url=([^"'>]+)''',
            caseSensitive: false)
        .firstMatch(data);
    link = meta?.group(1);
    final jsLoc = RegExp(
            r'''(?:window\.)?location(?:\.href)?\s*=\s*["']([^"']+)["']|location\.replace\(\s*["']([^"']+)["']''',
            caseSensitive: false)
        .firstMatch(data);
    link ??= jsLoc?.group(1) ?? jsLoc?.group(2);
    link ??= RegExp(r'''["'](https?://[^"'\s]+\.json[^"'\s]*)["']''',
            caseSensitive: false)
        .firstMatch(data)
        ?.group(1);
    if (link == null || link.isEmpty) return (json: null, redirect: null);
    final resolved = Uri.tryParse(baseUrl)?.resolve(link.trim());
    return (json: null, redirect: resolved?.toString() ?? link.trim());
  }

  /// POST JSON（P2 动作接口预留）
  static Future<dynamic> post(String url, Object data) async {
    try {
      final res = await dio.post(
        url,
        data: data,
        options: Options(contentType: Headers.jsonContentType),
      );
      return res.data;
    } on DioException catch (e) {
      if (kDebugMode) debugPrint('T4Request post error: $url -> ${e.message}');
      return null;
    }
  }

  // ---- 连接池维护 ----

  /// 网络切换（Wi-Fi↔蜂窝/有线）后旧池全废，去抖 500ms 重建适配器
  static void watchConnectivity() {
    Connectivity().onConnectivityChanged.skip(1).listen((result) {
      if (listEquals(result, const [ConnectivityResult.none])) return;
      _netDebounce?.cancel();
      _netDebounce = Timer(const Duration(milliseconds: 500), _rebuildAdapter);
    });
  }

  static void _rebuildAdapter() {
    try {
      dio
        ..httpClientAdapter.close(force: true)
        ..httpClientAdapter = _newAdapter();
    } catch (_) {}
  }

  // ---- 解压 ----

  /// 按 Content-Encoding 解出原始字节（gzip/br；cms_client 也直接复用）
  static List<int> responseBytesDecoder(
    List<int> responseBytes,
    Map<String, List<String>> headers,
  ) =>
      switch (headers['content-encoding']?.firstOrNull) {
        'gzip' => _gzip.decodeBytes(responseBytes),
        'br' => _brotli.convert(responseBytes),
        _ => responseBytes,
      };

  static String _decodeBody(
    List<int> responseBytes,
    RequestOptions options,
    ResponseBody responseBody,
  ) =>
      // allowMalformed：部分源的「JSON」带脏字节，宁可落原文也别抛
      utf8.decode(
        responseBytesDecoder(responseBytes, responseBody.headers),
        allowMalformed: true,
      );

  // ---- 本地接口配置 ----

  /// 「非 file://」哨兵（null 语义已留给「读取失败=网络失败同口径」，
  /// 本地层需要区分「命中（内容含空串）」与「未命中走网络」）
  static const _noLocal = _NoLocalFileSentinel();

  /// file:// 读盘。未命中返回 [_noLocal]（调用方继续走网络）；读取失败
  /// 返回 null（与网络失败同口径，调用方错误处理不分叉）。
  static Future<dynamic> _readLocalIfFileUrl(String url) async {
    if (!url.startsWith('file://')) return _noLocal;
    try {
      final text = await File(Uri.parse(url).toFilePath()).readAsString();
      // 与网络路径同口径：能解析成 JSON 就给结构化对象，否则给原文
      //（源侧配置可能是 JSON，也可能是 drpy 文本规则）
      return JsonUtils.parse(text) ?? text;
    } catch (e) {
      if (kDebugMode) debugPrint('T4Request file error: $url -> $e');
      return null;
    }
  }
}

/// 极简哨兵类型：与任何用户数据恒不等
class _NoLocalFileSentinel {
  const _NoLocalFileSentinel();
}
