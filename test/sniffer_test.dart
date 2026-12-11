// ignore_for_file: cascade_invocations
import 'package:ds_player/pages/sniff/sniff_runner.dart';
import 'package:ds_player/services/t4/sniffer.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

void main() {
  setUpAll(() async {
    await initTestEnv();
  });

  group('URL 特征与优先级', () {
    test('priorityOf：m3u8 > 直链格式 > 模糊特征', () {
      expect(SnifferService.priorityOf('http://a/v.m3u8?token=x'), 3);
      expect(SnifferService.priorityOf('http://a/v.mp4'), 2);
      expect(SnifferService.priorityOf('http://a/v.flv'), 2);
      expect(SnifferService.priorityOf('http://a/play?type=m3u8'), 1);
      expect(SnifferService.priorityOf('http://a/index.html'), 0);
    });

    test('priorityOf：tos 图片对象不作候选、tos 视频对象 p=3（2026-12-11）',
        () {
      // byteimg 图片对象（tos-cn-i）含 obj/tos，旧规则误判 p=3
      expect(
          SnifferService.priorityOf(
              'https://p5-tt.byteimg.com/obj/tos-cn-i-jcdsk5yqko/abc?.gif'),
          0);
      expect(
          SnifferService.priorityOf(
              'https://p6-tt.byteimg.com/obj/tos-cn-i-jcdsk5yqko/abc?name=x.jpeg'),
          0);
      // bytetos 视频对象（tos-cn-v）无后缀真流
      expect(
          SnifferService.priorityOf(
              'https://lf11-uex-sign.bytetos.com/tos-cn-v-672a0a/abc?x-expires=1'),
          3);
      expect(
          SnifferService.priorityOf(
              'https://v.example.com/video/tos/abc?sig=1'),
          3);
    });

    test('priorityOf：rtmp/mpd/aac 扩展（2026-10-11）',
        () {
      expect(
          SnifferService.priorityOf('rtmp://live.example.com/live/stream99'), 2);
      expect(
          SnifferService
              .priorityOf('https://cdn.example.com/dash/manifest.mpd?sig=1'),
          2);
      expect(
          SnifferService.priorityOf(
              'https://audio.example.com/files/track01.aac?token=x'),
          2);
      // rtmp 不被噪音过滤误杀（不含 url=http/v=http/.css 等特征）
      expect(
          SnifferService.isNoise('rtmp://live.example.com/live/stream99'),
          isFalse);
    });

    test('U酷实锤回归：m3u8-parser.min.js 假直链三道拦截（2026-10-12）', () {
      const js =
          'https://ukzyvod3.ukubf5.com/html/js/m3u8-parser.min.js';
      // 一道：词边界——m3u8 后跟 '-' 不是流特征
      expect(SnifferService.priorityOf(js), 0);
      // 二道：.js 资源即噪音（原生拦截收全部子资源后必须拦）
      expect(SnifferService.isNoise(js), isTrue);
      // 三道：结算 fail-open 前的资源后缀防线
      expect(SnifferService.looksLikeAsset(js), isTrue);
      // 正常形态不回归：?query / 结尾 / ?query& / 路径段
      expect(SnifferService.priorityOf('http://a.com/v.m3u8?sign=x'), 3);
      expect(SnifferService.priorityOf('http://a.com/v.m3u8'), 3);
      expect(SnifferService.priorityOf('http://a.com/v.m3u8&other=1'), 3);
      expect(SnifferService.priorityOf('http://a.com/m3u8/abc?x=1'), 3);
      // 资源后缀带 query 也拦
      expect(SnifferService.looksLikeAsset('http://a.com/lib.js?v=1.2'), isTrue);
      expect(SnifferService.looksLikeAsset('http://a.com/real/stream'), isFalse);
    });

    test('isNoise：广告/前插/过短', () {
      expect(SnifferService.isNoise('http://a.com/ad/video.m3u8'), isTrue);
      expect(SnifferService.isNoise('http://a.com/preroll/x.mp4'), isTrue);
      expect(SnifferService.isNoise('http://a/v.mp4'), isTrue); // < 30 字符
      expect(
        SnifferService.isNoise(
            'http://cdn.example.com/store/videoplay.m3u8?sign=abcdefgh'),
        isFalse,
      );
    });
  });

  group('CandidateCollector 候选治理', () {
    test('噪音过滤与非媒体不收集', () {
      final c = CandidateCollector();
      c.add('http://a.com/ad/x.m3u8'); // 噪音
      c.add('http://short/x.mp4'); // 噪音
      c.add('http://a.com/index.html'); // 非媒体
      expect(c.candidates, isEmpty);
    });

    test('首命中开收集窗，结束后取最高优先级（同级取最后）', () async {
      final c = CandidateCollector(windowMs: 30);
      c.add('http://cdn.example.com/a/video.mp4?sign=abcdef');
      expect(c.windowElapsed, isFalse); // 收集窗进行中
      c.add('http://cdn.example.com/b/movie.m3u8?sign=abcdef');
      c.add('http://cdn.example.com/c/video.mp4?sign=abcdef'); // 同级后到
      await Future.delayed(const Duration(milliseconds: 60));
      expect(c.windowElapsed, isTrue);
      // m3u8 优先级最高胜出
      expect(c.best(), 'http://cdn.example.com/b/movie.m3u8?sign=abcdef');

      final onlyMp4 = CandidateCollector(windowMs: 30);
      onlyMp4.add('http://cdn.example.com/aa/video1.mp4?sign=abcdef');
      onlyMp4.add('http://cdn.example.com/bb/video2.mp4?sign=abcdef');
      await Future.delayed(const Duration(milliseconds: 60));
      // 同级取最后出现（正片通常后到）
      expect(onlyMp4.best(), 'http://cdn.example.com/bb/video2.mp4?sign=abcdef');
    });

    test('bestFirst 回退序列：优先级降序', () async {
      final c = CandidateCollector(windowMs: 30);
      c.add('http://cdn.example.com/aa/video.mp4?sign=abcdef');
      c.add('http://cdn.example.com/bb/full.m3u8?sign=abcdef');
      c.add('http://cdn.example.com/cc/play?type=m3u8&xxxxx=1');
      await Future.delayed(const Duration(milliseconds: 60));
      expect(c.bestFirst().first, contains('.m3u8?'));
      expect(c.bestFirst().last, contains('type=m3u8'));
    });

    test('自定义规则即时命中优先于收集窗', () {
      final c = CandidateCollector(customRules: [r'panic\.cc/.*\.mp4']);
      // 未开收集窗时自定义规则也应即时命中
      c.add('http://panic.cc/live/stream.mp4?token=x');
      expect(c.customHit, 'http://panic.cc/live/stream.mp4?token=x');
    });

    test('非法自定义正则被跳过不崩', () {
      final c = CandidateCollector(customRules: ['[invalid(']);
      c.add('http://cdn.example.com/video.mp4?sign=abcdef');
      expect(c.customHit, isNull);
      expect(c.candidates, isNotEmpty);
    });
  });

  group('站点自定义规则存取', () {
    test('setRules / rulesFor / allRules', () {
      SnifferService.setRules('site_a', [r'\.m3u8\?secs=', r'test\.mp4']);
      expect(SnifferService.rulesFor('site_a').length, 2);
      expect(SnifferService.allRules().containsKey('site_a'), isTrue);
      // 覆盖写
      SnifferService.setRules('site_a', [r'only\.one']);
      expect(SnifferService.rulesFor('site_a').length, 1);
      // 空列表清除
      SnifferService.setRules('site_a', []);
      expect(SnifferService.rulesFor('site_a'), isEmpty);
      expect(SnifferService.rulesFor('unknown_site'), isEmpty);
    });
  });

  group('全局规则（按域名匹配，2026-10-12）', () {
    test('containsOrRegex：字面包含快路径 + 正则 + 非法正则安全', () {
      expect(SnifferService.containsOrRegex('player.example.com/x', 'example.com'), isTrue);
      expect(
          SnifferService.containsOrRegex('player.example.com', r'player-\d+'), isFalse);
      expect(SnifferService.containsOrRegex('player-123.example.com', r'player-\d+'),
          isTrue);
      // 非法正则当字面量试（contains 未中即 false，不抛）
      expect(SnifferService.containsOrRegex('anything', '[invalid('), isFalse);
      expect(SnifferService.containsOrRegex('x', ''), isFalse);
    });

    test('globalRulesFor：主域名与剥壳参数域名两层命中', () {
      SnifferService.setGlobalRules([
        {
          'name': '甲站',
          'hosts': ['player.example.com'],
          'include': ['.m3u8'],
        },
        {
          'name': '乙站',
          'hosts': [r'share-\d+\.b\.com'],
          'exclude': ['/ad/'],
        },
      ]);
      // 主域名命中
      expect(SnifferService.globalRulesFor('https://player.example.com/play/1').length, 1);
      // 剥壳参数域名命中（壳页自身域名不匹配，url= 参数目标匹配）
      expect(
          SnifferService
              .globalRulesFor('https://jx.com/p?url=https://share-9.b.com/v')
              .length,
          1);
      // 无命中
      expect(SnifferService.globalRulesFor('https://other.com/v').length, 0);
      SnifferService.setGlobalRules([]);
    });

    test('mergedGlobalRules 三件套合并', () {
      SnifferService.setGlobalRules([
        {
          'name': 'a',
          'hosts': ['example.com'],
          'include': ['m3u8'],
          'exclude': ['/ad/'],
          'script': 'void(0)',
        },
      ]);
      final g = SnifferService.mergedGlobalRules('https://example.com/play');
      expect(g.includes, ['m3u8']);
      expect(g.excludes, ['/ad/']);
      expect(g.scripts, ['void(0)']);
      SnifferService.setGlobalRules([]);
    });

    test('CandidateCollector：exclude 弃 / include 直收（setPage 换页刷新）', () {
      SnifferService.setGlobalRules([
        {
          'name': '防误判',
          'hosts': ['example.com'],
          'include': [r'true\.m3u8'],
          'exclude': [r'poster\.mp4', '/ad/'],
        },
      ]);
      final c = CandidateCollector();
      c.setPage('https://example.com/play');
      // exclude 命中即弃（即使带媒体后缀）
      c.add('https://cdn.example.com/poster.mp4?x=abcdefg');
      expect(c.candidates, isEmpty);
      c.add('https://cdn.example.com/ad/video.m3u8?x=abcdefgh');
      expect(c.candidates, isEmpty);
      // include 命中直收（customHit 语义，跳过收集窗）
      c.add('https://cdn.example.com/true.m3u8?sig=abcdefg');
      expect(c.customHit, 'https://cdn.example.com/true.m3u8?sig=abcdefg');
      // 换页后规则不再适用（host 不命中）
      final c2 = CandidateCollector();
      c2.setPage('https://other.com/play');
      c2.add('https://cdn.example.com/poster.mp4?x=abcdefg');
      expect(c2.candidates, isNotEmpty); // 全局 exclude 不生效，按内置特征收
      SnifferService.setGlobalRules([]);
    });
  });
}
