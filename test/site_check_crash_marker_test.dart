import 'dart:io';

import 'package:ds_player/services/site/site_check_crash_marker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SiteCheckCrashMarker（崩溃标记，2.2.15）', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('crash-marker-test-');
      SiteCheckCrashMarker.testDir = tmp;
    });

    tearDown(() async {
      SiteCheckCrashMarker.testDir = null;
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('没标记时读到 null', () async {
      expect(await SiteCheckCrashMarker.read(), isNull);
    });

    test('标记后读到名字和时间，清除后读到 null', () async {
      await SiteCheckCrashMarker.mark(siteKey: 'k1', siteName: '豆瓣┃[导航]');
      final m = await SiteCheckCrashMarker.read();
      expect(m, isNotNull);
      expect(m!['siteKey'], 'k1');
      expect(m['siteName'], '豆瓣┃[导航]');
      expect(m['startedAt'], isA<int>());
      await SiteCheckCrashMarker.clear();
      expect(await SiteCheckCrashMarker.read(), isNull);
    });

    test('后一次标记覆盖前一次', () async {
      await SiteCheckCrashMarker.mark(siteKey: 'k1', siteName: '甲');
      await SiteCheckCrashMarker.mark(siteKey: 'k2', siteName: '乙');
      final m = await SiteCheckCrashMarker.read();
      expect(m!['siteKey'], 'k2');
      expect(m['siteName'], '乙');
    });

    test('清掉不存在的标记不报错', () async {
      await SiteCheckCrashMarker.clear();
      expect(await SiteCheckCrashMarker.read(), isNull);
    });
  });
}
