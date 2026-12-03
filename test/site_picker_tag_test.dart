/// 换源弹层固定家族 tag 匹配单测（纯 Dart，无需设备）：
/// ds/dr2/hipy/cat 按 key 前缀 + api 特征词归类（site_family 纯函数）。
library;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/shared/site_picker_sheet.dart'
    show sitePickerItemStride, sitePickerPerRowOf;
import 'package:ds_player/utils/site_family.dart';
import 'package:flutter_test/flutter_test.dart';

T4Site _site(String key, String api,
        {String name = '测试源', String sourceType = 't4'}) =>
    T4Site(key: key, name: name, api: api, sourceType: sourceType);

void main() {
  group('ds 家族', () {
    test('key 前缀 ds 命中', () {
      expect(matchSiteFamilyTag(_site('ds_kuaikan', 'http://x'), 'ds'), isTrue);
    });
    test('name 前缀 DS 命中（key 不带前缀）', () {
      expect(
          matchSiteFamilyTag(_site('yinyue', 'http://x', name: 'DS音乐'), 'ds'),
          isTrue);
    });
    test('name 后缀 (DS) 命中（接口源名称标记，2026-09-09 实锤回归）', () {
      expect(
          matchSiteFamilyTag(
              _site('tyjy', 'http://x', name: '腾云驾雾[官](DS)'), 'ds'),
          isTrue);
      expect(
          matchSiteFamilyTag(_site('hot', 'http://x', name: '热门推荐(DS)'),
              'ds'),
          isTrue);
    });
    test('含 ds 但无括号锚定/前缀不命中', () {
      expect(
          matchSiteFamilyTag(_site('kds', 'http://x', name: 'Kds影院'), 'ds'),
          isFalse);
    });
    test('无关源不命中', () {
      expect(matchSiteFamilyTag(_site('drpy2_a', 'drpy2.min.js'), 'ds'), isFalse);
    });
  });

  group('名称家族标记（(DR2)/(hipy)/(cat) 后缀同样命中）', () {
    test('(DR2) 纯名称命中', () {
      expect(
          matchSiteFamilyTag(
              _site('lingdu', 'http://x', name: '零度(DR2)'), 'dr2'),
          isTrue);
    });
    test('(hipy) 纯名称命中', () {
      expect(
          matchSiteFamilyTag(
              _site('pyon', 'http://x', name: '某源(hipy)'), 'hipy'),
          isTrue);
    });
    test('(cat) 纯名称命中', () {
      expect(
          matchSiteFamilyTag(
              _site('catn', 'http://x', name: '某源(cat)'), 'cat'),
          isTrue);
    });
  });

  group('dr2 家族', () {
    test('key 前缀 dr2_/drpy2_ 命中', () {
      expect(matchSiteFamilyTag(_site('dr2_dytt', 'http://x'), 'dr2'), isTrue);
      expect(matchSiteFamilyTag(_site('drpy2_dytt', 'http://x'), 'dr2'), isTrue);
    });
    test('api 含 drpy2 命中（key 不带前缀）', () {
      expect(matchSiteFamilyTag(_site('node_a', '/spider/drpy2.min.js'), 'dr2'),
          isTrue);
    });
    test('cat 源不命中', () {
      expect(matchSiteFamilyTag(_site('catvod_caiji', 'catvod.js'), 'dr2'),
          isFalse);
    });
  });

  group('hipy 家族', () {
    test('key 前缀 hipy 命中', () {
      expect(matchSiteFamilyTag(_site('hipy_py_caiji', 'http://a.py'), 'hipy'),
          isTrue);
    });
    test('api 含 hipy / 以 .py 结尾命中', () {
      expect(matchSiteFamilyTag(_site('node_b', '/spider/hipy_web.py'), 'hipy'),
          isTrue);
      expect(matchSiteFamilyTag(_site('node_c', '/py/caiji.py'), 'hipy'), isTrue);
    });
    test('py 源（sourceType）命中', () {
      final s = _site('custom_py', 'http://x/caiji.py')..sourceType = 'py-local';
      expect(matchSiteFamilyTag(s, 'hipy'), isTrue);
    });
    test('js 源不命中', () {
      expect(matchSiteFamilyTag(_site('ds_a', 'drpy2.min.js'), 'hipy'), isFalse);
    });
  });

  group('cat 家族', () {
    test('key 前缀 cat 命中', () {
      expect(matchSiteFamilyTag(_site('catvod_caiji', 'catvod.js'), 'cat'),
          isTrue);
    });
    test('api 含 catvod 命中', () {
      expect(matchSiteFamilyTag(_site('node_d', '/spider/catvod_open.js'), 'cat'),
          isTrue);
    });
    test('dr2 源不命中', () {
      expect(matchSiteFamilyTag(_site('drpy2_a', 'drpy2.min.js'), 'cat'),
          isFalse);
    });
  });

  group('dr3 家族（2026-09-19 todo4#8 命名统一新增）', () {
    test('key 前缀 local_drpy3_/drpy3_ 命中', () {
      expect(
          matchSiteFamilyTag(_site('local_drpy3_bm', '/sdcard/spider/dr3/bm.js'),
              'dr3'),
          isTrue);
      expect(matchSiteFamilyTag(_site('drpy3_online_a', 'http://x'), 'dr3'),
          isTrue);
    });
    test('sourceType drpy3-* 命中', () {
      final s = _site('any', 'http://x')..sourceType = 'drpy3-local';
      expect(matchSiteFamilyTag(s, 'dr3'), isTrue);
    });
    test('名称 (DR3) 与存量 (D3) 后缀命中', () {
      expect(
          matchSiteFamilyTag(
              _site('l3', 'http://x', name: '百忙无果(DR3)'), 'dr3'),
          isTrue);
      expect(
          matchSiteFamilyTag(_site('l4', 'http://x', name: '百忙无果(D3)'), 'dr3'),
          isTrue);
    });
    test('dr2 源不命中', () {
      expect(matchSiteFamilyTag(_site('drpy2_a', 'drpy2.min.js'), 'dr3'),
          isFalse);
    });
  });

  group('py 家族（本地 py 源专属，线上 py 归 hipy）', () {
    test('py-local sourceType 命中', () {
      final s = _site('local_py', 'http://x/x.py')..sourceType = 'py-local';
      expect(matchSiteFamilyTag(s, 'py'), isTrue);
    });
    test('名称 (PY) 后缀命中', () {
      expect(
          matchSiteFamilyTag(
              _site('l2', 'http://x', name: '本地测试源(PY)'), 'py'),
          isTrue);
    });
    test('py-online 源不命中 py、命中 hipy（不重叠）', () {
      final s = _site('hipy_py_caiji', 'http://a.py')
        ..sourceType = 'py-online';
      expect(matchSiteFamilyTag(s, 'py'), isFalse);
      expect(matchSiteFamilyTag(s, 'hipy'), isTrue);
    });
    test('js 源不命中', () {
      expect(matchSiteFamilyTag(_site('ds_a', 'drpy2.min.js'), 'py'), isFalse);
    });
  });

  test('未知 tag 一律不命中（防误过滤）', () {
    expect(matchSiteFamilyTag(_site('ds_a', 'a.py'), '全部'), isFalse);
    expect(matchSiteFamilyTag(_site('ds_a', 'a.py'), ''), isFalse);
  });

  group('php 家族（2026-10-13 加，三路信号 + CMS 接口不误伤）', () {
    test('api 以 .php 结尾命中', () {
      expect(matchSiteFamilyTag(_site('hipy_py_x', 'https://h/xx.php'), 'php'),
          isTrue);
    });
    test('key 前缀 hipy_php_/php_ 命中', () {
      expect(matchSiteFamilyTag(_site('hipy_php_a', 'https://h/api'), 'php'),
          isTrue);
      expect(matchSiteFamilyTag(_site('php_b', 'https://h/api'), 'php'), isTrue);
    });
    test('名称 (PHP) 标记命中（括号锚定，普通词不误伤）', () {
      expect(matchSiteFamilyTag(_site('x1', 'https://h/api', name: '某源(PHP)'), 'php'),
          isTrue);
      expect(matchSiteFamilyTag(_site('x2', 'https://h/api', name: 'php手机源'), 'php'),
          isFalse);
    });
    test('CMS 采集接口 api.php 路径段不误伤（只认 endsWith）', () {
      // 海量普通 t4 源的采集接口形态 https://域名/api.php/provide/vod/at/json
      expect(
          matchSiteFamilyTag(
              _site('normal_cms', 'https://h/api.php/provide/vod/at/json'),
              'php'),
          isFalse);
      expect(matchSiteFamilyTag(_site('hipy_py_c', 'https://h/x.py'), 'php'),
          isFalse);
    });
  });

  test('固定家族 tag 顺序（2026-10-13 用户拍板：cat 紧跟 dr3、php 殿后 hipy；jar 为 J3 追加在末尾）', () {
    expect(kSitePickerFixedTags,
        ['ds', 'dr2', 'dr3', 'cat', 'py', 'hipy', 'php', 'web', 'jar']);
  });

  group('jar 家族（J3 解析放行：api 即 csp_XXX 类名）', () {
    test('sourceType jar-online 命中', () {
      expect(
          matchSiteFamilyTag(
              _site('wogg', 'csp_Wogg', sourceType: 'jar-online'), 'jar'),
          isTrue);
    });
    test('api csp_ 前缀命中（sourceType 兜底信号）', () {
      expect(matchSiteFamilyTag(_site('wogg', 'csp_Wogg'), 'jar'), isTrue);
    });
    test('名称 (JAR) 标记命中', () {
      expect(
          matchSiteFamilyTag(
              _site('x1', 'https://h/api', name: '某源(JAR)'), 'jar'),
          isTrue);
    });
    test('普通 t4 源不命中', () {
      expect(matchSiteFamilyTag(_site('normal', 'https://h/api'), 'jar'),
          isFalse);
    });
  });

  group('打开自动定位：布局主轴步长 sitePickerItemStride（与 build 内 delegate 常量对账）', () {
    const w = 400.0; // 弹层内容宽（屏宽 - 32 边距）的测试替身
    test('list 固定 48 = 行高 44 + 分隔 4（与内容宽无关）', () {
      expect(sitePickerItemStride('list', w), 48.0);
      expect(sitePickerItemStride('list', 1000.0), 48.0);
    });
    test('grid：3 列间距 8、比例 0.98', () {
      expect(sitePickerItemStride('grid', w),
          closeTo((w - 16) / 3 / 0.98 + 8, 1e-9));
    });
    test('compact：4 列间距 8、比例 1.1', () {
      expect(sitePickerItemStride('compact', w),
          closeTo((w - 24) / 4 / 1.1 + 8, 1e-9));
    });
    test('icons：5 列间距 6、比例 1.0', () {
      expect(sitePickerItemStride('icons', w),
          closeTo((w - 24) / 5 + 6, 1e-9));
    });
    test('未知布局回落 list 步长', () {
      expect(sitePickerItemStride('whatever', w), 48.0);
    });
  });

  group('网格定位按行折算 sitePickerPerRowOf（2026-10-17 修「只有列表布局定位稳」）', () {
    test('每行项数与 build 内 crossAxisCount 对账', () {
      expect(sitePickerPerRowOf('grid'), 3);
      expect(sitePickerPerRowOf('compact'), 4);
      expect(sitePickerPerRowOf('icons'), 5);
      expect(sitePickerPerRowOf('list'), 1);
      expect(sitePickerPerRowOf('whatever'), 1);
    });
    test('行号 = idx ~/ 列数（回归锚：原实现 idx×stride 过冲列数倍）', () {
      expect(30 ~/ sitePickerPerRowOf('grid'), 10);
      expect(31 ~/ sitePickerPerRowOf('icons'), 6);
      expect(5 ~/ sitePickerPerRowOf('list'), 5);
    });
  });
}
