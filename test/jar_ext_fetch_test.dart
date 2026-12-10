import 'package:ds_player/services/jar_plugin/jar_spider_client.dart'
    show jarExtFetchKind;
import 'package:flutter_test/flutter_test.dart';

/// jar 蜘蛛 ext 取内容判定（2026-12-10 VOX 包 XBPQ 首页空白
/// 实锤）：XBPQ.init 只认 http 地址（自己取）或规则 JSON 文本；
/// 本地包 ext 归一后是 file:// 路径，原样传过去被当文本解析
/// 必然失败。FongMi 口径是宿主先取内容、传文本。
void main() {
  group('jarExtFetchKind', () {
    test('http/https 地址先取内容', () {
      expect(jarExtFetchKind('https://a.com/xb/wang.json'), 'fetch');
      expect(jarExtFetchKind('http://a.com/rule.txt'), 'fetch');
    });

    test('file:// 本地路径先取内容（本地包 XBPQ 规则）', () {
      expect(
        jarExtFetchKind('file:///storage/emulated/0/vox/pro/xb/旺旺影视.json'),
        'fetch',
      );
    });

    test('JSON 文本与业务串原样传', () {
      expect(jarExtFetchKind('{"url":"https://a.com"}'), 'raw');
      expect(jarExtFetchKind(''), 'raw');
      expect(jarExtFetchKind('  '), 'raw');
      expect(jarExtFetchKind('token=abc'), 'raw');
    });

    test('首尾空白不影响判定', () {
      expect(jarExtFetchKind(' https://a.com/r.json '), 'fetch');
    });
  });
}
