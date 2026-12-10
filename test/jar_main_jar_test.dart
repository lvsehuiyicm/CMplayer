import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:ds_player/services/site/site_service.dart';

/// 2.2.58：jar 源 mainJar 记录（站点 jar 挂主 jar 委托用）。
/// VOX 包实锤：XBPQ 源自带 jar（xbpq.jar），配置顶层 spider 是
/// vox.jar——解析层须把归一后的主 jar 记到 site.mainJar，
/// 桥侧据此把站点加载器挂到主 jar 加载器之下。
void main() {
  group('mainJar 解析', () {
    test('站点自带 jar 时 mainJar 为归一后的顶层 spider', () {
      final cfg = jsonEncode({
        'spider': './jar/vox.jar',
        'sites': [
          {
            'key': '旺旺影视',
            'name': '🐶旺旺┃[XBPQ]',
            'type': 3,
            'api': 'csp_XBPQ',
            'jar': './jar/xbpq.jar',
            'ext': './xb/旺旺.json',
          },
        ],
      });
      final list = SiteController.parseConfigSitesForTest(
          cfg, 'file:///data/pack/demo.json');
      expect(list, isNotNull);
      final site = list!.single;
      expect(site.jar, 'file:///data/pack/jar/xbpq.jar');
      expect(site.mainJar, 'file:///data/pack/jar/vox.jar');
    });

    test('继承顶层 spider 的站点 mainJar 与 jar 相同', () {
      final cfg = jsonEncode({
        'spider': './jar/vox.jar',
        'sites': [
          {
            'key': '配置',
            'name': '😊配置┃[设置]',
            'type': 3,
            'api': 'csp_Config',
          },
        ],
      });
      final list = SiteController.parseConfigSitesForTest(
          cfg, 'file:///data/pack/demo.json');
      final site = list!.single;
      expect(site.jar, 'file:///data/pack/jar/vox.jar');
      expect(site.mainJar, site.jar);
    });

    test('无顶层 spider 时 mainJar 为空', () {
      final cfg = jsonEncode({
        'sites': [
          {
            'key': '单源',
            'name': '单源',
            'type': 3,
            'api': 'csp_XBPQ',
            'jar': './jar/xbpq.jar',
          },
        ],
      });
      final list = SiteController.parseConfigSitesForTest(
          cfg, 'file:///data/pack/demo.json');
      expect(list!.single.mainJar, '');
    });

    test('mainJar 随 toDbMap/fromDbMap 往返保留', () {
      final cfg = jsonEncode({
        'spider': './jar/vox.jar',
        'sites': [
          {
            'key': '旺旺影视',
            'name': '旺旺',
            'type': 3,
            'api': 'csp_XBPQ',
            'jar': './jar/xbpq.jar',
          },
        ],
      });
      final site = SiteController.parseConfigSitesForTest(
              cfg, 'file:///data/pack/demo.json')!
          .single;
      final restored = site.toDbMap();
      expect(restored['mainJar'], 'file:///data/pack/jar/vox.jar');
    });
  });
}
