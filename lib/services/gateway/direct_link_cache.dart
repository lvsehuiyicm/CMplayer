/// 直链磁盘缓存（2.1.27，MarcoMovie MediaDiskCache 思路的自研实现，非移植代码）。
///
/// 播放收口 [PlayResolver.applyDirectCache] 把单文件渐进式直链
/// （.mp4/.mkv/.webm 等）包成本机网关地址
/// `/directCache?url=<enc>&headers=<enc json>`，内核请求该路由时本服务
/// 按 256KB 分块、256MB 总量 LRU 把内容落到应用临时目录，seek 的 Range
/// 请求命中磁盘、缺块 Range 拉回源站。
///
/// 失败语义（缓存永不阻断播放）：源站不支持 Range / 网络错 / 磁盘错 /
/// 分块损坏 / 任何未预见异常 → 响应前一律 302 回源直连（与 /fixad 的
/// 降级同构）；响应已开始（206/200 头已发）后源站再失败只能截断流，
/// 播放器按既有重试链重拉该 Range（与直连下源站断流同级）。
///
/// 约束：只服务点播直链（HLS/DASH/解析/嗅探产物不在收口准入内，见
/// [PlayResolver.isCacheableDirectLink]）；启动不预热、不扫盘（索引
/// 首次请求时懒加载）；无设置项、无 UI。
library;

import 'dart:async' show TimeoutException, unawaited;
import 'dart:convert' show utf8;
import 'dart:io'
    show
        Directory,
        File,
        FileSystemEntity,
        FileSystemEntityType,
        HttpHeaders,
        HttpRequest,
        Platform,
        RandomAccessFile;
import 'dart:math' show min;

import 'package:crypto/crypto.dart' show sha256;
import 'package:ds_player/http/app_http_client.dart' show AppHttpClient;
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:ds_player/utils/json_utils.dart' show JsonUtils;
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:path_provider/path_provider.dart' show getTemporaryDirectory;

/// Range 拉取结果：分块字节 + Content-Range 里的文件总长（`*` 或缺失为 null）
typedef _RangeFetch = ({List<int> bytes, int? total});

/// 单个源站地址的缓存条目（目录名 = 地址 sha256，与磁盘一一对应）
class _Entry {
  final String key;
  final Directory dir;

  /// 文件总长（null = 未探明 / 探明不支持 Range）
  int? total;

  /// 最近一次探明「不支持 Range / 源站失败」的时间（5 分钟内不再重探，
  /// 直接 302；过期后下次请求重探一次）
  DateTime? noRangeSince;

  /// 已落盘且校验过的分块序号
  final Set<int> chunks = {};

  /// 已落盘分块字节数（与 [_totalBytes] 的分项账一致）
  int bytes = 0;

  /// 最近一次被请求的时间（LRU 位；meta 文件 mtime 是其磁盘镜像）
  DateTime lastAccess = DateTime.now();

  _Entry({required this.key, required this.dir, this.total});
}

class DirectLinkCache {
  DirectLinkCache._();
  static final DirectLinkCache instance = DirectLinkCache._();

  /// 分块大小：256KB（与参考设计同值）
  static const int chunkSize = 256 << 10;

  /// 磁盘总量上限：256MB（与参考设计同值，LRU 淘汰）
  static const int maxBytes = 256 << 20;

  /// 探明失败后的重探间隔
  static const _probeRetry = Duration(minutes: 5);

  /// 源站单次 Range 拉取超时（连接 15s 另由 AppHttpClient 兜底）
  static const _fetchTimeout = Duration(seconds: 30);

  /// 手动跟随重定向的最大跳数（与 play_resolver.probeStream 同值）
  static const _maxRedirects = 3;

  /// 实际生效的容量上限（默认 [maxBytes]；单测用小值验证淘汰）
  @visibleForTesting
  static int debugMaxBytes = maxBytes;

  /// 单测注入缓存根目录（不设则走应用临时目录）
  @visibleForTesting
  static String? debugCacheDir;

  Directory? _dir;
  bool _indexLoaded = false;
  Future<void>? _indexFuture;
  final Map<String, _Entry> _entries = {};
  int _totalBytes = 0;
  final Map<String, Future<_RangeFetch?>> _probeInflight = {};
  final Map<String, Future<void>> _chunkInflight = {};

  /// 单测复位内存态（磁盘不动，调用方自清注入目录）
  @visibleForTesting
  void resetForTest() {
    _entries.clear();
    _totalBytes = 0;
    _indexLoaded = false;
    _indexFuture = null;
    _dir = null;
    _probeInflight.clear();
    _chunkInflight.clear();
  }

  // ============ 播放收口侧（PlayResolver.applyDirectCache 消费） ============

  /// 包裹任意播放 URL 为 /directCache 代理地址（不做准入判定）。
  /// 静态纯函数：收口与单测共用，端口运行期取值永不持久化（网关端口随
  /// 启动在 9978..9998 漂移，落盘地址必失效）。拼法对齐
  /// [FixAdService.buildFixAdUrl]（url + headers 双参）。
  static String buildCacheUrl(
      String url, Map<String, String> headers, int port) {
    return 'http://127.0.0.1:$port/directCache'
        '?url=${Uri.encodeComponent(url)}'
        '&headers=${Uri.encodeComponent(JsonUtils.encode(headers))}';
  }

  /// Range 头解析：`bytes=start-end` / `bytes=start-` → 闭区间（end
  /// 超总长时夹到总长 - 1）；缺头/后缀形态（`bytes=-N`）/多段/非法 →
  /// null（调用方 302 回源站让源站自己处理）。
  static ({int start, int end})? parseRange(String? header, int total) {
    if (header == null) return null;
    final m =
        RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(header.trim());
    if (m == null) return null;
    final start = int.tryParse(m.group(1)!);
    if (start == null || start < 0) return null;
    final endRaw = m.group(2)!;
    final end = endRaw.isEmpty ? total - 1 : int.tryParse(endRaw);
    if (end == null || end < start) return null;
    return (start: start, end: end > total - 1 ? total - 1 : end);
  }

  /// 偏移量 → 分块序号
  static int chunkIndexOf(int offset) => offset ~/ chunkSize;

  // ============ /directCache 路由 ============

  /// 路由入口（LocalGateway._handle 挂接；异常全吞进 302/400，绝不抛给
  /// 网关 500——缓存失败只能降级直连，不能变成播放错误页）
  Future<void> handle(HttpRequest req) async {
    try {
      await _handleInner(req);
    } catch (e) {
      debugPrint('[directCache] handler error: $e');
      _fallback(req);
    }
  }

  /// 最后兜底：响应头未发时 302 回源直连；已发（流中断）则无能为力，
  /// 交网关 finally 关响应（播放器按既有重试链重拉）。
  void _fallback(HttpRequest req) {
    try {
      final url = req.uri.queryParameters['url'] ?? '';
      if (url.startsWith('http://') || url.startsWith('https://')) {
        req.response.redirect(Uri.parse(url), status: 302);
      } else {
        req.response.statusCode = 400;
      }
    } catch (_) {}
  }

  void _redirect(HttpRequest req, String url) {
    debugPrint('[directCache] fallback direct: $url');
    req.response.redirect(Uri.parse(url), status: 302);
  }

  Future<void> _handleInner(HttpRequest req) async {
    final url = req.uri.queryParameters['url'] ?? '';
    if (url.isEmpty ||
        !(url.startsWith('http://') || url.startsWith('https://'))) {
      req.response.statusCode = 400;
      req.response.write('bad url');
      return;
    }
    final headers = _parseHeaders(req.uri.queryParameters['headers'] ?? '');
    // 非 GET/HEAD 一律 302（播放器只发这两类；其它方法无缓存语义）
    if (req.method != 'GET' && req.method != 'HEAD') {
      _redirect(req, url);
      return;
    }
    final entry = await _entryFor(url, headers);
    if (entry == null || entry.total == null) {
      _redirect(req, url);
      return;
    }
    final total = entry.total!;
    if (req.method == 'HEAD') {
      final res = req.response;
      res.headers
        ..set(HttpHeaders.contentTypeHeader, _contentTypeOf(url))
        ..set(HttpHeaders.contentLengthHeader, total)
        ..set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.statusCode = 200;
      return;
    }
    final rangeHeader = req.headers.value('range');
    if (rangeHeader == null || rangeHeader.isEmpty) {
      // 无 Range：整文件流式回放（首块先拉通才发头，失败仍可 302；
      // MPV 首请求即此形态，302 会让它全程直连、缓存永不预热）
      await _serveStream(req, entry, url, headers, 0, total - 1,
          isRange: false);
      return;
    }
    final range = parseRange(rangeHeader, total);
    if (range == null) {
      _redirect(req, url);
      return;
    }
    if (range.start >= total) {
      req.response.statusCode = 416;
      req.response.headers
          .set(HttpHeaders.contentRangeHeader, 'bytes */$total');
      return;
    }
    await _serveStream(req, entry, url, headers, range.start, range.end,
        isRange: true);
  }

  /// 流式回放：首块先落袋才发响应头（源站此刻不可达 → 调用方 302）；
  /// 其余块边读边拉；中途拉块失败则截断收尾（播放器重拉该 Range，
  /// 与直连下源站断流同级——头已发出，302 已无可能）。
  Future<void> _serveStream(
    HttpRequest req,
    _Entry entry,
    String url,
    Map<String, String> headers,
    int start,
    int end, {
    required bool isRange,
  }) async {
    final total = entry.total!;
    try {
      await _ensureChunk(entry, chunkIndexOf(start), url, headers);
    } catch (_) {
      _redirect(req, url);
      return;
    }
    _touch(entry);
    final res = req.response;
    if (isRange) {
      res.statusCode = 206;
      res.headers.set(
          HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
    } else {
      res.statusCode = 200;
    }
    res.headers.set(HttpHeaders.contentTypeHeader, _contentTypeOf(url));
    res.headers.set(HttpHeaders.contentLengthHeader, end - start + 1);
    res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    var pos = start;
    while (pos <= end) {
      final idx = chunkIndexOf(pos);
      try {
        await _ensureChunk(entry, idx, url, headers);
      } catch (_) {
        debugPrint('[directCache] chunk $idx fetch failed mid-stream, '
            'aborting at $pos/$total');
        return;
      }
      // 单次只读当前块内一段（请求区间跨块时由循环推进，勿读穿块尾）
      final chunkEnd = min((idx + 1) * chunkSize, total) - 1;
      final to = end < chunkEnd ? end : chunkEnd;
      final data = await _readRange(entry, idx, pos, to);
      if (data == null) return;
      res.add(data);
      await res.flush();
      pos += data.length;
    }
  }

  /// 分块读盘（absStart..absEnd 闭区间，跨块由调用方循环）：长度不符
  /// 即 null（损坏块当缺失，调用方 _ensureChunk 会重拉）。
  Future<List<int>?> _readRange(
      _Entry entry, int index, int absStart, int absEnd) async {
    final file = File(_chunkPath(entry, index));
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      await raf.setPosition(absStart - index * chunkSize);
      final data = await raf.read(absEnd - absStart + 1);
      if (data.length != absEnd - absStart + 1) return null;
      return data;
    } catch (_) {
      return null;
    } finally {
      if (raf != null) {
        try {
          await raf.close();
        } catch (_) {}
      }
    }
  }

  // ============ 条目 / 探明 ============

  /// 取条目：未探明的地址先探 Range 能力（`GET bytes=0-0`，同刻并发去重）；
  /// 206 + Content-Range 带总长才建条目落盘，否则记失败时间、回 null
  /// （调用方 302），5 分钟内不再重探。
  Future<_Entry?> _entryFor(
      String url, Map<String, String> headers) async {
    await _ensureIndex();
    final key = _keyOf(url);
    var entry = _entries[key];
    if (entry != null && entry.total != null) return entry;
    if (entry != null &&
        entry.noRangeSince != null &&
        DateTime.now().difference(entry.noRangeSince!) < _probeRetry) {
      return null;
    }
    final probe = await _probeFor(key, url, headers);
    if (probe == null || probe.total == null || probe.total! <= 0) {
      entry ??= _Entry(key: key, dir: _dirFor(key));
      entry.noRangeSince = DateTime.now();
      _entries[key] = entry;
      return null;
    }
    entry ??= _Entry(key: key, dir: _dirFor(key));
    entry
      ..total = probe.total
      ..noRangeSince = null
      ..lastAccess = DateTime.now();
    _entries[key] = entry;
    try {
      await entry.dir.create(recursive: true);
    } catch (_) {}
    await _writeMeta(entry);
    return entry;
  }

  /// 探明去重：同地址同刻并发只探一次。清理放 async 体 finally 里——
  /// `??= future.whenComplete(() => map.remove(k))` 会把 whenComplete
  /// 产物自身存进 map，回调返回的正是它自己，永不完成。
  Future<_RangeFetch?> _probeFor(
      String key, String url, Map<String, String> headers) {
    final existing = _probeInflight[key];
    if (existing != null) return existing;
    final fut = _probeRun(key, url, headers);
    _probeInflight[key] = fut;
    return fut;
  }

  Future<_RangeFetch?> _probeRun(
      String key, String url, Map<String, String> headers) async {
    try {
      return await _rangeGet(url, headers, 0, 0);
    } finally {
      _probeInflight.remove(key);
    }
  }

  /// 分块取用：已落盘且长度吻合即命中；否则拉取（同块并发去重），
  /// 拉后复核长度，任何不符都抛给调用方 302/截断。
  Future<void> _ensureChunk(_Entry entry, int index, String url,
      Map<String, String> headers) async {
    final total = entry.total!;
    final start = index * chunkSize;
    if (start >= total) throw StateError('chunk $index out of range');
    final expected = min(chunkSize, total - start);
    final file = File(_chunkPath(entry, index));
    final stat = file.statSync();
    if (stat.type == FileSystemEntityType.file) {
      if (stat.size == expected) return;
      // 损坏块：删盘 + 销账，再重拉。销账按记账时的期望长度（块只在长度
      // 校验通过后入账），不是损坏文件的实际长度。
      try {
        await file.delete();
      } catch (_) {}
      if (entry.chunks.remove(index)) {
        entry.bytes -= expected;
        _totalBytes -= expected;
      }
    }
    await _fetchChunk(entry, index, url, headers);
    final after = file.statSync();
    if (after.type != FileSystemEntityType.file ||
        after.size != expected) {
      throw StateError('chunk $index invalid after fetch');
    }
  }

  /// 分块拉取（同块并发去重）：Range GET → 206 校验 → 临时文件 +
  /// rename 原子落盘 → 入账 + 触发淘汰。非 206 / 字节数不符 / 超时
  /// 一律抛（调用方降级）。清理放 async 体 finally 里（见 _probeFor）。
  Future<void> _fetchChunk(_Entry entry, int index, String url,
      Map<String, String> headers) {
    final inflightKey = '${entry.key}/$index';
    final existing = _chunkInflight[inflightKey];
    if (existing != null) return existing;
    final fut = _fetchChunkRun(entry, index, url, headers, inflightKey);
    _chunkInflight[inflightKey] = fut;
    return fut;
  }

  Future<void> _fetchChunkRun(_Entry entry, int index, String url,
      Map<String, String> headers, String inflightKey) async {
    try {
      await _fetchChunkInner(entry, index, url, headers);
    } finally {
      _chunkInflight.remove(inflightKey);
    }
  }

  Future<void> _fetchChunkInner(_Entry entry, int index, String url,
      Map<String, String> headers) async {
    final total = entry.total!;
    final start = index * chunkSize;
    final end = min(start + chunkSize, total) - 1;
    final fetched = await _rangeGet(url, headers, start, end);
    if (fetched == null || fetched.bytes.length != end - start + 1) {
      throw StateError('chunk $index fetch failed');
    }
    try {
      await entry.dir.create(recursive: true);
    } catch (_) {}
    final tmp = File('${entry.dir.path}/$index.tmp');
    await tmp.writeAsBytes(fetched.bytes, flush: true);
    final target = File(_chunkPath(entry, index));
    try {
      await tmp.rename(target.path);
    } catch (_) {
      // rename 极少数平台失败时改写直写（同目录同盘，内容等价）
      await target.writeAsBytes(fetched.bytes, flush: true);
      try {
        await tmp.delete();
      } catch (_) {}
    }
    entry.chunks.add(index);
    entry.bytes += fetched.bytes.length;
    _totalBytes += fetched.bytes.length;
    await _evict(protectKey: entry.key);
  }

  /// 单次 Range GET（手动跟随 ≤3 跳重定向，逐跳重带 Range 与源站头）：
  /// 206 且 Content-Range（如有）与请求区间一致才认；其余状态 / 超时 /
  /// 字节数不符一律 null。200 响应不 drain（体可能极大），直接强制
  /// 断连——200 即「源站无视 Range」，探明/拉块都按失败处理。
  Future<_RangeFetch?> _rangeGet(String url, Map<String, String> headers,
      int start, int end) async {
    var current = url;
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      final client = AppHttpClient.create(
          connectionTimeout: const Duration(seconds: 15));
      try {
        final auth = withBasicAuthUrl(current);
        final req = await client.openUrl('GET', Uri.parse(auth.url));
        auth.headers?.forEach(req.headers.set);
        req.followRedirects = false;
        req.headers.set('Range', 'bytes=$start-$end');
        headers.forEach((k, v) {
          final lk = k.toLowerCase();
          if (lk != 'range' && lk != 'host') req.headers.set(k, v);
        });
        final resp =
            await req.close().timeout(_fetchTimeout);
        if (resp.statusCode == 206) {
          final cr = resp.headers.value('content-range');
          if (cr != null && !_rangeMatches(cr, start, end)) return null;
          final total = cr == null ? null : _parseTotal(cr);
          final bytes = await resp
              .fold<List<int>>(<int>[], (acc, chunk) {
                acc.addAll(chunk);
                if (acc.length > end - start + 1) {
                  // 206 体超出请求区间（源站不守 Range）：不等读完，立即失败，
                  // 否则整文件会被 fold 全读进内存
                  throw StateError('range body too long');
                }
                return acc;
              })
              .timeout(const Duration(seconds: 60));
          if (bytes.length != end - start + 1) return null;
          return (bytes: bytes, total: total);
        }
        if (resp.statusCode >= 300 && resp.statusCode < 400) {
          final loc = resp.headers.value('location');
          if (loc == null || loc.isEmpty || hop == _maxRedirects) {
            return null;
          }
          current = Uri.parse(current).resolve(loc).toString();
          continue;
        }
        return null;
      } on TimeoutException {
        return null;
      } catch (_) {
        return null;
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  /// Content-Range `bytes S-E/T` 与请求区间一致（T 不校验，探明侧另取）
  static bool _rangeMatches(String contentRange, int start, int end) {
    final m = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$')
        .firstMatch(contentRange.trim());
    if (m == null) return false;
    return int.tryParse(m.group(1)!) == start &&
        int.tryParse(m.group(2)!) == end;
  }

  /// Content-Range `bytes S-E/T` 取总长 T（`*` / 非法为 null）
  static int? _parseTotal(String contentRange) {
    final m = RegExp(r'^bytes \d+-\d+/(\d+)$')
        .firstMatch(contentRange.trim());
    if (m == null) return null;
    final total = int.tryParse(m.group(1)!);
    return total != null && total > 0 ? total : null;
  }

  // ============ 磁盘索引 / 淘汰 ============

  Future<Directory> _cacheDir() async {
    if (_dir != null) return _dir!;
    final override = debugCacheDir;
    if (override != null) {
      _dir = Directory(override);
      return _dir!;
    }
    try {
      final tmp = await getTemporaryDirectory();
      _dir = Directory('${tmp.path}/direct_link_cache');
    } catch (_) {
      // path_provider 通道不可用时退系统临时目录（缓存丢了可重建）
      _dir = Directory('${Directory.systemTemp.path}/direct_link_cache');
    }
    return _dir!;
  }

  Directory _dirFor(String key) => Directory('${_dir!.path}/$key');

  String _chunkPath(_Entry entry, int index) =>
      '${entry.dir.path}/$index.chunk';

  String _keyOf(String url) => sha256.convert(utf8.encode(url)).toString();

  /// 索引懒加载（首次请求时一次）：扫根目录重建条目——meta 坏整条目删、
  /// 分块名非法/长度不符删、.tmp 残留删；失败整段吞掉（缓存可重建，
  /// 索引丢了最多回源重拉）。
  Future<void> _ensureIndex() async {
    if (_indexLoaded) return;
    final pending = _indexFuture ??= _loadIndex();
    try {
      await pending;
    } catch (_) {}
    _indexLoaded = true;
    _indexFuture = null;
  }

  Future<void> _loadIndex() async {
    final dir = await _cacheDir();
    try {
      await dir.create(recursive: true);
    } catch (_) {
      return;
    }
    List<FileSystemEntity> kids;
    try {
      kids = await dir.list().toList();
    } catch (_) {
      return;
    }
    for (final kid in kids) {
      if (kid is! Directory) continue;
      try {
        await _loadEntry(kid);
      } catch (_) {}
    }
  }

  Future<void> _loadEntry(Directory dir) async {
    final metaFile = File('${dir.path}/meta.json');
    String raw;
    try {
      raw = await metaFile.readAsString();
    } catch (_) {
      return;
    }
    final meta = JsonUtils.parseMap(raw);
    final total = meta?['total'];
    if (total is! int || total <= 0) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
      return;
    }
    final key = _baseName(dir.path);
    final entry = _Entry(key: key, dir: dir, total: total);
    var bytes = 0;
    await for (final ent in dir.list()) {
      if (ent is! File) continue;
      final name = _baseName(ent.path);
      if (name == 'meta.json') continue;
      if (name.endsWith('.tmp')) {
        try {
          await ent.delete();
        } catch (_) {}
        continue;
      }
      if (!name.endsWith('.chunk')) continue;
      final idx =
          int.tryParse(name.substring(0, name.length - '.chunk'.length));
      if (idx == null) {
        try {
          await ent.delete();
        } catch (_) {}
        continue;
      }
      final expected = min(chunkSize, total - idx * chunkSize);
      if (expected <= 0) {
        try {
          await ent.delete();
        } catch (_) {}
        continue;
      }
      final size = await ent.length();
      if (size != expected) {
        try {
          await ent.delete();
        } catch (_) {}
        continue;
      }
      entry.chunks.add(idx);
      bytes += size;
    }
    entry.bytes = bytes;
    try {
      entry.lastAccess = metaFile.lastModifiedSync();
    } catch (_) {}
    _entries[key] = entry;
    _totalBytes += bytes;
  }

  Future<void> _writeMeta(_Entry entry) async {
    try {
      await File('${entry.dir.path}/meta.json').writeAsString(
          JsonUtils.encode({'total': entry.total}),
          flush: true);
    } catch (_) {}
  }

  /// LRU 触点：内存时间立即刷新，meta mtime 异步跟进（失败无害）
  void _touch(_Entry entry) {
    entry.lastAccess = DateTime.now();
    unawaited(_touchMeta(entry));
  }

  Future<void> _touchMeta(_Entry entry) async {
    try {
      await File('${entry.dir.path}/meta.json')
          .setLastModified(DateTime.now());
    } catch (_) {}
  }

  /// 淘汰：超上限时先整条目删最久未用的（写盘中的条目受保护）；单一条目
  /// 独自超上限时（单个文件 >256MB）再按分块 mtime 删其最旧块——滑窗
  /// 语义，播过的位置可丢，未播/刚播的留着。
  Future<void> _evict({String? protectKey}) async {
    if (_totalBytes <= debugMaxBytes) return;
    final ordered = _entries.values.toList()
      ..sort((a, b) => a.lastAccess.compareTo(b.lastAccess));
    for (final e in ordered) {
      if (_totalBytes <= debugMaxBytes) break;
      if (e.key == protectKey) continue;
      await _deleteEntry(e);
    }
    if (_totalBytes <= debugMaxBytes) return;
    _Entry? biggest;
    for (final e in _entries.values) {
      if (biggest == null || e.bytes > biggest.bytes) biggest = e;
    }
    if (biggest != null) await _trimEntry(biggest);
  }

  Future<void> _deleteEntry(_Entry e) async {
    _entries.remove(e.key);
    _totalBytes -= e.bytes;
    try {
      await e.dir.delete(recursive: true);
    } catch (_) {}
  }

  Future<void> _trimEntry(_Entry e) async {
    final files = <(File, DateTime)>[];
    await for (final ent in e.dir.list()) {
      if (ent is! File || !ent.path.endsWith('.chunk')) continue;
      try {
        files.add((ent, ent.lastModifiedSync()));
      } catch (_) {}
    }
    files.sort((a, b) => a.$2.compareTo(b.$2));
    for (final (f, _) in files) {
      if (_totalBytes <= debugMaxBytes) break;
      final name = _baseName(f.path);
      final idx =
          int.tryParse(name.substring(0, name.length - '.chunk'.length));
      try {
        await f.delete();
      } catch (_) {
        continue;
      }
      // 销账按记账时的期望长度（见 _ensureChunk）；名非法/总长未知的块
      // 从未入账，只删盘不销账。
      if (idx == null) continue;
      final total = e.total;
      if (total == null) continue;
      final expectedLen = min(chunkSize, total - idx * chunkSize);
      if (expectedLen > 0 && e.chunks.remove(idx)) {
        e.bytes -= expectedLen;
        _totalBytes -= expectedLen;
      }
    }
  }

  // ============ 小工具 ============

  /// 路径末段（跨平台分隔符；末尾空段丢弃——Directory.uri 的 pathSegments
  /// 在目录尾斜杠下会带空段，不可直接取 last）
  static String _baseName(String path) {
    final parts = path
        .split(Platform.pathSeparator)
        .where((s) => s.isNotEmpty)
        .toList();
    return parts.isEmpty ? '' : parts.last;
  }

  static Map<String, String> _parseHeaders(String raw) {
    if (raw.isEmpty) return const {};
    final decoded = JsonUtils.parseMap(raw);
    if (decoded == null) return const {};
    return decoded.map((k, v) => MapEntry(k, v?.toString() ?? ''));
  }

  /// 上游后缀 → Content-Type（只列缓存准入的容器后缀，其余 octet-stream）
  static String _contentTypeOf(String url) {
    final path = url.toLowerCase().split('?').first.split('#').first;
    final dot = path.lastIndexOf('.');
    final ext = dot < 0 ? '' : path.substring(dot + 1);
    return switch (ext) {
      'mp4' || 'm4v' => 'video/mp4',
      'mkv' => 'video/x-matroska',
      'webm' => 'video/webm',
      'avi' => 'video/x-msvideo',
      'mov' => 'video/quicktime',
      'flv' => 'video/x-flv',
      _ => 'application/octet-stream',
    };
  }
}
