/// 源 api 相对路径归一化单测（纯 Dart，todo4#15）。
/// 覆盖：绝对地址原样、./ ../ 裸相对、带 query 的 api、无基座回退原样、
/// 基座非法跳过、icon 同规则。
library;

import 'package:ds_player/utils/url_normalize.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('normalizeRelativeUrl', () {
    test('绝对 http/https 原样', () {
      expect(
          normalizeRelativeUrl('https://a.com/api.php?p=1',
              ['https://cfg.com/cfg.json']),
          'https://a.com/api.php?p=1');
      expect(
          normalizeRelativeUrl('http://a.com/x',
              ['https://cfg.com/cfg.json']),
          'http://a.com/x');
    });

    test('空串原样', () {
      expect(normalizeRelativeUrl('', ['https://cfg.com/c.json']), '');
    });

    test('./ 相对路径以基座目录解析', () {
      expect(
          normalizeRelativeUrl('./api.php?v=1', ['https://cfg.com/sub/c.json']),
          'https://cfg.com/sub/api.php?v=1');
    });

    test('../ 相对路径回退目录层', () {
      expect(
          normalizeRelativeUrl('../api.php', ['https://cfg.com/sub/c.json']),
          'https://cfg.com/api.php');
    });

    test('裸相对路径解析到基座目录', () {
      expect(normalizeRelativeUrl('api.php', ['https://cfg.com/c.json']),
          'https://cfg.com/api.php');
    });

    test('无基座时原样返回（交下游按原行为报错）', () {
      expect(normalizeRelativeUrl('./api.php'), './api.php');
      expect(normalizeRelativeUrl('./api.php', []), './api.php');
    });

    test('非法基座跳过，可用基座生效', () {
      expect(normalizeRelativeUrl('./api.php', ['not-a-url', 'https://b.com/x/c.json']),
          'https://b.com/x/api.php');
    });

    test('全部基座非法时原样返回', () {
      expect(normalizeRelativeUrl('./api.php', ['not-a-url', 'ftp://x/y']),
          './api.php');
    });

    test('api 自带 query 与基座目录叠加正确', () {
      // 相对路径 + 基座目录 + 原 query 保留（T4Client._uri 后续叠加 pwd 的前提）
      expect(
          normalizeRelativeUrl(
              './vod.php?ac=list', ['http://host.com/drpy/cfg.json']),
          'http://host.com/drpy/vod.php?ac=list');
    });

    group('带账号密码的基座（3.0.2，trace_13 定罪）', () {
      test('邮箱账号裸 @ 基座：相对 api 拼成干净绝对地址', () {
        expect(
            normalizeRelativeUrl('./js/a.js', [
              'https://user@mail.com:pass@dav.example.com/dav/TVBox2/sub/api1.json'
            ]),
            'https://dav.example.com/dav/TVBox2/sub/js/a.js');
      });

      test('邮箱账号裸 @ 基座：中文文件名百分号编码', () {
        expect(
            normalizeRelativeUrl('./js/豆瓣.js', [
              'https://user@mail.com:pass@dav.example.com/dav/sub/api1.json'
            ]),
            'https://dav.example.com/dav/sub/js/%E8%B1%86%E7%93%A3.js');
      });

      test('普通 user:pass 基座：userinfo 不带进拼出地址', () {
        expect(
            normalizeRelativeUrl('./jar/spider.jar',
                ['https://user:pass@cfg.com/sub/c.json']),
            'https://cfg.com/sub/jar/spider.jar');
      });

      test('无 userinfo 基座不变（既有路径）', () {
        expect(
            normalizeRelativeUrl('./api.php', ['https://cfg.com/sub/c.json']),
            'https://cfg.com/sub/api.php');
      });
    });

    group('file:// 基座（FILE-PROXY-DESIGN §C1，本地 file:// 配置）', () {
      test('./ 相对 → file:// 绝对', () {
        expect(
            normalizeRelativeUrl('./py/xx.py',
                ['file:///storage/emulated/0/cmplayer pro/cfg/config.json']),
            'file:///storage/emulated/0/cmplayer pro/cfg/py/xx.py');
      });

      test('../ 回退目录层（dr2 的规则文件）', () {
        expect(
            normalizeRelativeUrl('../json/yy.json',
                ['file:///storage/emulated/0/cmplayer pro/cfg/js/drpy2.min.js']),
            'file:///storage/emulated/0/cmplayer pro/cfg/json/yy.json');
      });

      test('裸相对解析到基座目录', () {
        expect(
            normalizeRelativeUrl('rule.json',
                ['file:///storage/emulated/0/cmplayer pro/cfg/config.json']),
            'file:///storage/emulated/0/cmplayer pro/cfg/rule.json');
      });

      test('绝对 http 源不被 file 基座误伤（t4/t0/t1 常态）', () {
        expect(
            normalizeRelativeUrl('http://127.0.0.1:5757/api',
                ['file:///storage/emulated/0/cfg.json']),
            'http://127.0.0.1:5757/api');
      });

      test('已是绝对 file:// 的 api 透传', () {
        expect(
            normalizeRelativeUrl('file:///storage/emulated/0/cmplayer pro/py/a.py',
                ['https://cfg.com/cfg.json']),
            'file:///storage/emulated/0/cmplayer pro/py/a.py');
      });
    });
  });
}
