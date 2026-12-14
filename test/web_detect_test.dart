import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/utils/site_family.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/web/web_source_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// T0 源接入测试（docs/web/WEB-SOURCE-DESIGN.md §3.1/§3.2）：
/// isWebApi 形态判定矩阵 + 换源弹层 web 家族 + 本地扫描（临时目录 fixture）。
void main() {
  group('isWebApi（SiteController 静态纯函数）', () {
    test('web:// 前缀命中（任意网页链接）', () {
      expect(SiteController.isWebApi('web://https://example.com'), isTrue);
      expect(SiteController.isWebApi('web://http://no-suffix.api/v1'), isTrue);
      expect(SiteController.isWebApi('WEB://x'), isTrue); // 大小写不敏感
    });

    test('.html/.htm 后缀命中（在线与本地）', () {
      expect(SiteController.isWebApi('https://example.com/bili.html'), isTrue);
      expect(SiteController.isWebApi('file:///sdcard/a.htm'), isTrue);
      expect(SiteController.isWebApi('https://x.com/PAGE.HTML'), isTrue);
      expect(
        SiteController.isWebApi('/sdcard/cmplayer pro/spider/html/b.html'),
        isTrue,
      );
    });

    test('非 Web 形态不命中', () {
      expect(
        SiteController.isWebApi('https://api.example.com/api.php'),
        isFalse,
      );
      expect(SiteController.isWebApi('https://x.com/dr3.js'), isFalse);
      expect(SiteController.isWebApi('csp_XPathMac'), isFalse);
      expect(SiteController.isWebApi(''), isFalse);
    });

    test('.py 与目录路径不命中（py 先判、目录不成源）', () {
      expect(
        SiteController.isWebApi('https://x.com/a.py.html'),
        isTrue,
      ); // .html 结尾命中
      expect(SiteController.isWebApi('/sdcard/html/dir/'), isFalse);
      expect(SiteController.isWebApi('assets/qjs/drpy2/drpy2.min.js'), isFalse);
    });
  });

  group('normalizeWebApi（手动添加归一化，2026-10-11）', () {
    test('web:// 前缀：http(s) 嵌套与裸域名原样（loadUrl 剥前缀直载/补 https）', () {
      expect(SiteController.normalizeWebApi('web://http://www.baidu.com'),
          'web://http://www.baidu.com');
      expect(SiteController.normalizeWebApi('web://www.baidu.com'),
          'web://www.baidu.com');
      expect(SiteController.normalizeWebApi('WEB://HTTPS://x.com/a'),
          'WEB://HTTPS://x.com/a');
    });
    test('web://file:// 剥外层前缀（否则 loadUrl 错拼 https://file://）', () {
      expect(SiteController.normalizeWebApi('web://file:///sdcard/cmplayer pro/a.html'),
          'file:///sdcard/cmplayer pro/a.html');
    });
    test('本地目录形态补 /index.html（file:// 与裸路径，尾斜杠容忍）', () {
      expect(SiteController.normalizeWebApi('file:///sdcard/cmplayer pro/spider/html/pkg'),
          'file:///sdcard/cmplayer pro/spider/html/pkg/index.html');
      expect(SiteController.normalizeWebApi('/sdcard/x/pkg/'),
          '/sdcard/x/pkg/index.html');
    });
    test('.html/.htm 与在线 http 原样；在线裸域名不误补（非目录语义）', () {
      expect(SiteController.normalizeWebApi('file:///sd/a.htm'),
          'file:///sd/a.htm');
      expect(SiteController.normalizeWebApi('https://x.com/a.html'),
          'https://x.com/a.html');
      expect(SiteController.normalizeWebApi('www.baidu.com'), 'www.baidu.com');
    });
    test('空串与空白原样返回', () {
      expect(SiteController.normalizeWebApi(''), '');
      expect(SiteController.normalizeWebApi('  '), '');
    });
  });

  group('t3SourceTypeOf（手动添加 T3 爬虫档反解）', () {
    test('.py → py-online；.js → qjs-online（含本地 file 形态）', () {
      expect(SiteController.t3SourceTypeOf('https://x/a.py'), 'py-online');
      expect(SiteController.t3SourceTypeOf('file:///sd/dsplayer/spider/js/x.js'),
          'qjs-online');
    });
    test('py 优先于 js（.py.js 极端名归 py）', () {
      expect(SiteController.t3SourceTypeOf('https://x/spider.py.js'), 'py-online');
    });
    test('无 .py/.js → null（表单层拦截）', () {
      expect(SiteController.t3SourceTypeOf('https://x/api'), isNull);
    });
  });

  group('matchSiteFamilyTag web 家族', () {
    T4Site site({
      String key = 'k',
      String name = 'n',
      String api = '',
      String sourceType = 't4',
    }) => T4Site(key: key, name: name, api: api, sourceType: sourceType);

    test('isManualOrLocalSite 认 local_web_（rebuild 播种不丢源）', () {
      // 2026-10-11 实锤：白名单漏 local_web_ → _rebuildSites 合成视图重建
      // 时 Web 本地源被当孤儿丢弃（扫描 addSite 后下一次 rebuild 即消失）
      expect(
          SiteController.isManualOrLocalSite(
              site(key: 'local_web_bilibili', sourceType: 'web')),
          isTrue);
      expect(
          SiteController.isManualOrLocalSite(
              site(key: 'manual_x', api: 'web://https://a/b.html')),
          isTrue);
      expect(SiteController.isManualOrLocalSite(site()), isFalse);
    });

    test('sourceType=web 命中', () {
      expect(matchSiteFamilyTag(site(sourceType: 'web'), 'web'), isTrue);
      expect(matchSiteFamilyTag(site(sourceType: 'web'), 'dr3'), isFalse);
    });

    test('本地扫描 key 前缀命中', () {
      expect(matchSiteFamilyTag(site(key: 'local_web_bilibili'), 'web'), isTrue);
    });

    test('手动源（manual_ key）api 形态兜底不误归他族', () {
      // 手动 web 源 key 是 manual_*，靠 isWeb 家族判定命中
      expect(
        matchSiteFamilyTag(site(key: 'manual_123', sourceType: 'web'), 'web'),
        isTrue,
      );
      // t4 源即使 api 带 .html 也不归 web（sourceType 为准）
      expect(
        matchSiteFamilyTag(
          site(api: 'https://x.com/a.html', sourceType: 't4'),
          'web',
        ),
        isFalse,
      );
    });
  });

  group('WebSourceStore.scanDirectory（临时目录 fixture）', () {
    late Directory tmp;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('web_store_test');
    });
    tearDown(() {
      tmp.deleteSync(recursive: true);
    });

    test('单 html 文件注册一源（key/名称/api）', () {
      File('${tmp.path}/bilibili.html').writeAsStringSync('<html></html>');
      final sites = WebSourceStore.scanDirectory(tmp);
      expect(sites, hasLength(1));
      expect(sites.first.key, 'local_web_bilibili');
      expect(sites.first.name, 'bilibili(WEB)');
      expect(sites.first.sourceType, 'web');
      expect(sites.first.api, endsWith('bilibili.html'));
    });

    test('.htm 后缀与大小写混合命中', () {
      File('${tmp.path}/a.Htm').writeAsStringSync('x');
      final sites = WebSourceStore.scanDirectory(tmp);
      expect(sites, hasLength(1));
      expect(sites.first.key, 'local_web_a');
    });

    test('目录包（含 index.html）注册一源、api 为目录', () {
      Directory('${tmp.path}/mypkg').createSync();
      File('${tmp.path}/mypkg/index.html').writeAsStringSync('x');
      File('${tmp.path}/mypkg/style.css').writeAsStringSync('');
      final sites = WebSourceStore.scanDirectory(tmp);
      expect(sites, hasLength(1));
      expect(sites.first.key, 'local_web_mypkg');
      expect(sites.first.api, endsWith('mypkg'));
      // 包内 css 不成源
    });

    test('包内子页面不重复成源；包外深层单文件递归命中', () {
      Directory('${tmp.path}/pkg').createSync();
      File('${tmp.path}/pkg/index.html').writeAsStringSync('x');
      File('${tmp.path}/pkg/page2.html').writeAsStringSync('x');
      Directory('${tmp.path}/sub').createSync();
      File('${tmp.path}/sub/deep.html').writeAsStringSync('x');
      final keys = WebSourceStore.scanDirectory(tmp).map((s) => s.key).toSet();
      expect(keys, {'local_web_pkg', 'local_web_deep'});
    });

    test('空目录/非 html 文件零源', () {
      File('${tmp.path}/readme.txt').writeAsStringSync('x');
      File('${tmp.path}/index.html').writeAsStringSync('x'); // 根级 index 不成源
      expect(WebSourceStore.scanDirectory(tmp), isEmpty);
    });

    test('isLocalKey 判定', () {
      expect(WebSourceStore.isLocalKey('local_web_x'), isTrue);
      expect(WebSourceStore.isLocalKey('local_drpy3_x'), isFalse);
    });

    test('.web.json 清单注册注入型源 + 同名 .js 自动挂 ext（§十六）', () {
      File('${tmp.path}/wbbb1.web.json').writeAsStringSync(
          '{"name":"歪比巴卜","api":"web://https://wbbb1.com/","ext":""}');
      File('${tmp.path}/wbbb1.js').writeAsStringSync('// booster');
      final sites = WebSourceStore.scanDirectory(tmp)
          .where((s) => s.key == 'local_web_wbbb1')
          .toList();
      expect(sites, hasLength(1));
      final s = sites.single;
      expect(s.sourceType, 'web');
      expect(s.api, 'web://https://wbbb1.com/');
      expect(s.name, '歪比巴卜');
      // 同名约定：ext 自动指向同目录 js 的 file:// 绝对路径
      expect(s.ext, startsWith('file://'));
      expect(s.ext, endsWith('/wbbb1.js'));
    });

    test('.web.json 坏清单/缺 api 静默跳过；显式 ext 优先于同名约定', () {
      File('${tmp.path}/bad.web.json').writeAsStringSync('not json');
      File('${tmp.path}/noapi.web.json').writeAsStringSync('{"name":"x"}');
      File('${tmp.path}/explicit.web.json').writeAsStringSync(
          '{"name":"E","api":"web://https://e.com/","ext":"https://cdn/e.js"}');
      File('${tmp.path}/explicit.js').writeAsStringSync('// sibling');
      final keys = WebSourceStore.scanDirectory(tmp).map((s) => s.key);
      expect(keys, contains('local_web_explicit'));
      expect(keys, isNot(contains('local_web_bad')));
      expect(keys, isNot(contains('local_web_noapi')));
      final e = WebSourceStore.scanDirectory(tmp)
          .firstWhere((s) => s.key == 'local_web_explicit');
      expect(e.ext, 'https://cdn/e.js'); // 显式值不被同名约定覆盖
    });
  });
}
