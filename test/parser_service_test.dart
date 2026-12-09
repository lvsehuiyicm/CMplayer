import 'dart:convert' show jsonEncode;
import 'dart:io' show ContentType, HttpServer;

import 'package:ds_player/services/t4/parse_manager.dart' show T4Parser;
import 'package:ds_player/services/t4/parser_service.dart' show ParserService;
import 'package:flutter_test/flutter_test.dart';

/// 解析链接拆内层 + JSON 型 data.url 回退 + 顶层头（2.2.37，照 FongMi 机制重写）
void main() {
  group('isParseLink/innerUrl', () {
    test('编码的解析链接拆出内层地址', () {
      const link =
          'https://jx.xmflv.com/?url=https%3A%2F%2Fv.qq.com%2Fx%2Fcover%2Fabc.html';
      expect(
        ParserService.innerUrl(link),
        'https://v.qq.com/x/cover/abc.html',
      );
      expect(ParserService.isParseLink(link), isTrue);
    });

    test('明文解析链接拆出内层地址', () {
      expect(
        ParserService.innerUrl(
          'https://jx.xmflv.com/?url=https://v.qq.com/x/cover/abc.html',
        ),
        'https://v.qq.com/x/cover/abc.html',
      );
    });

    test('双重编码的解析链接拆出内层地址', () {
      expect(
        ParserService.innerUrl(
          'https://jx.xmflv.com/?url=https%253A%252F%252Fv.qq.com%252Fx',
        ),
        'https://v.qq.com/x',
      );
    });

    test('普通视频页带 url= 参数不算解析链接', () {
      const page = 'https://v.qq.com/x/cover/abc.html?url=123';
      expect(ParserService.innerUrl(page), isNull);
      expect(ParserService.isParseLink(page), isFalse);
    });

    test('无 url= 参数不是解析链接', () {
      expect(
        ParserService.innerUrl('https://v.qq.com/x/cover/abc.html'),
        isNull,
      );
      expect(ParserService.innerUrl(''), isNull);
    });
  });

  group('tryParse/tryParseWith（本地 HttpServer）', () {
    late HttpServer server;
    late String base;

    setUpAll(() async {
      server = await HttpServer.bind('127.0.0.1', 0);
      base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        final path = req.uri.path;
        Map<String, dynamic> body;
        if (path == '/data-url') {
          body = {
            'data': {'url': 'https://example.com/v.m3u8'},
          };
        } else if (path == '/top-headers') {
          body = {
            'url': 'https://example.com/v.m3u8',
            'ua': 'MyUA',
            'Referer': 'https://ref.example/',
          };
        } else if (path == '/header-map') {
          body = {
            'url': 'https://example.com/v.m3u8',
            'header': {'X-Custom': '1'},
          };
        } else {
          body = {'url': 'https://example.com/v.m3u8'};
        }
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(body));
        await req.response.close();
      });
    });

    tearDownAll(() async {
      await server.close(force: true);
    });

    test('tryParse：data.url 回退', () async {
      final direct = await ParserService.tryParse(
        '$base/data-url?url=https://v.qq.com/x',
      );
      expect(direct, 'https://example.com/v.m3u8');
    });

    test('tryParseWith：data.url 回退', () async {
      final p = T4Parser(
        id: 'p_test',
        name: 't',
        url: '$base/data-url?url=',
        type: 1,
      );
      final direct = await ParserService.tryParseWith(p, 'https://v.qq.com/x');
      expect(direct?.url, 'https://example.com/v.m3u8');
    });

    test('tryParseWith：顶层 ua/Referer 当播放请求头', () async {
      final p = T4Parser(
        id: 'p_test',
        name: 't',
        url: '$base/top-headers?url=',
        type: 1,
      );
      final direct = await ParserService.tryParseWith(p, 'https://v.qq.com/x');
      expect(direct?.url, 'https://example.com/v.m3u8');
      expect(direct?.headers['User-Agent'], 'MyUA');
      expect(direct?.headers['Referer'], 'https://ref.example/');
    });

    test('tryParseWith：header 字段仍生效', () async {
      final p = T4Parser(
        id: 'p_test',
        name: 't',
        url: '$base/header-map?url=',
        type: 1,
      );
      final direct = await ParserService.tryParseWith(p, 'https://v.qq.com/x');
      expect(direct?.url, 'https://example.com/v.m3u8');
      expect(direct?.headers['X-Custom'], '1');
    });
  });
}
