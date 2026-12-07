import 'dart:io';

import 'package:ds_player/services/site/site_check_crash_marker.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SiteCheckCrashMarker（崩溃标记，2.2.17）', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('crash-marker-test-');
      SiteCheckCrashMarker.testDir = tmp;
    });

    tearDown(() {
      SiteCheckCrashMarker.testDir = null;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('没标记时读到 null', () async {
      expect(await SiteCheckCrashMarker.read(), isNull);
    });

    test('run 开始后读到起步态（格子全空）', () async {
      await SiteCheckCrashMarker.markRunStarted();
      final m = await SiteCheckCrashMarker.read();
      expect(m, isNotNull);
      expect(m!['runStartedAt'], isA<int>());
      expect((m['slots'] as Map).isEmpty, isTrue);
    });

    test('markSlot 后读到对应桶的源，清除后读到 null', () async {
      await SiteCheckCrashMarker.markRunStarted();
      await SiteCheckCrashMarker.markSlot(
        bucket: 'jar',
        siteKey: 'k1',
        siteName: '豆瓣┃[导航]',
        siteType: 'jar',
      );
      final m = await SiteCheckCrashMarker.read();
      final jar = (m!['slots'] as Map)['jar'] as Map;
      expect(jar['siteKey'], 'k1');
      expect(jar['siteName'], '豆瓣┃[导航]');
      expect(jar['siteType'], 'jar');
      expect(jar['startedAt'], isA<int>());
      await SiteCheckCrashMarker.clearSlot(bucket: 'jar', siteKey: 'k1');
      expect(await SiteCheckCrashMarker.read(), isNull);
    });

    test('多桶各记各的，互不覆盖', () async {
      await SiteCheckCrashMarker.markRunStarted();
      await SiteCheckCrashMarker.markSlot(
          bucket: 'jar', siteKey: 'k1', siteName: '甲', siteType: 'jar');
      await SiteCheckCrashMarker.markSlot(
          bucket: 'py', siteKey: 'k2', siteName: '乙', siteType: 'py');
      await SiteCheckCrashMarker.markSlot(
          bucket: 'qjs', siteKey: 'k3', siteName: '丙', siteType: 'qjs');
      final slots = (await SiteCheckCrashMarker.read())!['slots'] as Map;
      expect((slots['jar'] as Map)['siteName'], '甲');
      expect((slots['py'] as Map)['siteName'], '乙');
      expect((slots['qjs'] as Map)['siteName'], '丙');
    });

    test('clearSlot 只清对上 key 的那格', () async {
      await SiteCheckCrashMarker.markRunStarted();
      await SiteCheckCrashMarker.markSlot(
          bucket: 'py', siteKey: 'k1', siteName: '甲', siteType: 'py');
      await SiteCheckCrashMarker.markSlot(
          bucket: 'py', siteKey: 'k2', siteName: '乙', siteType: 'py');
      await SiteCheckCrashMarker.clearSlot(bucket: 'py', siteKey: 'k1');
      var slots = (await SiteCheckCrashMarker.read())!['slots'] as Map;
      expect((slots['py'] as Map)['siteKey'], 'k2');
      await SiteCheckCrashMarker.clearSlot(bucket: 'py', siteKey: 'k2');
      expect(await SiteCheckCrashMarker.read(), isNull);
    });

    test('旧格式（2.2.15 单源）读出来当 jar 格', () async {
      File('${tmp.path}/site-check-crash-marker.json').writeAsStringSync(
          JsonUtils.encode({
            'siteKey': 'k9',
            'siteName': '旧格式源',
            'startedAt': 1796641000000,
          }));
      final m = await SiteCheckCrashMarker.read();
      final jar = (m!['slots'] as Map)['jar'] as Map;
      expect(jar['siteKey'], 'k9');
      expect(jar['siteName'], '旧格式源');
      expect(jar['siteType'], 'jar');
    });

    test('清掉不存在的标记不报错', () async {
      await SiteCheckCrashMarker.clear();
      expect(await SiteCheckCrashMarker.read(), isNull);
    });
  });
}
