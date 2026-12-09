import 'package:ds_player/services/qjs_plugin/engine_log_drain.dart';
import 'package:flutter_test/flutter_test.dart';

/// 诊断日志捎带契约（2.2.35）：引擎进程的 `[http]` 行随 `call` 响应（`logs`
/// 字段）回主进程。攒、捎带、取回三步的格式约定锁在这里，改 `logs` 键名或
/// 攒取语义先改这里。
void main() {
  group('QjsLogDrain（攒行 + 上限）', () {
    test('add 后 drain 取出全部并清空', () {
      final d = QjsLogDrain()
        ..add('[http] POST http://x/a -> 200 (10ms, 5B)')
        ..add('[http] POST http://x/b -> 0 (10ms, 0B)');
      expect(d.length, 2);
      final out = d.drain();
      expect(out, [
        '[http] POST http://x/a -> 200 (10ms, 5B)',
        '[http] POST http://x/b -> 0 (10ms, 0B)',
      ]);
      expect(d.isEmpty, isTrue);
      expect(d.drain(), isEmpty);
    });

    test('空行不攒', () {
      final d = QjsLogDrain()..add('');
      expect(d.isEmpty, isTrue);
    });

    test('超 200 行丢最旧的', () {
      final d = QjsLogDrain();
      for (var i = 0; i < 205; i++) {
        d.add('line $i');
      }
      expect(d.length, QjsLogDrain.maxLines);
      expect(d.drain().first, 'line 5');
    });
  });

  group('attachQjsLogs（挂到响应上）', () {
    test('无行时原样返回，不加 logs 字段', () {
      const r = {'success': true, 'result': '{}'};
      expect(attachQjsLogs(r, const []), same(r));
      expect(attachQjsLogs(r, const []).containsKey('logs'), isFalse);
    });

    test('有行时加 logs 字段，原字段不动', () {
      final r = attachQjsLogs(
        {'success': true, 'result': '{}'},
        ['[http] POST http://x/a -> 200 (10ms, 5B)'],
      );
      expect(r['success'], isTrue);
      expect(r['result'], '{}');
      expect(r['logs'], ['[http] POST http://x/a -> 200 (10ms, 5B)']);
    });
  });

  group('extractQjsLogs（从响应里取回）', () {
    test('取回 logs 行', () {
      expect(
        extractQjsLogs({
          'success': true,
          'result': '{}',
          'logs': ['[http] POST http://x/a -> 200 (10ms, 5B)'],
        }),
        ['[http] POST http://x/a -> 200 (10ms, 5B)'],
      );
    });

    test('无 logs 字段返回空', () {
      expect(extractQjsLogs({'success': true}), isEmpty);
      expect(extractQjsLogs(null), isEmpty);
      expect(extractQjsLogs('not-a-map'), isEmpty);
    });

    test('非 String / 空串条目忽略', () {
      expect(
        extractQjsLogs({'logs': ['[http] ok', 123, '', null]}),
        ['[http] ok'],
      );
    });
  });
}
