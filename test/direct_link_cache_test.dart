/// 直链磁盘缓存单测（2.1.27）：
/// - isCacheableDirectLink 准入矩阵（容器后缀 / HLS-DASH-音频-分片排除）
/// - buildCacheUrl 纯函数（url/headers 往返）
/// - parseRange 解析矩阵
/// - applyDirectCache / applyPlayRewrites 收口守卫矩阵
/// - /directCache 路由（裸 HttpServer 直挂 handler + 本地假源站）：
///   206 分块服务、源站挂了仍从磁盘出、跨块 seek、源站无 Range → 302、
///   400/POST 降级、损坏块重拉、LRU 淘汰
library;

import 'dart:convert' show jsonDecode, utf8;
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/gateway/direct_link_cache.dart';
import 'package:ds_player/services/t4/play_resolver.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

/// 确定性假源站：固定字节 + 可选 Range 支持
class _FakeOrigin {
  final HttpServer server;
  final List<int> bytes;
  bool supportRange;

  _FakeOrigin(this.server, this.bytes, {this.supportRange = true});

  String get base => 'http://127.0.0.1:${server.port}';

  static Future<_FakeOrigin> start({
    required int size,
    bool supportRange = true,
  }) async {
    final bytes = List<int>.generate(size, (i) => (i * 7 + 3) % 256);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = _FakeOrigin(server, bytes, supportRange: supportRange);
    server.listen((req) async {
      try {
        final range = req.headers.value('range');
        if (origin.supportRange && range != null) {
          final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
          if (m != null) {
            final start = int.parse(m.group(1)!);
            final endRaw = m.group(2)!;
            final end = endRaw.isEmpty
                ? bytes.length - 1
                : int.parse(endRaw);
            final clampedEnd =
                end >= bytes.length ? bytes.length - 1 : end;
            if (start >= bytes.length) {
              req.response.statusCode = 416;
              req.response.headers.set(
                  'content-range', 'bytes */${bytes.length}');
            } else {
              req.response.statusCode = 206;
              req.response.headers.set('content-range',
                  'bytes $start-$clampedEnd/${bytes.length}');
              req.response.headers
                  .set('content-length', clampedEnd - start + 1);
              req.response.add(bytes.sublist(start, clampedEnd + 1));
            }
            await req.response.close();
            return;
          }
        }
        req.response.statusCode = 200;
        req.response.headers.set('content-length', bytes.length);
        req.response.add(bytes);
        await req.response.close();
      } catch (_) {
        try {
          await req.response.close();
        } catch (_) {}
      }
    });
    return origin;
  }

  Future<void> close() => server.close(force: true);
}

void main() {
  setUpAll(initTestEnv);
  setUp(() async {
    await resetAllBoxes();
    LocalGatewayPort.value = 9978;
  });
  tearDown(() {
    LocalGatewayPort.value = null;
  });

  group('isCacheableDirectLink 准入', () {
    test('渐进式视频容器后缀 → true（含 query / 大写）', () {
      for (final u in [
        'https://a.com/v.mp4',
        'https://a.com/v.MKV',
        'https://a.com/v.webm?token=1&x=2',
        'https://a.com/v.avi',
        'https://a.com/v.mov',
        'https://a.com/v.m4v',
        'https://a.com/v.flv#frag',
      ]) {
        expect(PlayResolver.isCacheableDirectLink(u), isTrue, reason: u);
      }
    });

    test('HLS / DASH / 音频 / 分片 / 无后缀 → false', () {
      for (final u in [
        'https://a.com/v.m3u8',
        'https://a.com/v.mpd',
        'https://a.com/v.ts',
        'https://a.com/v.mp3',
        'https://a.com/v.m4a',
        'https://a.com/v.aac',
        'https://a.com/play.php?id=1',
        'https://a.com/video/abc123',
        // 后缀只在 query 里不算
        'https://a.com/play?url=a.mp4',
      ]) {
        expect(PlayResolver.isCacheableDirectLink(u), isFalse, reason: u);
      }
    });
  });

  group('buildCacheUrl 纯函数', () {
    test('query 的 url/headers 可往返解析', () {
      final wrapped = DirectLinkCache.buildCacheUrl(
        'https://a.com/v/x.mp4?token=1',
        const {'Referer': 'https://a.com/'},
        9978,
      );
      expect(wrapped.startsWith('http://127.0.0.1:9978/directCache?'),
          isTrue);
      final uri = Uri.parse(wrapped);
      expect(uri.path, '/directCache');
      expect(uri.queryParameters['url'], 'https://a.com/v/x.mp4?token=1');
      expect(jsonDecode(uri.queryParameters['headers']!),
          {'Referer': 'https://a.com/'});
    });
  });

  group('parseRange', () {
    test('开区间 / 闭区间 / 超长夹断', () {
      expect(DirectLinkCache.parseRange('bytes=0-', 1000),
          (start: 0, end: 999));
      expect(DirectLinkCache.parseRange('bytes=100-200', 1000),
          (start: 100, end: 200));
      expect(DirectLinkCache.parseRange('bytes=100-99999', 1000),
          (start: 100, end: 999));
    });

    test('后缀 / 多段 / 非法 / 缺头 → null', () {
      expect(DirectLinkCache.parseRange('bytes=-100', 1000), isNull);
      expect(
          DirectLinkCache.parseRange('bytes=0-99,200-299', 1000), isNull);
      expect(DirectLinkCache.parseRange('garbage', 1000), isNull);
      expect(DirectLinkCache.parseRange('bytes=500-100', 1000), isNull);
      expect(DirectLinkCache.parseRange(null, 1000), isNull);
    });
  });

  group('applyDirectCache 收口', () {
    test('mp4 直链：包裹 + rawUrl 存档 + headers 保留 + 画质同包', () {
      final r = PlayResolver.applyDirectCache(const T4PlayResult(
        type: PlayType.direct,
        url: 'https://a.com/v/x.mp4',
        headers: {'Referer': 'https://a.com/'},
        qualities: [
          T4Quality(name: '标清', url: 'https://a.com/v/sd.mp4'),
          // 非容器画质项不包
          T4Quality(name: '清单', url: 'https://a.com/v/hd.m3u8'),
        ],
      ));
      expect(r.url.startsWith('http://127.0.0.1:9978/directCache?'), isTrue);
      expect(r.rawUrl, 'https://a.com/v/x.mp4');
      expect(r.rawHeaders, {'Referer': 'https://a.com/'});
      expect(r.headers, {'Referer': 'https://a.com/'});
      expect(r.qualities[0].url.startsWith('http://127.0.0.1:9978/directCache?'),
          isTrue);
      expect(r.qualities[1].url, 'https://a.com/v/hd.m3u8');
    });

    test('守卫矩阵：非 direct / m3u8 / 音乐 / 本地 / 回环 / 网关未起 / allow=false 均原样返回', () {
      const mp4 = T4PlayResult(
          type: PlayType.direct, url: 'https://a.com/v/x.mp4');
      // 非 direct
      final parse = PlayResolver.applyDirectCache(const T4PlayResult(
          type: PlayType.parse,
          url: 'https://a.com/v/x.mp4',
          parseUrl: 'https://jx.example.com/'));
      expect(parse.url, 'https://a.com/v/x.mp4');
      // m3u8 不动
      final m3u8 = PlayResolver.applyDirectCache(const T4PlayResult(
          type: PlayType.direct, url: 'https://a.com/v/x.m3u8'));
      expect(m3u8.url, 'https://a.com/v/x.m3u8');
      // 音乐直链不动
      final music = PlayResolver.applyDirectCache(const T4PlayResult(
          type: PlayType.direct,
          url: 'https://a.com/v/x.mp4',
          musicHint: true));
      expect(music.url, 'https://a.com/v/x.mp4');
      // 本地文件不动
      final local = PlayResolver.applyDirectCache(const T4PlayResult(
          type: PlayType.direct, url: 'file:///sdcard/a.mp4'));
      expect(local.url, 'file:///sdcard/a.mp4');
      // 本机回环地址不动（防重复包裹）
      for (final u in [
        'http://127.0.0.1:9978/directCache?url=https%3A%2F%2Fa.com%2Fx.mp4',
        'http://127.0.0.1:9978/file/storage/emulated/0/a.mp4',
      ]) {
        final r =
            PlayResolver.applyDirectCache(T4PlayResult(type: PlayType.direct, url: u));
        expect(r.url, u, reason: u);
      }
      // 网关未起
      LocalGatewayPort.value = null;
      final noPort = PlayResolver.applyDirectCache(mp4);
      expect(noPort.url, 'https://a.com/v/x.mp4');
      LocalGatewayPort.value = 9978;
      // allow=false
      final disallowed =
          PlayResolver.applyDirectCache(mp4, allow: false);
      expect(disallowed.url, 'https://a.com/v/x.mp4');
    });

    test('代理改写后地址：按 rawUrl 判定容器、包改写后地址', () {
      final r = PlayResolver.applyDirectCache(const T4PlayResult(
        type: PlayType.direct,
        // 改写后 URL 无明文 .mp4——判定必须走 rawUrl
        url: 'https://drpys.example.com/unified-proxy?form=base64&url=eyJh',
        rawUrl: 'https://orig.com/v/x.mp4',
        rawHeaders: {'User-Agent': 'x'},
      ));
      expect(r.url.startsWith('http://127.0.0.1:9978/directCache?'), isTrue);
      // 包的是改写后地址（缓存拉代理地址取流）
      expect(Uri.parse(r.url).queryParameters['url'],
          'https://drpys.example.com/unified-proxy?form=base64&url=eyJh');
      expect(r.rawUrl, 'https://orig.com/v/x.mp4');
      expect(r.rawHeaders, {'User-Agent': 'x'});
    });
  });

  group('applyPlayRewrites 三层收口', () {
    test('mp4 直链默认进缓存；allowDiskCache=false 则不动', () {
      final r = PlayResolver.applyPlayRewrites(
        const T4PlayResult(
            type: PlayType.direct, url: 'https://a.com/v/x.mp4'),
        'https://api.example.com',
      );
      expect(r.url.startsWith('http://127.0.0.1:9978/directCache?'), isTrue);
      expect(r.rawUrl, 'https://a.com/v/x.mp4');
      final off = PlayResolver.applyPlayRewrites(
        const T4PlayResult(
            type: PlayType.direct, url: 'https://a.com/v/x.mp4'),
        'https://api.example.com',
        allowDiskCache: false,
      );
      expect(off.url, 'https://a.com/v/x.mp4');
    });

    test('m3u8 不进缓存（fixad 关时原样返回）', () {
      final r = PlayResolver.applyPlayRewrites(
        const T4PlayResult(
            type: PlayType.direct, url: 'https://a.com/v/x.m3u8'),
        'https://api.example.com',
      );
      expect(r.url, 'https://a.com/v/x.m3u8');
    });
  });

  group('/directCache 路由（裸 HttpServer 直挂 handler + 假源站）', () {
    late Directory cacheDir;
    late HttpServer cacheServer;
    late String cacheBase;
    late _FakeOrigin origin;

    Future<(int, Map<String, String>, List<int>)> get(
      String path, {
      String? range,
      String method = 'GET',
    }) async {
      final client = HttpClient();
      try {
        final req = await client.openUrl(method, Uri.parse('$cacheBase$path'));
        req.followRedirects = false;
        if (range != null) req.headers.set('range', range);
        final resp = await req.close();
        final headers = <String, String>{};
        resp.headers.forEach((k, v) => headers[k] = v.join(','));
        final body = await resp.fold<List<int>>(<int>[], (acc, chunk) {
          acc.addAll(chunk);
          return acc;
        });
        return (resp.statusCode, headers, body);
      } finally {
        client.close();
      }
    }

    String cacheUrl(String upstream) => DirectLinkCache.buildCacheUrl(
        upstream, const {}, cacheServer.port);

    String cachePath(String upstream) {
      final uri = Uri.parse(cacheUrl(upstream));
      return '${uri.path}?${uri.query}';
    }

    String keyOf(String upstream) =>
        sha256.convert(utf8.encode(upstream)).toString();

    setUp(() async {
      cacheDir = await Directory.systemTemp.createTemp('direct_cache_test');
      DirectLinkCache.debugCacheDir = cacheDir.path;
      DirectLinkCache.instance.resetForTest();
      origin = await _FakeOrigin.start(size: 600 * 1024);
      cacheServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        ..listen((req) async {
          await DirectLinkCache.instance.handle(req);
          await req.response.close();
        });
      cacheBase = 'http://127.0.0.1:${cacheServer.port}';
    });

    tearDown(() async {
      await cacheServer.close(force: true);
      await origin.close();
      DirectLinkCache.instance.resetForTest();
      DirectLinkCache.debugCacheDir = null;
      DirectLinkCache.debugMaxBytes = DirectLinkCache.maxBytes;
      await deleteTempDirBestEffort(cacheDir);
    });

    test('Range 请求 206 + 内容与源站一致', () async {
      final upstream = '${origin.base}/v.mp4';
      final (status, headers, body) = await get(
        cachePath(upstream),
        range: 'bytes=0-1023',
      );
      expect(status, 206);
      expect(headers['content-range'], 'bytes 0-1023/614400');
      expect(headers['content-length'], '1024');
      expect(body, origin.bytes.sublist(0, 1024));
    });

    test('跨块 seek：区间跨 256KB 块边界仍拼对', () async {
      final upstream = '${origin.base}/v.mp4';
      final (status, _, body) = await get(
        cachePath(upstream),
        range: 'bytes=520000-530000',
      );
      expect(status, 206);
      expect(body, origin.bytes.sublist(520000, 530001));
    });

    test('源站挂了仍从磁盘出 206/200（二刷命中）', () async {
      final upstream = '${origin.base}/v.mp4';
      final path = cachePath(upstream);
      // 整文件拉一遍预热全部 3 块
      final (warmStatus, _, warmBody) =
          await get(path, range: 'bytes=0-');
      expect(warmStatus, 206);
      expect(warmBody, origin.bytes);
      await origin.close();
      // Range 命中磁盘
      final (status, _, body) =
          await get(path, range: 'bytes=300000-300999');
      expect(status, 206);
      expect(body, origin.bytes.sublist(300000, 301000));
      // 无 Range 整文件也从磁盘出
      final (fullStatus, _, fullBody) = await get(path);
      expect(fullStatus, 200);
      expect(fullBody, origin.bytes);
    });

    test('源站不支持 Range → 302 回源直连', () async {
      origin.supportRange = false;
      final upstream = '${origin.base}/v.mp4';
      final (status, headers, _) = await get(
        cachePath(upstream),
        range: 'bytes=0-1023',
      );
      expect(status, 302);
      expect(headers['location'], upstream);
    });

    test('缺 url → 400；POST → 302 回源', () async {
      final (badStatus, _, _) = await get('/directCache');
      expect(badStatus, 400);
      final upstream = '${origin.base}/v.mp4';
      final (postStatus, headers, _) = await get(
        cachePath(upstream),
        method: 'POST',
      );
      expect(postStatus, 302);
      expect(headers['location'], upstream);
    });

    test('损坏块重拉：块文件长度不对即视为缺失', () async {
      final upstream = '${origin.base}/v.mp4';
      final path = cachePath(upstream);
      final (firstStatus, _, _) =
          await get(path, range: 'bytes=0-1023');
      expect(firstStatus, 206);
      // 砍坏 0 号块（写 10 字节）
      final chunk0 = File('${cacheDir.path}/${keyOf(upstream)}/0.chunk');
      expect(chunk0.existsSync(), isTrue);
      await chunk0.writeAsBytes(List<int>.filled(10, 0));
      final (status, _, body) =
          await get(path, range: 'bytes=0-99');
      expect(status, 206);
      expect(body, origin.bytes.sublist(0, 100));
      expect(await chunk0.length(), DirectLinkCache.chunkSize);
    });

    test('LRU 淘汰：超上限删最久未用条目', () async {
      DirectLinkCache.debugMaxBytes = 3 * DirectLinkCache.chunkSize;
      final upstreamA = '${origin.base}/a.mp4';
      final upstreamB = '${origin.base}/b.mp4';
      final pathA = cachePath(upstreamA);
      final pathB = cachePath(upstreamB);
      final (statusA, _, bodyA) = await get(pathA, range: 'bytes=0-');
      expect(statusA, 206);
      expect(bodyA, origin.bytes);
      final (statusB, _, bodyB) = await get(pathB, range: 'bytes=0-');
      expect(statusB, 206);
      expect(bodyB, origin.bytes);
      // A 整条目被淘汰，B 留着；总量不超上限
      expect(
          Directory('${cacheDir.path}/${keyOf(upstreamA)}').existsSync(),
          isFalse);
      expect(
          Directory('${cacheDir.path}/${keyOf(upstreamB)}').existsSync(),
          isTrue);
      var total = 0;
      await for (final ent in cacheDir.list(recursive: true)) {
        if (ent is File && ent.path.endsWith('.chunk')) {
          total += await ent.length();
        }
      }
      expect(total <= DirectLinkCache.debugMaxBytes, isTrue);
    });
  });
}
