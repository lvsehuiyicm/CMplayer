import 'dart:convert' show jsonEncode;
import 'dart:io' show ContentType, HttpServer;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/t4/play_resolver.dart'
    show PlayResolver, hlsBySuffix, probeStream;
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

/// 本地 mock T4 服务：按 play 参数返回直链/自定义协议载荷
class _MockServer {
  late final HttpServer server;
  late final String base;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final play = req.uri.queryParameters['play'] ?? '';
      String body;
      if (play == 'novel_plain') {
        // 阅读源：整章正文 JSON 内联在 novel:// 后
        body = jsonEncode({
          'parse': 0,
          'url':
              'novel://${jsonEncode({'title': '第1章 起点', 'content': '第一段\n第二段'})}',
          'header': {'User-Agent': 'UA-Play'},
        });
      } else if (play == 'novel_encoded') {
        // 兼容形态：载荷整体 URL 编码
        final payload = Uri.encodeFull(
          'novel://${jsonEncode({'title': '第2章', 'content': '正文'})}',
        );
        body = jsonEncode({'parse': 0, 'url': payload});
      } else if (play == 'pics') {
        body = jsonEncode({
          'parse': 0,
          'url': 'pics://http://img.example/001.jpg@Referer=http://r'
              '&&http://img.example/002.jpg'
              '&&',
          'headers': {'Referer': 'http://play-ref', 'User-Agent': 'UA-P'},
        });
      } else if (play == 'music_lazy') {
        // 音乐源 lazy（docs/music/MUSIC-PLAYER-DESIGN.md 歌词适配）：多画质扁平
        // 数组 + lrc 歌词 + pic 单曲封面 + header 单数键
        body = jsonEncode({
          'parse': 0,
          'url': ['SQ无损', 'http://cdn.example/a.flac', '标准', 'http://cdn.example/a.mp3'],
          'header': {'User-Agent': 'UA-Music'},
          'lrc': '[00:01.00]第一句\n[00:05]第二句',
          'pic': 'http://img.example/song.jpg',
        });
      } else if (play == 'music_nolrc') {
        body = jsonEncode({
          'parse': 0,
          'url': 'http://cdn.example/b.mp3',
          'lrc': '',
          'cover': 'http://img.example/alias.jpg',
        });
      } else if (play == 'music_scheme') {
        // music:// 音频直链声明：剥前缀当音频，musicHint 标记随产物
        body = jsonEncode({
          'parse': 0,
          'url': 'music://http://cdn.example/c.mp3',
        });
      } else if (play == 'music_scheme_nosuffix') {
        // 无后缀直链：music:// 是唯一的音频语义来源
        body = jsonEncode({
          'parse': 0,
          'url': 'music://http://cdn.example/kit.php?id=1',
        });
      } else if (play == 'music_scheme_array') {
        // 多画质数组逐项剥离（混合带/不带前缀项）
        body = jsonEncode({
          'parse': 0,
          'url': [
            'SQ无损',
            'music://http://cdn.example/d.flac',
            '标准',
            'http://cdn.example/d.mp3',
          ],
        });
      } else if (play == 'plain_direct') {
        // 回归：普通直链不带 hint
        body = jsonEncode({'parse': 0, 'url': 'http://cdn.example/e.mp4'});
      } else if (play == 'subs_protocol') {
        // 源侧字幕下发（SUBTITLE-DESIGN.md §八 P2，FongMi Result.subs 同构）
        body = jsonEncode({
          'parse': 0,
          'url': 'http://cdn.example/f.mp4',
          'subs': [
            {
              'name': '简体中文',
              'url': 'http://cdn.example/zh.srt',
              'lang': 'chi',
              'format': 'srt',
            },
            {'name': '坏条目', 'url': ''},
            'not_a_map',
          ],
        });
      } else if (play == 'subs_absent') {
        // 协议字段缺失：解析为空表零感（服务端未支持前）
        body = jsonEncode({'parse': 0, 'url': 'http://cdn.example/g.mp4'});
      } else if (play == 'webview_direct') {
        // 显式嗅探标记：源作者直接把网页地址塞进 parse:0 直链响应
        body = jsonEncode({'parse': 0, 'url': 'webview://http://page.example/play/1'});
      } else if (play == 'video_sniff') {
        // parse:1 嗅探型响应同样可带前缀：只剥前缀，type 不变
        body = jsonEncode({'parse': 1, 'url': 'video://http://page.example/live/2'});
      } else if (play == 'webview_array') {
        // 多画质混前缀：主 url 命中 → 整体转嗅探；数组逐项剥离
        body = jsonEncode({
          'parse': 0,
          'url': ['标清', 'webview://http://page.example/a', '高清', 'http://cdn.example/hd.m3u8'],
        });
      } else {
        body = jsonEncode({'parse': 0, 'url': 'http://cdn.example/v.m3u8'});
      }
      req.response.headers.contentType =
          ContentType('application', 'json', charset: 'utf-8');
      req.response.write(body);
      await req.response.close();
    });
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  late _MockServer mock;

  setUpAll(() async {
    await initTestEnv();
    mock = _MockServer();
    await mock.start();
  });

  tearDownAll(() => mock.stop());

  PlayResolver resolver() => PlayResolver(T4Client(
      T4Site(key: 'src', name: 'src', api: mock.base)));

  test('resolve 出口识别 novel:// → PlayType.novel，url 原样保留载荷', () async {
    final result = await resolver().resolve(playUrl: 'novel_plain');
    expect(result.type, PlayType.novel);
    expect(result.url, startsWith('novel://{'));
    expect(result.headers['User-Agent'], 'UA-Play');
  });

  test('resolve 出口识别 pics:// → PlayType.pics', () async {
    final result = await resolver().resolve(playUrl: 'pics');
    expect(result.type, PlayType.pics);
    expect(result.url, startsWith('pics://http'));
  });

  test('http 直链不受 retag 影响（回归：视频链路无感知）', () async {
    final result = await resolver().resolve(playUrl: 'plain');
    expect(result.type, PlayType.direct);
  });

  test('stripSniffScheme：剥前缀、裸域名补 https、纯前缀与非命中原样', () {
    expect(
      PlayResolver.stripSniffScheme('webview://http://p.example/a'),
      ('http://p.example/a', true),
    );
    expect(
      PlayResolver.stripSniffScheme('video://p.example/b'),
      ('https://p.example/b', true),
    );
    expect(
      PlayResolver.stripSniffScheme('http://cdn.example/v.m3u8'),
      ('http://cdn.example/v.m3u8', false),
    );
    expect(PlayResolver.stripSniffScheme('webview://'), ('webview://', false));
  });

  test('resolve 出口：webview:// 前缀 parse:0 → 转 sniff 并剥前缀', () async {
    final result = await resolver().resolve(playUrl: 'webview_direct');
    expect(result.type, PlayType.sniff);
    expect(result.url, 'http://page.example/play/1');
  });

  test('resolve 出口：video:// 前缀 parse:1 嗅探型 → 只剥前缀保持 sniff', () async {
    final result = await resolver().resolve(playUrl: 'video_sniff');
    expect(result.type, PlayType.sniff);
    expect(result.url, 'http://page.example/live/2');
  });

  test('resolve 出口：多画质混前缀主 url 命中转 sniff，数组逐项剥离', () async {
    final result = await resolver().resolve(playUrl: 'webview_array');
    expect(result.type, PlayType.sniff);
    expect(result.url, 'http://page.example/a');
    expect(result.qualities.map((q) => q.url).toList(),
        ['http://page.example/a', 'http://cdn.example/hd.m3u8']);
  });

  test('parseNovelPayload：直接 JSON 形态（标杆源主路径）', () {
    final content = PlayResolver.parseNovelPayload(
        'novel://${jsonEncode({'title': '第1章 起点', 'content': '第一段\n第二段'})}');
    expect(content.title, '第1章 起点');
    expect(content.content, '第一段\n第二段');
  });

  test('parseNovelPayload：URL 编码形态兼容（宽松序）', () {
    final encoded = Uri.encodeFull(
        'novel://${jsonEncode({'title': '第2章', 'content': '正文'})}');
    final content = PlayResolver.parseNovelPayload(encoded);
    expect(content.title, '第2章');
    expect(content.content, '正文');
  });

  test('parseNovelPayload：垃圾载荷抛 FormatException', () {
    expect(() => PlayResolver.parseNovelPayload('novel://not-json'),
        throwsFormatException);
  });

  test('parsePicsPayload：&& 切分 + 空项过滤 + @尾缀与 play headers 合并', () {
    final comic = PlayResolver.parsePicsPayload(
      'pics://http://img/1.jpg@Referer=http://r&&http://img/2.jpg&&',
      playHeaders: {'Referer': 'http://play-ref', 'User-Agent': 'UA-P'},
    );
    expect(comic.images.length, 2);
    // 单图 @尾缀优先：Referer 覆盖，UA 继承 play headers
    expect(comic.images[0].url, 'http://img/1.jpg');
    expect(comic.images[0].headers['Referer'], 'http://r');
    expect(comic.images[0].headers['User-Agent'], 'UA-P');
    // 无 @尾缀的图直接继承 play headers
    expect(comic.images[1].headers['Referer'], 'http://play-ref');
  });

  test('parsePicsPayload：段内重复 pics:// 前缀剥离（源侧常见错误形态容错）', () {
    final comic = PlayResolver.parsePicsPayload(
      'pics://file://a.jpg&&pics://file://b.jpg&&pics://file://c.jpg',
    );
    expect(comic.images.map((e) => e.url).toList(),
        ['file://a.jpg', 'file://b.jpg', 'file://c.jpg']);
  });

  test('音乐源 lazy：多画质数组 + lrc/pic 随直链产物解析（header 单数键）', () async {
    final result = await resolver().resolve(playUrl: 'music_lazy');
    expect(result.type, PlayType.direct);
    expect(result.qualities.length, 2);
    expect(result.qualities.first.name, 'SQ无损');
    expect(result.url, 'http://cdn.example/a.flac');
    expect(result.headers['User-Agent'], 'UA-Music');
    expect(result.lrc, '[00:01.00]第一句\n[00:05]第二句');
    expect(result.pic, 'http://img.example/song.jpg');
  });

  test('音乐源 lazy：lrc 空 = 无歌词；pic 缺省回落 cover 别名键', () async {
    final result = await resolver().resolve(playUrl: 'music_nolrc');
    expect(result.type, PlayType.direct);
    expect(result.lrc, isEmpty);
    expect(result.pic, 'http://img.example/alias.jpg');
  });

  test('视频源直链无 lrc/pic：字段缺省不炸', () async {
    final result = await resolver().resolve(playUrl: 'v.m3u8');
    expect(result.type, PlayType.direct);
    expect(result.lrc, isEmpty);
    expect(result.pic, isEmpty);
  });

  test('music:// 单直链：前缀剥离 + musicHint 标记', () async {
    final result = await resolver().resolve(playUrl: 'music_scheme');
    expect(result.type, PlayType.direct);
    expect(result.url, 'http://cdn.example/c.mp3');
    expect(result.musicHint, isTrue);
  });

  test('music:// 无后缀直链：剥前缀保留完整 url，hint 是唯一音频语义', () async {
    final result = await resolver().resolve(playUrl: 'music_scheme_nosuffix');
    expect(result.type, PlayType.direct);
    expect(result.url, 'http://cdn.example/kit.php?id=1');
    expect(result.musicHint, isTrue);
  });

  test('music:// 多画质数组：逐项剥离混合前缀，整体置 hint', () async {
    final result = await resolver().resolve(playUrl: 'music_scheme_array');
    expect(result.type, PlayType.direct);
    expect(result.musicHint, isTrue);
    expect(result.qualities.length, 2);
    expect(result.qualities[0].name, 'SQ无损');
    expect(result.qualities[0].url, 'http://cdn.example/d.flac');
    expect(result.qualities[1].url, 'http://cdn.example/d.mp3');
    expect(result.url, 'http://cdn.example/d.flac');
  });

  test('非 jar 直链快路径：http 媒体直链不调 playRaw、原样直链', () async {
    // mock playRaw 默认回 cdn.example/v.m3u8；快路径应原样回集地址
    const direct = 'https://cdn.example/direct/index.m3u8';
    final result = await resolver().resolve(playUrl: direct);
    expect(result.type, PlayType.direct);
    expect(result.url, direct);
  });

  test('jar 直链经蜘蛛失败回落直链（2.2.60 XBPQ 旺旺：快路径跳过 '
      'playerContent 的 WAF 处理、OK 同线能播）', () async {
    // 测试环境无 jar 桥通道，playerContent 必抛错 → 回落集地址直链，
    // 不把本来能播的直链变成解析失败
    const direct = 'https://svip.example/2026-12-09/x/index.m3u8';
    final jarResolver = PlayResolver(T4Client(T4Site(
      key: 'xbpq',
      name: '旺旺',
      api: 'csp_XBPQ',
      sourceType: 'jar-online',
    )));
    final result = await jarResolver.resolve(playUrl: direct, flag: '线路③');
    expect(result.type, PlayType.direct);
    expect(result.url, direct);
  });

  test('普通直链：不带 musicHint（回归）', () async {
    final result = await resolver().resolve(playUrl: 'plain_direct');
    expect(result.type, PlayType.direct);
    expect(result.url, 'http://cdn.example/e.mp4');
    expect(result.musicHint, isFalse);
  });

  test('subs 协议：字幕数组解析透传（坏条目过滤/字段缺失空表）', () async {
    final r1 = await resolver().resolve(playUrl: 'subs_protocol');
    expect(r1.type, PlayType.direct);
    expect(r1.subs, hasLength(1));
    expect(r1.subs.first.name, '简体中文');
    expect(r1.subs.first.url, 'http://cdn.example/zh.srt');
    expect(r1.subs.first.lang, 'chi');
    expect(r1.subs.first.format, 'srt');
    final r2 = await resolver().resolve(playUrl: 'subs_absent');
    expect(r2.subs, isEmpty);
  });

  group('probeStream（直播选址探测）', () {
    late HttpServer srv;
    late String base;
    // 请求方法记录（断言 HEAD 被拒后落到 GET）
    final methods = <String>[];

    setUp(() async {
      methods.clear();
      srv = await HttpServer.bind('127.0.0.1', 0);
      base = 'http://127.0.0.1:${srv.port}';
      srv.listen((req) async {
        methods.add(req.method);
        // douyu 中转实锤形态：HEAD 拒绝；GET 301 → FLV 直链
        if (req.method == 'HEAD' && req.uri.path == '/douyu/1') {
          req.response.statusCode = 404;
          req.response.write('not found');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/douyu/1') {
          req.response.statusCode = 301;
          req.response.headers.set('location', 'http://cdn.example/x.flv');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/hls') {
          req.response.headers.contentType =
              ContentType('application', 'vnd.apple.mpegurl');
          req.response.write('#EXTM3U');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/pretend') {
          // Content-Type 乱标（octet-stream）+ 首字节 #EXTM3U：签名终裁
          req.response.headers.contentType =
              ContentType('application', 'octet-stream');
          req.response.write('#EXTM3U\nhttp://cdn.example/a.ts');
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        await req.response.close();
      });
    });

    tearDown(() => srv.close(force: true));

    test('HEAD 被拒回退 GET 复核：301 Location 后缀判非 HLS（douyu 302→.flv 形态）', () async {
      final probe = await probeStream('$base/douyu/1');
      expect(probe.playable, isTrue);
      expect(probe.isHls, isFalse);
      expect(methods, ['HEAD', 'GET']);
    });

    test('HEAD 通且 content-type 为 mpegurl → 可播 + isHls', () async {
      final probe = await probeStream('$base/hls');
      expect(probe.playable, isTrue);
      expect(probe.isHls, isTrue);
      expect(methods, ['HEAD']);
    });

    test('Content-Type 乱标：首字节 #EXTM3U 签名终裁为 HLS', () async {
      final probe = await probeStream('$base/pretend');
      expect(probe.playable, isTrue);
      expect(probe.isHls, isTrue);
    });

    test('连接层失败（端口不通）→ 不可播', () async {
      final probe = await probeStream('http://127.0.0.1:1/unreachable');
      expect(probe.playable, isFalse);
    });
  });

  group('hlsBySuffix（Location/URL 后缀判定）', () {
    test('m3u8 命中 true，媒体后缀 false，无后缀/纯前缀 null', () {
      expect(hlsBySuffix('http://x.com/a/index.m3u8?token=1'), isTrue);
      expect(hlsBySuffix('http://x.com/live/1.flv'), isFalse);
      expect(hlsBySuffix('http://x.com/live/1.ts'), isFalse);
      expect(hlsBySuffix('http://x.com/v/1.MP4'), isFalse);
      expect(hlsBySuffix('http://x.com/dash/1.mpd'), isFalse);
      expect(hlsBySuffix('http://x.com/douyu/3643605'), isNull);
      expect(hlsBySuffix('not a url'), isNull);
    });
  });
}
