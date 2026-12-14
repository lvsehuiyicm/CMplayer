import 'dart:async' show TimeoutException;
import 'dart:convert' show base64;
import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:ds_player/services/web/web_bridge.dart' show DsBridge;
import 'package:ds_player/services/web/web_store.dart' show WebStore;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;
import 'package:path_provider/path_provider.dart';

/// webresolve:// 哨兵前缀（Web 源设计 §14.5：vodInline resolve:true 的集在
/// vod_play_url 里的占位 URL，播放期经源 WebView 的 resolver 现解析）
const String kWebResolvePrefix = 'webresolve://';

/// webresolve:// 哨兵判定
bool isWebResolveUrl(String url) => url.startsWith(kWebResolvePrefix);

/// DASH 播放 URL 判定（Web 源设计 §14.5）：MPD 网关 URL（data: 落盘改写后恒
/// .mpd 后缀）。供播放链一次性预判选核 Exo（MPV 不支持 DASH）
bool isDashPlayUrl(String url) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
  return path.endsWith('.mpd');
}

/// resolver 返回 format 字段的 DASH 形态判定（'application/dash+xml' 等）
bool isDashFormat(String? format) =>
    format != null && format.toLowerCase().contains('dash');

/// vodInline 集名/URL 清洗（标杆源 epName 同款语义）：`#`/`$` 会截断
/// vod_play_url 多集串，一律替换为空格并压缩连续空白（标杆
/// `replace(/[#$]/g,' ').replace(/\s+/g,' ')` 同构）。标杆源的 name 产出
/// 前已自清洗，这里幂等兜底（url 的 meep://N 与页面 URL 也不含这两个
/// 字符，无害）
String cleanWebEpToken(String s) => s
    .replaceAll('#', ' ')
    .replaceAll(r'$', ' ')
    .replaceAll(RegExp(r'\s+'), ' ');

/// fm.vodInline episodes 拍平结果：每集 (清洗后 name, 处理后 url, 原始 ep)
typedef WebFlatEpisode = ({String name, String url, Map<dynamic, dynamic> ep});

/// episodes 拍平实现：resolve:true 的集换哨兵；name/url 清洗 `#`/`$`。
/// 非法条目（name 空）跳过；返回空 = 无有效集（上层报「无可用流」）
List<WebFlatEpisode> flattenWebEpisodes(
  List<dynamic> episodes,
  String? Function(Map<dynamic, dynamic> ep) onResolve,
) {
  final out = <WebFlatEpisode>[];
  for (final raw in episodes) {
    if (raw is! Map) continue;
    final name = cleanWebEpToken(raw['name']?.toString() ?? '').trim();
    if (name.isEmpty) continue;
    final rawUrl = raw['url']?.toString() ?? '';
    String url;
    if (raw['resolve'] == true) {
      final sentinel = onResolve(raw);
      if (sentinel == null) continue;
      url = sentinel;
    } else {
      url = cleanWebEpToken(rawUrl).trim();
      if (url.isEmpty) continue;
    }
    out.add((name: name, url: url, ep: raw));
  }
  return out;
}

/// 拍平结果 → vod_play_url 串（`名$url#名$url`）
String webEpisodesToPlayUrl(List<WebFlatEpisode> eps) =>
    eps.map((e) => '${e.name}\$${e.url}').join('#');

/// `data:<mime>;base64,<payload>` URL 解析结果
class WebDataUrl {
  final String mime;
  final List<int> bytes;
  const WebDataUrl(this.mime, this.bytes);

  /// 解析失败（非 data:/非 base64）返回 null——上层保持原 URL 透传，
  /// 由播放器自然报错（与「容错不抛」的总口径一致）
  static WebDataUrl? tryParse(String url) {
    if (!url.startsWith('data:')) return null;
    final comma = url.indexOf(',');
    if (comma < 0) return null;
    final header = url.substring(5, comma);
    final payload = url.substring(comma + 1);
    if (!header.toLowerCase().contains('base64')) return null;
    try {
      final cleaned = payload.replaceAll(RegExp(r'\s'), '');
      return WebDataUrl(header.split(';').first, base64.decode(cleaned));
    } catch (_) {
      return null;
    }
  }

  /// mime → 落盘后缀（Web 源设计 §14.4：dash+xml→mpd、mpegurl→m3u8、mp4→mp4）
  String get ext {
    final m = mime.toLowerCase();
    if (m.contains('dash')) return 'mpd';
    if (m.contains('mpegurl')) return 'm3u8';
    if (m.contains('mp4')) return 'mp4';
    return 'bin';
  }
}

/// data: URL 落盘缓存（Web 源设计 §14.4）：解码写入放行根 `.cache/web/`，
/// 返回网关 /file URL（真后缀触发内核格式提示）。LRU 上限 64 文件/100MB。
class WebDataCache {
  WebDataCache._();
  static const maxFiles = 64;
  static const maxBytes = 100 * 1024 * 1024;

  /// LRU 记录（path → size；写入即 touch，淘汰按写入序）
  static final _entries = <String, int>{};
  static int _totalBytes = 0;
  static String? _resolvedDir;

  /// 缓存目录。Android 优先设计路径（sdcard cmplayer pro 数据根，真机 FUSE
  /// 可写）；模拟器 FUSE 对 root 预建目录拒写（雷电/tv34 errno 13 实锤）
  /// → 回落 app 私有外部目录（`/storage/emulated/0/Android/data/<pkg>/…`，
  /// 仍在 fileProxyRoot 放行根内，网关 /file 分发等价）。决策缓存一次。
  static Future<String> dirPath() async {
    final resolved = _resolvedDir;
    if (resolved != null) return resolved;
    if (Platform.isAndroid) {
      const primary = '/storage/emulated/0/cmplayer pro/.cache/web';
      final d = Directory(primary);
      try {
        if (!d.existsSync()) d.createSync(recursive: true);
        _adoptExisting(d);
        return _resolvedDir = primary;
      } catch (_) {
        final ext = await getExternalStorageDirectory();
        final fallback = '${ext?.path ?? ''}/.cache/web';
        try {
          await Directory(fallback).create(recursive: true);
          debugPrint('[WEB] data cache fallback: $fallback');
          _adoptExisting(Directory(fallback));
          return _resolvedDir = fallback;
        } catch (e) {
          debugPrint('[WEB] data cache unavailable: $e');
          return _resolvedDir = fallback;
        }
      }
    }
    final support = await getApplicationSupportDirectory();
    final desktop = Directory('${support.path}/sdcard/cmplayer pro/.cache/web');
    try {
      if (!desktop.existsSync()) await desktop.create(recursive: true);
      _adoptExisting(desktop);
    } catch (_) {}
    return _resolvedDir = desktop.path;
  }

  /// 重启收养：_entries 是进程内记录，上一次会话落盘的文件不在其中——
  /// 不收养则它们永远不进 LRU 淘汰（孤儿积累）。首次解析目录时全量回填
  static void _adoptExisting(Directory dir) {
    try {
      for (final e in dir.listSync()) {
        if (e is File) {
          final size = e.lengthSync();
          _entries[e.path] = size;
          _totalBytes += size;
        }
      }
    } catch (_) {}
  }

  /// data: URL → 网关 /file URL。非法 data:/落盘失败返回 null（上层透传原串）
  static Future<String?> materialize(String dataUrl) async {
    final parsed = WebDataUrl.tryParse(dataUrl);
    if (parsed == null) return null;
    try {
      final path =
          '${await dirPath()}/${DateTime.now().microsecondsSinceEpoch}_${_entries.length}.${parsed.ext}';
      final f = File(path);
      await f.writeAsBytes(parsed.bytes, flush: true);
      _entries.remove(path);
      _entries[path] = parsed.bytes.length;
      _totalBytes += parsed.bytes.length;
      _evict();
      return LocalGatewayPort.gatewayUrlOf(path);
    } catch (e) {
      debugPrint('[WEB] data: materialize failed: $e');
      return null;
    }
  }

  /// LRU 淘汰（64 文件 / 100MB，双上限任一命中即从最旧删起）
  static void _evict() {
    final paths = _entries.keys.toList();
    for (final p in paths) {
      if (_entries.length <= maxFiles && _totalBytes <= maxBytes) break;
      final size = _entries.remove(p);
      _totalBytes -= size ?? 0;
      try {
        File(p).deleteSync();
      } catch (_) {}
    }
  }
}

/// Web 静态详情注册表：ds.openVod 时把 (siteKey, vodId) → T4Vod 存内存，
/// T4Client.detail 对 web 源查此表返回（Web 源无协议层，详情数据就是
/// openVod 推过来的静态串）。**双层**：内存（16 条，会话内）+ webStore box
/// 持久层（128 条 LRU）——历史/收藏里的 Web 条目杀进程重进时 detail 落空
/// 会报「获取详情失败」（_fetchDetail 无条件拉协议层），持久层兜住重启
/// 场景；哨兵 token 不持久化（WebView 已死，点集走既有「源页面已关闭」
/// 明错——回源页重推即可，语义正确）
class WebVodRegistry {
  WebVodRegistry._();
  static const _maxMem = 16;
  static final _map = <String, T4Vod>{};

  static String k(String siteKey, String vodId) => '$siteKey::$vodId';

  static void put(String siteKey, T4Vod vod) {
    _map.remove(k(siteKey, vod.vodId));
    _map[k(siteKey, vod.vodId)] = vod;
    while (_map.length > _maxMem) {
      _map.remove(_map.keys.first);
    }
    WebStore.putVod(siteKey, vod);
  }

  static T4Vod? lookup(String siteKey, String vodId) {
    final mem = _map[k(siteKey, vodId)];
    if (mem != null) return mem;
    final restored = WebStore.getVod(siteKey, vodId);
    if (restored != null) {
      _map[k(siteKey, vodId)] = restored;
    }
    return restored;
  }

  /// 测试/换源清理
  static void clear() => _map.clear();
}

/// webresolve:// 解析句柄：token → (源 WebView controller, 原始 ep)。
/// WebView dispose（切源/退出页面）→ detach 摘除，之后 resolve 明确报错。
/// [controller] 仅测试桩可空（单测不构造 iaw controller；resolve 侧 null
/// 按「源页面已关闭」处理，语义兼容）。
///
/// 远端形态（docs/web/WEB-WINDOW-DESIGN.md v2）：原生 WebView 窗口不是
/// iaw controller，[remoteResolve] 承接 resolver 回查（经窗口桥 evalJs
/// 通道在窗口页面执行 `__dsResolver(ep)`）——controller/remoteResolve
/// 二选一。
class WebResolveHandle {
  final iaw.InAppWebViewController? controller;
  final Map<dynamic, dynamic> ep;
  final Future<Object?> Function(Map<dynamic, dynamic> ep)? remoteResolve;
  const WebResolveHandle(this.controller, this.ep, {this.remoteResolve});
}

class WebResolveRegistry {
  WebResolveRegistry._();

  static final _byToken = <String, WebResolveHandle>{};
  static final _tokensOfOwner = <Object, Set<String>>{};
  static int _seq = 0;

  /// 注册并返回哨兵 URL（`webresolve://<token>`）。
  /// owner = WebView controller（identity 作键；测试桩传任意对象）
  static String register(
    iaw.InAppWebViewController controller,
    Map<dynamic, dynamic> ep,
  ) {
    final token = '${DateTime.now().microsecondsSinceEpoch}_${_seq++}';
    _byToken[token] = WebResolveHandle(controller, ep);
    _tokensOfOwner.putIfAbsent(controller, () => <String>{}).add(token);
    return '$kWebResolvePrefix$token';
  }

  /// 远端窗口注册（owner = 窗口句柄对象，winId boxed；resolver 经
  /// remoteResolve 闭包在窗口页面执行）
  static String registerRemote(
    Object owner,
    Map<dynamic, dynamic> ep,
    Future<Object?> Function(Map<dynamic, dynamic> ep) remoteResolve,
  ) {
    final token = 'win_${DateTime.now().microsecondsSinceEpoch}_${_seq++}';
    _byToken[token] = WebResolveHandle(null, ep, remoteResolve: remoteResolve);
    _tokensOfOwner.putIfAbsent(owner, () => <String>{}).add(token);
    return '$kWebResolvePrefix$token';
  }

  /// WebView dispose 摘除其名下全部 token（owner identity 键）
  static void detach(Object owner) {
    final tokens = _tokensOfOwner.remove(owner);
    if (tokens != null) {
      for (final t in tokens) {
        _byToken.remove(t);
      }
    }
  }

  static WebResolveHandle? lookup(String token) => _byToken[token];

  /// 单测直入：任意 owner 登记（不构造 iaw controller）
  static String registerForTest(Object owner, Map<dynamic, dynamic> ep) {
    final token = 'test_${_seq++}';
    _byToken[token] = WebResolveHandle(null, ep);
    _tokensOfOwner.putIfAbsent(owner, () => <String>{}).add(token);
    return '$kWebResolvePrefix$token';
  }

  static void clear() {
    _byToken.clear();
    _tokensOfOwner.clear();
  }
}

/// webresolve:// 播放期惰性解析（docs/web/WEB-SOURCE-DESIGN.md §14.5）。
///
/// 哨兵 URL（fm.vodInline resolve:true 的集）→ 回查源 WebView 的
/// `window.__dsResolver(ep)`（ds 规范名）或 `__fmWebHomeInlineResolver(ep)`
/// （fm 兼容名，先 ds 后 fm）→ await Promise（20s 超时）→
/// `{url, format?, headers?}` → data: 落盘改写（§14.4）+ headers 经
/// /webResource 代理注入（Web 播放链约定，零播放器 per-play headers 依赖）
/// → direct 结果。非哨兵返回 null（调用方走常规链路）。
///
/// 明错语义：token 已摘（WebView dispose/切源）→「源页面已关闭」；
/// resolver 返回 null →「该集无可用流」——不静默转圈。
Future<T4PlayResult?> resolveWebSentinel(String playUrl) async {
  if (!isWebResolveUrl(playUrl)) return null;
  final token = playUrl.substring(kWebResolvePrefix.length);
  final handle = WebResolveRegistry.lookup(token);
  final controller = handle?.controller;
  final remoteResolve = handle?.remoteResolve;
  if (handle == null || (controller == null && remoteResolve == null)) {
    throw const WebResolveException('源页面已关闭，请回到源页重试');
  }
  final sw = Stopwatch()..start();
  Object? value;
  if (controller != null) {
    final iaw.CallAsyncJavaScriptResult? result;
    try {
      result = await controller
          .callAsyncJavaScript(
            functionBody:
                'return await (window.__dsResolver ? __dsResolver(ep) : '
                '(window.__fmWebHomeInlineResolver ? __fmWebHomeInlineResolver(ep) : null));',
            arguments: {'ep': handle.ep},
          )
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw const WebResolveException('解析超时（20s），可重试或换集');
    }
    value = result?.value;
  } else {
    // 原生窗口远端形态：resolver 在窗口页面执行（窗口桥 evalJs 通道）
    try {
      value = await remoteResolve!(handle.ep)
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw const WebResolveException('解析超时（20s），可重试或换集');
    }
  }
  debugPrint(
    '[WEB] resolver done: ${sw.elapsedMilliseconds}ms ok=${value != null}',
  );
  if (value is! Map) {
    // resolver 返回 null（页面报「该集无可用流」toast）或非对象形态
    throw const WebResolveException('该集无可用流');
  }
  var url = value['url']?.toString() ?? '';
  if (url.isEmpty) {
    throw const WebResolveException('该集无可用流');
  }
  // headers（resolver 可选返回）→ 裸直链统一包 /webResource 代理注入
  //（Web 播放链约定：零播放器 per-play headers 依赖；页面侧 gwUrl 已包
  // 过的 URL 与 data: URL 跳过）
  final headerMap = _stringMapOf(value['headers']) ?? const <String, String>{};
  if (url.startsWith('data:')) {
    // 标杆源自拼 MPD 的 base64 内联形态 → 解码落盘网关分发
    //（真后缀 .mpd 触发内核 DASH 提示，§14.4）
    final materialized = await WebDataCache.materialize(url);
    if (materialized != null) url = materialized;
  } else if (headerMap.isNotEmpty &&
      url.startsWith('http') &&
      !url.contains('/webResource') &&
      !url.contains('/mediaProxy') &&
      !url.contains('127.0.0.1')) {
    url = DsBridge.resUrl(url, headers: headerMap, fmShape: true);
  }
  return T4PlayResult(
    type: PlayType.direct,
    url: url,
    headers: url.startsWith('http://127.0.0.1') ? const {} : headerMap,
  );
}

Map<String, String>? _stringMapOf(dynamic raw) {
  if (raw is! Map) return null;
  return raw.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
}

class WebResolveException implements Exception {
  final String message;
  const WebResolveException(this.message);
  @override
  String toString() => message;
}
