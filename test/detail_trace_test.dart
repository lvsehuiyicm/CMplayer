import 'dart:io';

import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DetailTrace（详情调用后路追踪，2.2.41 取证 v3）', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('detail-trace-test-');
      DetailTrace.testDir = tmp;
      DetailTrace.resetForTest();
    });

    tearDown(() {
      DetailTrace.testDir = null;
      DetailTrace.resetForTest();
      DetailTrace.maxTraceBytes = 4 * 1024 * 1024;
      DetailTrace.heartbeatInterval = const Duration(milliseconds: 250);
      DetailTrace.heartbeatWindow = const Duration(seconds: 60);
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    File traceFile() => File('${tmp.path}/${DetailTrace.traceFileName}');
    File rawFile() => File('${tmp.path}/${DetailTrace.rawFileName}');

    test('没 start 时 step 不写文件', () {
      DetailTrace.step('detail-ready', 'lines=1');
      expect(traceFile().existsSync(), isFalse);
    });

    test('start 写段头，step 按顺序追加', () {
      DetailTrace.start(
        siteName: '⚙️┃配置┃中心',
        method: 'detailContent',
        label: '详情 login',
      );
      DetailTrace.step('detail-parsed', 'list=1 first=网盘登录');
      DetailTrace.step('detail-ready', 'lines=1');
      final text = traceFile().readAsStringSync();
      expect(text, contains('⚙️┃配置┃中心'));
      expect(text, contains('detailContent'));
      expect(text, contains('详情 login'));
      expect(text.indexOf('detail-parsed'), lessThan(text.indexOf('detail-ready')));
    });

    test('recordRaw 写原串文件并在追踪里记一行', () {
      DetailTrace.start(
        siteName: '⚙️┃配置┃中心',
        method: 'detailContent',
        label: '详情 login',
      );
      DetailTrace.recordRaw('{"list":[{"vod_id":"login","vod_name":"网盘登录"}]}');
      final raw = rawFile().readAsStringSync();
      expect(raw, contains('原串长度：47 字'));
      expect(raw, contains('"vod_name":"网盘登录"'));
      final trace = traceFile().readAsStringSync();
      expect(trace, contains('raw-returned len=47'));
    });

    test('原串超长只记前 4000 字', () {
      DetailTrace.start(
        siteName: 's',
        method: 'detailContent',
        label: '详情 x',
      );
      final big = 'a' * 5000;
      DetailTrace.recordRaw(big);
      final raw = rawFile().readAsStringSync();
      expect(raw, contains('只记前 4000 字'));
      expect(raw, isNot(contains('a' * 4001)));
      expect(raw, contains('a' * 4000));
    });

    test('原串里的孤立代理被洗成 U+FFFD，不抛', () {
      DetailTrace.start(
        siteName: 's',
        method: 'detailContent',
        label: '详情 x',
      );
      expect(() => DetailTrace.recordRaw('abc\uD800def'), returnsNormally);
      final raw = rawFile().readAsStringSync();
      expect(raw, contains('abc\uFFFDdef'));
    });

    test('步骤信息超长只记前 300 字', () {
      DetailTrace.start(
        siteName: 's',
        method: 'detailContent',
        label: '详情 x',
      );
      DetailTrace.step('detail-parsed', 'b' * 400);
      final trace = traceFile().readAsStringSync();
      expect(trace, contains('b' * 300));
      expect(trace, isNot(contains('b' * 301)));
    });

    test('追踪文件超 cap 时 start 重开', () {
      DetailTrace.maxTraceBytes = 10;
      DetailTrace.start(
        siteName: 's',
        method: 'detailContent',
        label: '详情 x',
      );
      DetailTrace.step('detail-ready', 'lines=1');
      expect(traceFile().lengthSync(), greaterThan(10));
      DetailTrace.start(
        siteName: 's',
        method: 'detailContent',
        label: '详情 y',
      );
      final text = traceFile().readAsStringSync();
      expect(text, contains('详情 y'));
      expect(text, isNot(contains('详情 x')));
    });

    test('心跳：start 后按间隔写 heartbeat，窗口过后停', () async {
      DetailTrace.heartbeatInterval = const Duration(milliseconds: 10);
      DetailTrace.heartbeatWindow = const Duration(milliseconds: 35);
      DetailTrace.start(
        siteName: 's',
        method: 'detailContent',
        label: '详情 x',
      );
      await Future<void>.delayed(const Duration(milliseconds: 90));
      final text = traceFile().readAsStringSync();
      final beats = 'heartbeat'.allMatches(text).length;
      expect(beats, greaterThanOrEqualTo(2));
      expect(beats, lessThanOrEqualTo(5));
      // 窗口已过：再等一会儿，心跳行数不再增长（定时器已停）。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final after = traceFile().readAsStringSync();
      expect('heartbeat'.allMatches(after).length, beats);
    });

    test('line 不依赖 start：没 start 也写带时间的独立行', () {
      DetailTrace.line('call-start', 'categoryContent 分类 1 第1页');
      final text = traceFile().readAsStringSync();
      expect(text, contains('call-start categoryContent'));
      expect(text, contains('第1页'));
    });

    test('line 洗孤立代理并截断超长信息', () {
      DetailTrace.line('call-returned', 'a\uD800${'x' * 400}');
      final text = traceFile().readAsStringSync();
      expect(text, contains('a\uFFFD'));
      // 截断到 maxStepChars（300）：整行（含时间戳与名字）远小于 400。
      expect(text.length, lessThan(400));
    });

    test('line 与 start 段头同文件按时间交错', () {
      DetailTrace.line('call-start', 'homeContent 首页');
      DetailTrace.start(
        siteName: '⚙️┃配置┃中心',
        method: 'detailContent',
        label: '详情 login',
      );
      DetailTrace.line('call-returned', 'detailContent ms=9 len=0 empty=true');
      final text = traceFile().readAsStringSync();
      expect(
        text.indexOf('call-start'),
        lessThan(text.indexOf('详情 login')),
      );
      expect(
        text.indexOf('详情 login'),
        lessThan(text.indexOf('call-returned')),
      );
    });
  });
}
