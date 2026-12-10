import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart'
    show qjsExtTextOf;
import 'package:ds_player/services/t4/parse_manager.dart' show ParseManager;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('rewriteLocalProxyParserUrl', () {
    test('本机 /proxy 改写到网关端口，query 保留', () {
      expect(
        ParseManager.rewriteLocalProxyParserUrl(
            'http://127.0.0.1:9978/proxy?do=voxjx&url=', 9983),
        'http://127.0.0.1:9983/proxy?do=voxjx&url=',
      );
      expect(
        ParseManager.rewriteLocalProxyParserUrl(
            'http://localhost:9978/proxy?do=input', 9978),
        'http://127.0.0.1:9978/proxy?do=input',
      );
    });

    test('网关未起返回 null', () {
      expect(
          ParseManager.rewriteLocalProxyParserUrl(
              'http://127.0.0.1:9978/proxy?do=voxjx', null),
          isNull);
      expect(
          ParseManager.rewriteLocalProxyParserUrl(
              'http://127.0.0.1:9978/proxy?do=voxjx', 0),
          isNull);
    });

    test('非本机或非 /proxy 返回 null', () {
      expect(
          ParseManager.rewriteLocalProxyParserUrl(
              'https://jx.example.com/?url=', 9978),
          isNull);
      expect(
          ParseManager.rewriteLocalProxyParserUrl(
              'http://127.0.0.1:9978/parse?url=', 9978),
          isNull);
    });
  });

  group('qjsExtTextOf', () {
    test('String 原样，Map/List 编码回 JSON 文本', () {
      expect(qjsExtTextOf('var rule = {};'), 'var rule = {};');
      expect(qjsExtTextOf({'a': 1}), '{"a":1}');
      expect(qjsExtTextOf([1, 2]), '[1,2]');
    });

    test('null/数字返回空串（拉取失败）', () {
      expect(qjsExtTextOf(null), '');
      expect(qjsExtTextOf(42), '');
    });
  });
}
