import 'package:ds_player/utils/json_utils.dart';
import 'dart:convert' show utf8;
import 'dart:io' show HttpClient, HttpHeaders;

import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/services/t4/parse_manager.dart'
    show
        ParserDirect,
        T4Parser,
        kDesktopChromeUa,
        kParserTimeout,
        kProbeTarget;

/// 解析/探活共享 HttpClient（PERF B2-3）：解析器域名集中在池内，逐次
/// tryParseWith/probe 复用连接池免重付 TCP+TLS 握手（https 上游 50-300ms/次）；
/// 请求级失败不销毁池（连接级错误由 HttpClient 自身回收）
final HttpClient _parserClient = AppHttpClient.create(
  connectionTimeout: const Duration(seconds: 15),
  idleTimeout: const Duration(seconds: 30),
);

/// jx=1 解析器：
/// - json 型：GET `<parser.url><encodeURIComponent(待解析url)>`，按 urlPath 取直链
/// - web 型：交嗅探（由调用方处理）
class ParserService {
  /// 响应顶层可当播放请求头的键（大小写不敏感）→ 标准请求头名
  static const _topHeaderNames = {
    'user-agent': 'User-Agent',
    'ua': 'User-Agent',
    'referer': 'Referer',
    'cookie': 'Cookie',
  };

  /// 是否为一条完整解析链接：url= 参数的值本身是 http(s) 地址（明文或 URL 编码）。
  /// 普通视频页带同名参数时不算，避免误判。
  static bool isParseLink(String url) => innerUrl(url) != null;

  /// 从解析链接里拆出内层视频页地址；不是解析链接返回 null。
  /// 形态：?url=https://v.qq.com/... 或 ?url=https%3A%2F%2Fv.qq.com%2F...（双重解码）。
  static String? innerUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) {
      return null;
    }
    String? raw;
    for (final part in uri.query.split('&')) {
      if (part.startsWith('url=')) {
        raw = part.substring(4);
        break;
      }
    }
    if (raw == null || raw.isEmpty) {
      return null;
    }
    var inner = raw;
    try {
      for (var i = 0; i < 2; i++) {
        final decoded = Uri.decodeFull(inner);
        if (decoded == inner) {
          break;
        }
        inner = decoded;
      }
    } catch (_) {
      return null;
    }
    if (inner.startsWith('http://') || inner.startsWith('https://')) {
      return inner;
    }
    return null;
  }

  /// 尝试直接按 json 解析器解析；失败返回 null（调用方可回退 web/嗅探）。
  /// P1 约定：url 若是常见 json 解析接口（含 url= 参数），直接请求取 `url` 字段。
  static Future<String?> tryParse(String parseUrl) async {
    if (parseUrl.isEmpty) return null;
    // 仅当看起来像 json 解析接口时尝试（如 /json?url= 或 ?url=）
    if (!isParseLink(parseUrl)) return null;
    final uri = Uri.tryParse(parseUrl);
    if (uri == null) return null;

    try {
      final req = await _parserClient.getUrl(uri.replace(scheme: uri.scheme));
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      final json = JsonUtils.parse(body);
      final direct = _extractUrl(json) ?? _extractUrl(json, 'data.url');
      if (direct != null && direct.startsWith('http')) return direct;
    } catch (_) {
      return null;
    }
    return null;
  }

  /// 按解析器直解（docs/t4/PARSE-MANAGE-DESIGN.md §3.1）：GET 完整地址，响应 json
  /// 的 url 字段取直链、header 字段取播放请求头（TVBox 主流防盗链形态，D7）。
  /// 请求头默认桌面 Chrome UA + Referer 完整地址，再被 p.header 逐键覆盖；
  /// 异常/15s 超时/响应无 http 直链均返回 null。
  static Future<ParserDirect?> tryParseWith(T4Parser p, String targetUrl) async {
    final full = p.buildTargetUrl(targetUrl);
    final uri = Uri.tryParse(full);
    if (uri == null) return null;

    try {
      final req = await _parserClient.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, kDesktopChromeUa);
      req.headers.set(HttpHeaders.refererHeader, full);
      p.header.forEach(req.headers.set);
      final resp = await req.close().timeout(kParserTimeout);
      final body =
          await resp.transform(utf8.decoder).join().timeout(kParserTimeout);
      final json = JsonUtils.parse(body);
      final direct = _extractUrl(json) ?? _extractUrl(json, 'data.url');
      if (direct == null || !direct.startsWith('http')) return null;
      final headers = <String, String>{};
      if (json is Map) {
        // 响应顶层 UA/Referer/Cookie/ua（FongMi 形态）：有就当播放请求头
        for (final entry in json.entries) {
          final name = _topHeaderNames[entry.key.toString().toLowerCase()];
          if (name != null) {
            headers[name] = entry.value?.toString() ?? '';
          }
        }
        // header 字段（TVBox 主流形态）后写，冲突时它赢
        final headerRaw = json['header'];
        if (headerRaw is Map) {
          headerRaw.forEach(
            (k, v) => headers[k.toString()] = v?.toString() ?? '',
          );
        }
      }
      return ParserDirect(url: direct, headers: headers);
    } catch (_) {
      return null;
    }
  }

  /// 探活：GET 拼接测试目标后的完整解析地址（默认 UA），2xx = 存活；
  /// 网络异常/超时/重定向终态非 2xx = false。只看可达性，不解析内容。
  static Future<bool> probe(
    T4Parser p, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final full = p.buildTargetUrl(kProbeTarget);
    final uri = Uri.tryParse(full);
    if (uri == null) return false;
    try {
      final req = await _parserClient.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, kDesktopChromeUa);
      // followRedirects 默认 true：statusCode 为重定向跟随后的终态
      final resp = await req.close().timeout(timeout);
      await resp.drain<void>().timeout(timeout);
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  /// 按 urlPath（'url' / 'data.url' 点分路径）取直链
  static String? _extractUrl(dynamic json, [String urlPath = 'url']) {
    dynamic cur = json;
    for (final seg in urlPath.split('.')) {
      if (cur is Map && cur[seg] != null) {
        cur = cur[seg];
      } else {
        return null;
      }
    }
    return cur?.toString();
  }
}
