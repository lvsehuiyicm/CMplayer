// 在线接口配置拉取 UA：T4Request.getConfig 发 okhttp/3.12.11（Koreplay
// 同款），T4Request.get 仍发默认 CMplayer/2.0。本地 HttpServer 实测
// 服务端收到的 UA。
import 'dart:io' show ContentType, HttpServer, InternetAddress;

import 'package:ds_player/http/init.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

void main() {
  setUpAll(initTestEnv);

  late HttpServer server;
  var seenUa = '';

  setUp(() async {
    seenUa = '';
    server = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
      ..listen((req) async {
        seenUa = req.headers.value('user-agent') ?? '';
        final resp = req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write('{"sites": []}');
        await resp.close();
      });
  });

  tearDown(() => server.close(force: true));

  test('getConfig 发 okhttp 壳子 UA', () async {
    final data =
        await T4Request.getConfig('http://127.0.0.1:${server.port}/tv');
    expect(data, isA<Map>());
    expect(seenUa, T4Request.configUserAgent);
    expect(seenUa, 'okhttp/3.12.11');
  });

  test('get 仍发默认 CMplayer/2.0（全局默认不动）', () async {
    final data = await T4Request.get('http://127.0.0.1:${server.port}/tv');
    expect(data, isA<Map>());
    expect(seenUa, 'CMplayer/2.0');
  });
}
