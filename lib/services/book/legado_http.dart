import 'dart:convert' show utf8;
import 'dart:typed_data' show Uint8List;

import 'package:charset/charset.dart' show gbk;
import 'package:dio/dio.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/txt_codec.dart';

/// 书源网络层：地址后可带 ,{选项JSON}（method/body/headers/charset），
/// 源 header 注入，按 host 存 cookie（enabledCookieJar 的源回带）。
abstract final class LegadoHttp {
  static final _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 12),
      receiveTimeout: const Duration(seconds: 20),
      responseType: ResponseType.bytes,
      followRedirects: true,
      maxRedirects: 6,
      validateStatus: (s) => s != null && s < 500,
    ),
  );

  static final _cookies = <String, String>{};

  static const _ua =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  /// 抓取并解码为文本。返回 (文本, 最终地址)。
  static Future<(String, String)> fetch(
    LegadoSource source,
    String urlWithOption, {
    String? referer,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final (url, option) = splitOption(urlWithOption);
    final headers = <String, String>{
      'User-Agent': _ua,
      'Accept':
          'text/html,application/xhtml+xml,application/json,*/*;q=0.8',
      if (referer != null && referer.isNotEmpty) 'Referer': referer,
      ..._sourceHeaders(source),
    };
    final optHeaders = option['headers'];
    if (optHeaders is Map) {
      optHeaders.forEach((k, v) => headers[k.toString()] = v.toString());
    }
    final host = Uri.tryParse(url)?.host ?? '';
    if (source.cookieJar && _cookies.containsKey(host)) {
      headers['Cookie'] = _cookies[host]!;
    }
    final method = (option['method']?.toString() ?? 'GET').toUpperCase();
    Object? body = option['body'];
    if (body is Map || body is List) body = JsonUtils.encode(body);
    if (method == 'POST' &&
        body is String &&
        !headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
      headers['Content-Type'] = body.trimLeft().startsWith('{')
          ? 'application/json'
          : 'application/x-www-form-urlencoded';
    }
    final charsetName = option['charset']?.toString().toLowerCase() ?? '';

    final resp = await _dio
        .request<List<int>>(
          url,
          data: method == 'GET' ? null : body,
          options: Options(
            method: method,
            headers: headers,
            responseType: ResponseType.bytes,
            sendTimeout: timeout,
            receiveTimeout: timeout,
          ),
        )
        .timeout(timeout + const Duration(seconds: 5));

    final setCookie = resp.headers['set-cookie'];
    if (source.cookieJar && setCookie != null && setCookie.isNotEmpty) {
      final pairs = <String>[];
      final existing = _cookies[host];
      if (existing != null) pairs.addAll(existing.split('; '));
      for (final c in setCookie) {
        final pair = c.split(';').first.trim();
        if (pair.contains('=')) {
          pairs
            ..removeWhere(
                (p) => p.split('=').first == pair.split('=').first)
            ..add(pair);
        }
      }
      _cookies[host] = pairs.join('; ');
    }

    final bytes = Uint8List.fromList(resp.data ?? const []);
    final text = _decode(bytes, charsetName, resp.headers.value('content-type'));
    final finalUrl = resp.realUri.toString();
    return (text, finalUrl.isEmpty ? url : finalUrl);
  }

  /// 切分地址尾部 ,{选项}（选项可为 JSON5 宽松写法）。
  static (String, Map<String, dynamic>) splitOption(String urlWithOption) {
    final s = urlWithOption.trim();
    final idx = s.indexOf(',{');
    if (idx < 0) return (s, const {});
    final optRaw = s.substring(idx + 1);
    final parsed = JsonUtils.parse(optRaw);
    if (parsed is Map) {
      return (s.substring(0, idx), Map<String, dynamic>.from(parsed));
    }
    return (s, const {});
  }

  static Map<String, String> _sourceHeaders(LegadoSource source) {
    final raw = source.header.trim();
    if (raw.isEmpty) return const {};
    final parsed = JsonUtils.parse(raw);
    if (parsed is Map) {
      return {
        for (final e in parsed.entries) e.key.toString(): e.value.toString(),
      };
    }
    final out = <String, String>{};
    for (final line in raw.split(RegExp(r'[\n;]'))) {
      final i = line.indexOf(':');
      if (i > 0) {
        out[line.substring(0, i).trim()] = line.substring(i + 1).trim();
      }
    }
    return out;
  }

  static String _decode(Uint8List bytes, String charsetName, String? ct) {
    if (bytes.isEmpty) return '';
    final cs = charsetName.isNotEmpty
        ? charsetName
        : (RegExp(r'charset=([\w-]+)').firstMatch(ct ?? '')?.group(1) ?? '')
            .toLowerCase();
    if (cs.contains('gbk') || cs.contains('gb2312') || cs.contains('gb18030')) {
      try {
        return gbk.decode(bytes);
      } catch (_) {}
    }
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return decodeTxtBytes(bytes);
    }
  }

  /// 关键词编码：gbk 源按 GBK 字节百分号编码，其余 UTF-8。
  static String encodeKeyword(String keyword, String urlWithOption) {
    final (_, option) = splitOption(urlWithOption);
    final cs = option['charset']?.toString().toLowerCase() ?? '';
    if (cs.contains('gbk') || cs.contains('gb2312')) {
      final bytes = gbk.encode(keyword);
      return bytes
          .map((b) => '%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}')
          .join();
    }
    return Uri.encodeComponent(keyword);
  }
}
