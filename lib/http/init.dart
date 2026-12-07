import 'dart:async' show Timer;
import 'dart:convert' show utf8;
import 'dart:io';

import 'package:archive/archive.dart' show GZipDecoder;
import 'package:brotli/brotli.dart' show BrotliDecoder;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:ds_player/http/retry_interceptor.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode, listEquals;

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

  /// GET：成功返回解码后的 JSON（Map/List）或文本；失败返回 null。
  /// `file://` 前缀 = 本地接口配置（sdcard json），读盘短路。
  static Future<dynamic> get(String url) async {
    if (kDebugMode) debugPrint('T4REQ: $url');
    final dynamic local = await _readLocalIfFileUrl(url);
    if (!identical(local, _noLocal)) return local;
    try {
      return (await dio.get(url)).data;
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
  static Future<dynamic> getConfig(String url) async {
    if (kDebugMode) debugPrint('T4REQ-CFG: $url');
    final dynamic local = await _readLocalIfFileUrl(url);
    if (!identical(local, _noLocal)) return local;
    try {
      return (await dio.get(
        url,
        options: Options(
          headers: const {'user-agent': configUserAgent},
        ),
      ))
          .data;
    } on DioException catch (e) {
      if (kDebugMode) {
        debugPrint('T4Request getConfig error: $url -> ${e.message}');
      }
      return null;
    }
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
