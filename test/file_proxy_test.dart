/// /file 文件代理 + gatewayUrlOf 转换单测（docs/infra/FILE-PROXY-DESIGN.md §八）。
/// 路由直挂裸 HttpServer（LocalGateway.serveFile 是 public static，不经
/// 网关全家桶）；前缀闸门用 fileProxyRoot 临时指向临时目录（测试主机无
/// /storage/emulated/0）。
library;

import 'dart:convert' show utf8;
import 'dart:io';

import 'package:ds_player/services/gateway/local_gateway.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmp;
  late HttpServer server;
  late String base;
  // 临时目录 → URL 路径形态（Windows 盘符路径转 / 形态；serveFile 对
  // /^/[A-Za-z]:/ 形态剥前导斜杠还原盘符路径）
  late String rootUrlPath;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ds_file_proxy');
    // URL 路径形态（Windows 盘符路径补前导 / 并转 /；serveFile 对 /^\/[A-Za-z]:/
    // 形态剥前导斜杠还原盘符路径）
    rootUrlPath = tmp.path.startsWith('/')
        ? tmp.path
        : '/${tmp.path.replaceAll('\\', '/')}';
    LocalGateway.fileProxyRoot = '$rootUrlPath/';
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
      ..listen((req) async {
        await LocalGateway.serveFile(req);
        await req.response.close();
      });
    base = 'http://127.0.0.1:${server.port}';
  });
  tearDown(() async {
    await server.close(force: true);
    LocalGateway.fileProxyRoot = '/storage/emulated/0/';
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<(int, String, String?, String?)> get(String path,
      {String method = 'GET'}) async {
    final client = HttpClient();
    try {
      final req = await client.openUrl(
          method, Uri.parse('$base${Uri.encodeFull(path)}'));
      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();
      return (
        res.statusCode,
        body,
        res.headers.value(HttpHeaders.contentLengthHeader),
        res.headers.value(HttpHeaders.contentTypeHeader),
      );
    } finally {
      client.close();
    }
  }

  group('serveFile 路由', () {
    test('200 回文件内容（Content-Length + Content-Type 齐全）', () async {
      File('${tmp.path}${Platform.pathSeparator}a.js')
          .writeAsStringSync('console.log(1)');
      final (status, body, len, ctype) = await get('/file$rootUrlPath/a.js');
      expect(status, 200);
      expect(body, 'console.log(1)');
      expect(len, '14');
      expect(ctype, 'text/javascript; charset=utf-8');
    });

    test('Content-Type 按后缀识别（浏览器直开可预览，未知回退 octet-stream）',
        () async {
      File('${tmp.path}${Platform.pathSeparator}c.json')
          .writeAsStringSync('{"a":1}');
      File('${tmp.path}${Platform.pathSeparator}s.py')
          .writeAsStringSync('pass');
      File('${tmp.path}${Platform.pathSeparator}i.png').writeAsBytesSync([1]);
      File('${tmp.path}${Platform.pathSeparator}x.pyc').writeAsBytesSync([1]);
      final (sj, _, _, cj) = await get('/file$rootUrlPath/c.json');
      expect(sj, 200);
      expect(cj, 'application/json; charset=utf-8');
      expect((await get('/file$rootUrlPath/s.py')).$4, 'text/plain; charset=utf-8');
      expect((await get('/file$rootUrlPath/i.png')).$4, 'image/png');
      expect((await get('/file$rootUrlPath/x.pyc')).$4,
          'application/octet-stream');
    });

    test('中文文件名编码往返', () async {
      File('${tmp.path}${Platform.pathSeparator}配置.json')
          .writeAsStringSync('{"a":1}');
      final (status, body, _, _) = await get('/file$rootUrlPath/配置.json');
      expect(status, 200);
      expect(body, '{"a":1}');
    });

    test('HEAD 只回头不回体', () async {
      File('${tmp.path}${Platform.pathSeparator}a.js')
          .writeAsStringSync('console.log(1)');
      final (status, body, len, _) =
          await get('/file$rootUrlPath/a.js', method: 'HEAD');
      expect(status, 200);
      expect(body, '');
      expect(len, '14');
    });

    test('POST 拒 405', () async {
      expect((await get('/file$rootUrlPath/a.js', method: 'POST')).$1, 405);
    });

    test('前缀闸门：闸门外路径 403（私有区/任意路径不可读）', () async {
      expect((await get('/file/etc/passwd')).$1, 403);
      expect((await get('/file')).$1, 403); // 空路径
    });

    test('packs 根放行（2.2.60）：zip 源包子树可读、根外仍 403', () async {
      // zip 源包落在 app 私有目录 packs/、不在 sdcard 闸门内，
      // QJS ext/api 经 /file 拉取恒 403（trace_152 实锤）
      final packs = await Directory('${tmp.path}/packs').create();
      final rule = File('${packs.path}/腾腾.js');
      await rule.writeAsString('var rule = {};');
      LocalGateway.fileProxyRoot = '/nonexistent-root/';
      LocalGateway.packsRoot = '$rootUrlPath/packs/';
      addTearDown(() => LocalGateway.packsRoot = null);
      final (code, body, _, _) = await get('/file$rootUrlPath/packs/腾腾.js');
      expect(code, 200);
      expect(body, 'var rule = {};');
      // packs 根之外（同目录其他文件）仍拒
      await File('${tmp.path}/secret.txt').writeAsString('x');
      expect((await get('/file$rootUrlPath/secret.txt')).$1, 403);
    });

    test('路径穿越归一后逃出闸门 → 403', () async {
      // .. 段经栈式消解后落在闸门外；HttpClient 不代客户端归一 .. 段
      expect((await get('/file$rootUrlPath/sub/../../escape')).$1, 403);
    });

    test('编码分隔符穿越（%2F/%5C/%2e%2e）逃出 packs 根 → 403', () async {
      // pathSegments 解码后 %2F 变段内 /：旧实现整段入栈，前缀闸门
      // 看不穿段内 ../，OS 读文件时消解 → 读出 packs 外文件
      // （2026-12-10 审计定罪）。raw 请求不经 encodeFull 保住编码形态
      Future<int> getRaw(String rawPath) async {
        final client = HttpClient();
        try {
          final req = await client.getUrl(Uri.parse('$base$rawPath'));
          final res = await req.close();
          await res.drain<void>();
          return res.statusCode;
        } finally {
          client.close();
        }
      }

      final packs = await Directory('${tmp.path}/packs').create();
      await File('${packs.path}/ok.js').writeAsString('1');
      await File('${tmp.path}/secret.txt').writeAsString('x');
      LocalGateway.fileProxyRoot = '/nonexistent-root/';
      LocalGateway.packsRoot = '$rootUrlPath/packs/';
      addTearDown(() => LocalGateway.packsRoot = null);
      expect(await getRaw('/file$rootUrlPath/packs/ok.js'), 200);
      expect(
          await getRaw(
              '/file$rootUrlPath/packs/x%2f..%2f..%2fsecret.txt'),
          403,
          reason: '%2F 段内穿越');
      expect(
          await getRaw(
              '/file$rootUrlPath/packs/x%5c..%5c..%5csecret.txt'),
          403,
          reason: '%5C 段内穿越');
      expect(await getRaw('/file$rootUrlPath/packs/%2e%2e/secret.txt'),
          403,
          reason: '%2e%2e 编码点段');
      // packs2 兄弟前缀不误放（根带尾斜杠）
      final packs2 = await Directory('${tmp.path}/packs2').create();
      await File('${packs2.path}/s.txt').writeAsString('x');
      expect(await getRaw('/file$rootUrlPath/packs2/s.txt'), 403);
      // packsRoot 未初始化（null）时 packs 路径保持关闭
      LocalGateway.packsRoot = null;
      expect(await getRaw('/file$rootUrlPath/packs/ok.js'), 403);
    });

    test('闸门归一比较（PC-PLUGIN-DESIGN §4.8）：反斜杠真实路径 root 与盘符 '
        '大小写不敏感（桌面 root 无前导 / 而请求 path 恒 URL 形态）', () async {
      File('${tmp.path}${Platform.pathSeparator}n.js').writeAsStringSync('1');
      if (rootUrlPath.length >= 2 && rootUrlPath[2] == ':') {
        // Windows 宿主：模拟 _initDesktopRoots 注入的真实路径形态
        //（无前导 /、反斜杠分隔），盘符再做大写变体
        final realForm = rootUrlPath.substring(1).replaceAll('/', '\\');
        final saved = LocalGateway.fileProxyRoot;
        LocalGateway.fileProxyRoot = '$realForm\\';
        addTearDown(() => LocalGateway.fileProxyRoot = saved);
        expect((await get('/file$rootUrlPath/n.js')).$1, 200,
            reason: '反斜杠真实路径 root 归一后命中');
        // 盘符小写变体（URL path 侧）同样命中
        final lowerPath =
            '/file${rootUrlPath.replaceRange(1, 2, rootUrlPath[1].toLowerCase())}/n.js';
        expect((await get(lowerPath)).$1, 200,
            reason: '盘符大小写归一后命中：$lowerPath');
        // 中段目录大写形态（Windows 全段大小写不敏感，2026-10-10 评审实锤：
        // 只归一盘符段会把用户目录等中段大写路径误拒 403）
        final upperSegs = rootUrlPath.split('/');
        if (upperSegs.length > 4) {
          upperSegs[4] = upperSegs[4].toUpperCase();
          final upperPath = '/file${upperSegs.join('/')}/n.js';
          expect((await get(upperPath)).$1, 200,
              reason: '中段目录大小写归一后命中：$upperPath');
        }
      }
    });

    test('不存在 404 / 目录 403', () async {
      expect((await get('/file$rootUrlPath/nope.js')).$1, 404);
      Directory('${tmp.path}${Platform.pathSeparator}d').createSync();
      expect((await get('/file$rootUrlPath/d')).$1, 403);
    });
  });

  group('gatewayUrlOf 转换（file:// → 代理 http）', () {
    test('转换 + 逐段编码 + 与 serveFile 路径还原契约往返', () {
      LocalGatewayPort.value = 9978;
      addTearDown(() => LocalGatewayPort.value = null);
      const src = 'file:///storage/emulated/0/cmplayer pro/cfg/py/规则 a.py';
      final proxied = LocalGatewayPort.gatewayUrlOf(src);
      expect(proxied,
          startsWith('http://127.0.0.1:9978/file/'));
      // 契约：代理 URL 的路径段经 serveFile 同款还原（pathSegments 解码
      // + skip(1) join）必须回到原始路径——中文/空格天然往返
      final restored =
          '/${Uri.parse(proxied).pathSegments.skip(1).join('/')}';
      expect(restored, '/storage/emulated/0/cmplayer pro/cfg/py/规则 a.py');
    });

    test('非 file:// 透传（http/JSON 串/空串零干扰）', () {
      LocalGatewayPort.value = 9978;
      addTearDown(() => LocalGatewayPort.value = null);
      expect(LocalGatewayPort.gatewayUrlOf('https://a.com/x.js'),
          'https://a.com/x.js');
      expect(LocalGatewayPort.gatewayUrlOf('{"flag":"a"}'), '{"flag":"a"}');
      expect(LocalGatewayPort.gatewayUrlOf(''), '');
    });

    test('网关未启动（value=null）原样返回（消费方按既有路径报错）', () {
      LocalGatewayPort.value = null;
      expect(LocalGatewayPort.gatewayUrlOf('file:///a/b.py'), 'file:///a/b.py');
    });

    test('两斜杠盘符形态归一（2026-10-10 评审实锤：Uri.parse 会把 '
        'file://C:\\… 的盘符吞进 host → 网关 URL 无 C: 段恒 403）', () {
      LocalGatewayPort.value = 9978;
      addTearDown(() => LocalGatewayPort.value = null);
      final bs = String.fromCharCode(0x5C);
      // 反斜杠与正斜杠两种两斜杠盘符形态都归一为三斜杠；`:` 经
      // encodeComponent 编码为 %3A（serveFile 解码往返等价）——契约是
      // **往返还原保住盘符段**（旧 bug 往返丢 C: 变 /x/y.js），非字面 URL
      for (final src in ['file://C:${bs}x${bs}y.js', 'file://C:/x/y.js']) {
        final proxied = LocalGatewayPort.gatewayUrlOf(src);
        expect(proxied, startsWith('http://127.0.0.1:9978/file/'));
        final restored =
            '/${Uri.parse(proxied).pathSegments.skip(1).join('/')}';
        expect(restored, '/C:/x/y.js', reason: src);
      }
    });
  });
}
