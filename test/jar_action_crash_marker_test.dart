import 'dart:io';

import 'package:ds_player/services/jar_plugin/jar_action_crash_marker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('JarActionCrashMarker（蜘蛛 action 崩溃标记，2.2.24 建、2.2.25 分阶段）', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('jar-action-marker-test-');
      JarActionCrashMarker.testDir = tmp;
    });

    tearDown(() {
      JarActionCrashMarker.testDir = null;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('没标记时读到 null', () async {
      expect(await JarActionCrashMarker.read(), isNull);
    });

    test('mark 后读到对应源和动作，清除后读到 null', () async {
      final startedAt = await JarActionCrashMarker.mark(
        siteKey: 'k1',
        siteName: '⚙️┃配置┃中心',
        action: 'config',
      );
      final m = await JarActionCrashMarker.read();
      expect(m, isNotNull);
      expect(m!['siteKey'], 'k1');
      expect(m['siteName'], '⚙️┃配置┃中心');
      expect(m['action'], 'config');
      expect(m['startedAt'], startedAt);
      await JarActionCrashMarker.clear(
        siteKey: 'k1',
        action: 'config',
        startedAt: startedAt,
      );
      expect(await JarActionCrashMarker.read(), isNull);
    });

    test('clear 只清对上身份的标记', () async {
      final startedAt = await JarActionCrashMarker.mark(
        siteKey: 'k1',
        siteName: '甲',
        action: 'a1',
      );
      await JarActionCrashMarker.clear(
        siteKey: 'k1',
        action: 'a2',
        startedAt: startedAt,
      );
      expect(await JarActionCrashMarker.read(), isNotNull);
      await JarActionCrashMarker.clear(
        siteKey: 'k1',
        action: 'a1',
        startedAt: startedAt + 1,
      );
      expect(await JarActionCrashMarker.read(), isNotNull);
      await JarActionCrashMarker.clear(
        siteKey: 'k1',
        action: 'a1',
        startedAt: startedAt,
      );
      expect(await JarActionCrashMarker.read(), isNull);
    });

    test('坏文件读到 null，清掉不报错', () async {
      File('${tmp.path}/jar-action-crash-marker.json')
          .writeAsStringSync('不是 json');
      expect(await JarActionCrashMarker.read(), isNull);
      await JarActionCrashMarker.clearFile();
      expect(await JarActionCrashMarker.read(), isNull);
    });

    test('mark 后阶段是 call', () async {
      await JarActionCrashMarker.mark(
        siteKey: 'k1',
        siteName: '甲',
        action: 'a1',
      );
      final m = await JarActionCrashMarker.read();
      expect(m!['stage'], 'call');
    });

    test('updateStage 改成 returned，身份不变', () async {
      final startedAt = await JarActionCrashMarker.mark(
        siteKey: 'k1',
        siteName: '甲',
        action: 'a1',
      );
      await JarActionCrashMarker.updateStage(
        siteKey: 'k1',
        action: 'a1',
        startedAt: startedAt,
        stage: 'returned',
      );
      final m = await JarActionCrashMarker.read();
      expect(m!['stage'], 'returned');
      expect(m!['siteKey'], 'k1');
      expect(m!['startedAt'], startedAt);
    });

    test('updateStage 身份不对不改', () async {
      final startedAt = await JarActionCrashMarker.mark(
        siteKey: 'k1',
        siteName: '甲',
        action: 'a1',
      );
      await JarActionCrashMarker.updateStage(
        siteKey: 'k1',
        action: 'a2',
        startedAt: startedAt,
        stage: 'returned',
      );
      expect((await JarActionCrashMarker.read())!['stage'], 'call');
    });

    test('旧文件无 stage 字段读出来默认 call', () async {
      File('${tmp.path}/jar-action-crash-marker.json').writeAsStringSync(
        '{"siteKey":"k1","siteName":"甲","action":"a1","startedAt":7}');
      expect((await JarActionCrashMarker.read())!['stage'], 'call');
    });

    test('清掉不存在的标记不报错', () async {
      await JarActionCrashMarker.clear(
        siteKey: 'k1',
        action: 'a1',
        startedAt: 1,
      );
      expect(await JarActionCrashMarker.read(), isNull);
    });
  });
}
