import 'dart:convert' show utf8, Utf8Decoder;
import 'dart:io' show Directory, File, Platform;

import 'package:charset/charset.dart' show gbk;
import 'package:crypto/crypto.dart' show md5;

import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:ds_player/services/subtitle/sub_entry.dart';
import 'package:ds_player/utils/path_utils.dart';

/// 字幕装载器（docs/player/SUBTITLE-DESIGN.md §4.4）：
/// 网络/本地统一装载链——字节 → 编码归一 UTF-8（BOM 识别，严格解码失败
/// 落 GBK）→ temp 缓存文件（md5 命名防重复下载）。
/// 两管线共用：MPV 挂 [load] 返回的本地缓存路径（mpv sub-add 带不上
/// Referer/UA，禁直挂远程 URL）；自绘管线用同一文本解析 cue 表。
abstract final class SubtitleLoader {
  /// 下载缓冲上限（字幕文件上限几十 KB～几 MB，2MB 防异常大响应吃内存）
  static const int _maxBytes = 2 * 1024 * 1024;

  /// 装载字幕：返回归一后的 UTF-8 缓存路径与文本内容。
  /// [entry.source] 按 [entry.isLocal] 分派本地直读 / 远程下载（带
  /// [headers]，T4 直链生态 Referer/UA 防盗链常态——字幕常与视频同域）。
  /// 本地文件也走缓存（GBK 等编码归一后 mpv 才不乱码）。
  static Future<SubLoadResult> load(
    SubEntry entry, {
    Map<String, String> headers = const {},
  }) async {
    final bytes = entry.isLocal
        ? await File(entry.source!).readAsBytes()
        : await _download(entry.source!, headers);
    final text = decodeToUtf8(bytes);
    final path = await _cacheTo(bytes, text, entry.source!);
    return SubLoadResult(path: path, content: text);
  }

  /// 编码归一（§4.4）：UTF-8 BOM → 剥 BOM 严格解码；失败 → GBK 回落
  /// （charset 包已有，零新依赖）；GBK 也不合法时宽松 UTF-8 兜底不抛。
  static String decodeToUtf8(List<int> bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return utf8.decode(bytes.sublist(3));
    }
    if (bytes.length >= 2 &&
        ((bytes[0] == 0xFF && bytes[1] == 0xFE) ||
            (bytes[0] == 0xFE && bytes[1] == 0xFF))) {
      // UTF-16 LE/BE BOM：按 UTF-16 解（罕见，兜底防乱码）
      return String.fromCharCodes(bytes);
    }
    try {
      return const Utf8Decoder(allowMalformed: false).convert(bytes);
    } on FormatException {
      return gbkFallback(bytes);
    }
  }

  /// GBK 解码回落（charset 包；不合法字节宽松处理）
  static String gbkFallback(List<int> bytes) =>
      gbk.decode(bytes, allowMalformed: true);

  /// 远程下载：裸 HttpClient 字节流（禁 dio——全局 responseDecoder 会
  /// utf8 解码破坏原始字节，py 插件下载同款铁律）
  static Future<List<int>> _download(
    String url,
    Map<String, String> headers,
  ) async {
    final client = AppHttpClient.create();
    try {
      final auth = withBasicAuthUrl(url);
      final req = await client.openUrl('GET', Uri.parse(auth.url));
      auth.headers?.forEach(req.headers.set);
      for (final e in headers.entries) {
        req.headers.add(e.key, e.value);
      }
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode >= 400) {
        throw SubLoadException('字幕下载失败 HTTP ${resp.statusCode}');
      }
      final builder = <int>[];
      await for (final chunk in resp) {
        builder.addAll(chunk);
      if (builder.length > _maxBytes) {
        throw const SubLoadException('字幕文件超过 2MB 上限');
      }
      }
      return builder;
    } finally {
      client.close();
    }
  }

  /// 缓存：`tmpDirPath/sub_cache/<md5(source)>.sub`
  /// （键取来源——URL/路径，同源秒级命中；内容统一 UTF-8 覆写）。
  /// temp 目录系统可回收，不做 LRU（量级小）。
  static Future<String> _cacheTo(
    List<int> raw,
    String text,
    String source,
  ) async {
    final dir =
        Directory('$tmpDirPath${Platform.pathSeparator}sub_cache');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final key = md5.convert(utf8.encode(source)).toString();
    final file = File('${dir.path}${Platform.pathSeparator}$key.sub');
    await file.writeAsString(text, flush: true);
    return file.path;
  }
}

class SubLoadResult {
  /// 归一后 UTF-8 本地缓存路径（mpv sub-add 用）
  final String path;

  /// 归一后文本（自绘管线解析 cue 用）
  final String content;

  const SubLoadResult({required this.path, required this.content});
}

class SubLoadException implements Exception {
  final String message;
  const SubLoadException(this.message);
  @override
  String toString() => message;
}
