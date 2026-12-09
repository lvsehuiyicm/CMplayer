import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tvbox_core/tvbox_core.dart';
import 'package:tvbox_native/tvbox_native.dart';

/// DartSyncHttpClient 测试。
///
/// 离线用例（本地 HttpServer）总是执行；真实网络用例（baidu/httpbin）
/// 两种跳过方式：
/// - 显式：环境变量 `TVBOX_SKIP_NET=1`
/// - 自动：启动时探测连通性失败（断网/代理抖动）也会跳过。
final bool skipNet = Platform.environment.containsKey('TVBOX_SKIP_NET');

/// 启动时探测一次，供所有网络用例共享。
final Future<bool> _netOk = skipNet
    ? Future.value(false)
    : _probe('www.baidu.com', 443);

Future<bool> _probe(String host, int port) async {
  // 必须做完整 HTTPS 请求：本机若有透明代理，TCP 可通但 TLS 失败，
  // 只测 Socket 会产生"探测通过、请求失败"的假结果。
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);
  try {
    final req = await client
        .headUrl(Uri.https(host, '/'))
        .timeout(const Duration(seconds: 6));
    await req.close().timeout(const Duration(seconds: 6));
    return true;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// 测试服务器必须跑在独立 isolate：`execute()` 期间主 isolate 的
/// 事件循环被 `sleep` 忙等完全阻塞，服务器若在主 isolate 内将无法
/// 响应连接（worker 等服务器、主 isolate 等 worker，死锁超时）。
Future<void> _serverMain(SendPort sp) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  sp.send(server.port);
  server.listen((req) async {
    final path = req.uri.path;
    if (path == '/echo') {
      final body = await utf8.decoder.bind(req).join();
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'method': req.method,
        'content-type': req.headers.value('content-type') ?? '',
        'body': body,
      }));
      await req.response.close();
    } else if (path == '/echo-bytes') {
      // 原始请求字节回显：把收到的请求体按 base64 原样返回，供二进制体测试比对。
      final bytes = await req.fold<List<int>>([], (p, e) => p..addAll(e));
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'bodyB64': base64Encode(bytes)}));
      await req.response.close();
    } else if (path == '/echo-headers') {
      // 请求头回显：供 Content-Length / chunked 测试用。
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'content-length': req.headers.value('content-length') ?? '',
        'transfer-encoding': req.headers.value('transfer-encoding') ?? '',
      }));
      await req.response.close();
    } else if (path == '/redirect') {
      req.response.redirect(
          Uri.parse('http://127.0.0.1:${server.port}/hello'),
          status: HttpStatus.movedTemporarily);
      await req.response.close();
    } else if (path == '/hello') {
      req.response.write('hello tvbox');
      await req.response.close();
    } else if (path == '/binary') {
      req.response.add(List.generate(256, (i) => i));
      await req.response.close();
    } else if (path == '/gbk-header') {
      req.response.headers.set('content-type', 'text/html; charset=gbk');
      req.response.write('ok');
      await req.response.close();
    } else {
      req.response.statusCode = 404;
      await req.response.close();
    }
  });
}

Future<void> main() async {
  final netOk = await _netOk;

  // ---- 本地测试服务器（独立 isolate，见 _serverMain 注释） ----
  final portReady = ReceivePort();
  await Isolate.spawn(_serverMain, portReady.sendPort);
  final serverPort = await portReady.first as int;
  final base = 'http://127.0.0.1:$serverPort';

  test('离线：POST form 数据（含中文）', () async {
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/echo',
      method: 'post',
      postType: HttpPostType.form,
      data: {'name': 'tvbox', 'value': '你好'},
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    final body = jsonDecode(res.contentAsString) as Map;
    expect(body['method'], 'POST');
    expect(body['content-type'], 'application/x-www-form-urlencoded');
    expect(Uri.splitQueryString(body['body'] as String)['name'], 'tvbox');
    expect(Uri.splitQueryString(body['body'] as String)['value'], '你好');
    client.dispose();
  });

  test('离线：POST JSON 数据', () async {
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/echo',
      method: 'post',
      postType: HttpPostType.json,
      data: {'site': 'csp_test', 'page': 1},
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    final body = jsonDecode(res.contentAsString) as Map;
    expect(body['content-type'], 'application/json');
    final json = jsonDecode(body['body'] as String) as Map;
    expect(json['site'], 'csp_test');
    expect(json['page'], 1);
    client.dispose();
  });

  test('离线：重定向默认跟随', () async {
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/redirect',
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    expect(res.contentAsString, 'hello tvbox');
    client.dispose();
  });

  test('离线：bytes 模式返回原始字节', () async {
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/binary',
      buffer: HttpBufferMode.bytes,
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    expect(res.content, isA<List<int>>());
    expect((res.content as List<int>).length, 256);
    client.dispose();
  });

  test('离线：HEAD 请求不返回 body', () async {
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/hello',
      method: 'header',
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    expect(res.contentAsString, isEmpty);
    expect(res.headers, isNotEmpty);
    client.dispose();
  });

  test('离线：连接失败返回空响应不抛异常', () async {
    final client = DartSyncHttpClient();
    final res = client.execute(
      const SyncHttpRequest(
        url: 'http://127.0.0.1:1/',
        timeoutMs: 2000,
      ),
    );
    expect(res.status, 0);
    expect(res.contentAsString, isEmpty);
    expect(res.headers, isEmpty);
    client.dispose();
  });

  test('离线：二进制 body 字符串按字节原样发（咕噜咕噜源）', () async {
    // JS 侧 String.fromCharCode 逐字节拼的 protobuf/密文：0~255 每个字节
    // 一个字符。以前 utf8.encode 会把 ≥0x80 的字节拆成两个字节，服务器
    // 解不开、首页空白；现在必须原样到达。
    final bytes = List.generate(256, (i) => i);
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/echo-bytes',
      method: 'post',
      body: String.fromCharCodes(bytes),
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    final echoed = jsonDecode(res.contentAsString) as Map;
    expect(base64Decode(echoed['bodyB64'] as String), bytes);
    client.dispose();
  });

  test('离线：声明 charset=ISO-8859-1 的二进制体按 latin1 原样发', () async {
    // 对齐 FongMi/OK影视（NetRequest.rawBody）：Content-Type 声明了
    // charset 就按声明的编。关键：这段体里没有控制字符（32~255），
    // 只靠 _isBinaryString 启发式会判成文本走 UTF-8、≥0x80 的字节被拆
    // 成两个字节；声明了 charset 必须直接走 latin1。
    final bytes = List.generate(224, (i) => i + 32);
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/echo-bytes',
      method: 'post',
      headers: {'content-type': 'application/x-protobuf; charset=ISO-8859-1'},
      body: String.fromCharCodes(bytes),
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    final echoed = jsonDecode(res.contentAsString) as Map;
    expect(base64Decode(echoed['bodyB64'] as String), bytes);
    client.dispose();
  });

  test('离线：POST 带 Content-Length、不走 chunked（咕哩咕噜源 400）', () async {
    // 2026-12-09 真机实锤：2.2.35 日志里 12 次 POST 全 400、0 字节。
    // 原因是 dart:io POST 默认 contentLength=-1 走 chunked，
    // 服务器不认分块传直接拒。修法：发 body 前把长度写上。
    final bytes = List.generate(256, (i) => i);
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/echo-headers',
      method: 'post',
      headers: {'content-type': 'application/x-protobuf; charset=ISO-8859-1'},
      body: String.fromCharCodes(bytes),
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    final echoed = jsonDecode(res.contentAsString) as Map;
    expect(echoed['content-length'], '${bytes.length}');
    expect(echoed['transfer-encoding'], isNot('chunked'));
    client.dispose();
  });

  test('离线：声明 charset=utf-8 的中文体走 UTF-8', () async {
    const text = '{"q":"你好世界"}';
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/echo-bytes',
      method: 'post',
      headers: {'content-type': 'application/json; charset=utf-8'},
      body: text,
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    final echoed = jsonDecode(res.contentAsString) as Map;
    expect(base64Decode(echoed['bodyB64'] as String), utf8.encode(text));
    client.dispose();
  });

  test('离线：二进制 data（Uint8List）按字节原样发', () async {
    // JS 侧 ArrayBuffer → Dart Uint8List：以前经 toString 成垃圾字符串。
    final bytes = List.generate(256, (i) => (i * 7 + 3) % 256);
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/echo-bytes',
      method: 'post',
      data: Uint8List.fromList(bytes),
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    final echoed = jsonDecode(res.contentAsString) as Map;
    expect(base64Decode(echoed['bodyB64'] as String), bytes);
    client.dispose();
  });

  test('离线：中文文本 body 仍走 UTF-8（不回归）', () async {
    const text = '{"q":"你好世界"}';
    final client = DartSyncHttpClient();
    final res = client.execute(SyncHttpRequest(
      url: '$base/echo-bytes',
      method: 'post',
      body: text,
      timeoutMs: 5000,
    ));
    expect(res.status, 200);
    final echoed = jsonDecode(res.contentAsString) as Map;
    expect(base64Decode(echoed['bodyB64'] as String), utf8.encode(text));
    client.dispose();
  });

  group('DartSyncHttpClient（真实网络）', () {
    test('同步 GET（https + 重定向 + header 解析）', () {
      if (skipNet) return markTestSkipped('TVBOX_SKIP_NET=1');
      if (!netOk) return markTestSkipped('网络不可达（探测失败）');
      final client = DartSyncHttpClient();
      final res = client.execute(
        const SyncHttpRequest(
          url: 'http://baidu.com/',
          headers: {'User-Agent': 'tvbox-test/0.1'},
          timeoutMs: 15000,
        ),
      );
      final text = res.contentAsString;
      expect(text, isNotEmpty, reason: 'baidu.com 应 301 到 www 并返回页面');
      expect(res.headers, isNotEmpty);
      expect(
        res.headers.keys.any((k) => k.toLowerCase() == 'content-type'),
        isTrue,
      );
      client.dispose();
    });

    test('HEAD 请求（外网）', () {
      if (skipNet) return markTestSkipped('TVBOX_SKIP_NET=1');
      if (!netOk) return markTestSkipped('网络不可达（探测失败）');
      final client = DartSyncHttpClient();
      final res = client.execute(
        const SyncHttpRequest(
          url: 'https://www.baidu.com/',
          method: 'header',
          timeoutMs: 15000,
        ),
      );
      expect(res.contentAsString, isEmpty);
      expect(res.headers, isNotEmpty);
      client.dispose();
    });

    test('POST JSON（外网 httpbin）', () {
      if (skipNet) return markTestSkipped('TVBOX_SKIP_NET=1');
      if (!netOk) return markTestSkipped('网络不可达（探测失败）');
      final client = DartSyncHttpClient();
      final res = client.execute(
        SyncHttpRequest(
          url: 'https://httpbin.org/post',
          method: 'post',
          postType: HttpPostType.json,
          data: {'site': 'csp_test', 'page': 1},
          timeoutMs: 20000,
        ),
      );
      final body = jsonDecode(res.contentAsString) as Map;
      expect((body['json'] as Map)['site'], 'csp_test');
      client.dispose();
    });

    test('base64 响应模式（外网二进制资源）', () {
      if (skipNet) return markTestSkipped('TVBOX_SKIP_NET=1');
      if (!netOk) return markTestSkipped('网络不可达（探测失败）');
      final client = DartSyncHttpClient();
      final res = client.execute(
        const SyncHttpRequest(
          url: 'https://www.baidu.com/favicon.ico',
          buffer: HttpBufferMode.base64,
          timeoutMs: 15000,
        ),
      );
      final decoded = base64Decode(res.contentAsString);
      expect(decoded, isNotEmpty);
      client.dispose();
    });

    test('超时生效（不可路由地址）', () {
      final client = DartSyncHttpClient();
      final sw = Stopwatch()..start();
      final res = client.execute(
        const SyncHttpRequest(
          url: 'https://10.255.255.1/', // 不可路由地址，必然超时
          timeoutMs: 1000,
          connectTimeoutMs: 1000,
        ),
      );
      sw.stop();
      expect(res.contentAsString, isEmpty);
      expect(
        sw.elapsed.inMilliseconds,
        lessThan(15000),
        reason: '应在超时附近返回而不是挂死',
      );
      client.dispose();
    });
  });
}
