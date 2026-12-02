// MCP Streamable HTTP 协议矩阵单测（docs/agent/AICHAT-REMOTE-DESIGN.md §4.2/§九）
//
// 真实 socket 往返：HttpServer 绑 127.0.0.1 随机端口 → McpServer.handle
// 直挂 → dart:io HttpClient 发真请求。工具执行面只测不依赖 GetX 全家桶的
// （ui_list/ui_tap 纯静态），app_dump/list_sites 等涉及 controller 的留待
// 真机验收。
import 'dart:convert';
import 'dart:io';

import 'package:ds_player/services/gateway/local_gateway.dart';
import 'package:ds_player/services/gateway/mcp_server.dart';
import 'package:ds_player/services/gateway/mcp_tool_registry.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:hive_ce/hive.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  late HttpServer server;
  late String base;
  late String token;

  Future<(HttpClientResponse, String)> rpc(
    Object? body, {
    String? sid,
    String? tok,
    String? origin,
    String? method = 'POST',
    String? accept,
  }) async {
    final req = await HttpClient().openUrl(method!, Uri.parse(base).replace(path: '/mcp'));
    if (tok != null) req.headers.set('Authorization', 'Bearer $tok');
    if (sid != null) req.headers.set('Mcp-Session-Id', sid);
    if (origin != null) req.headers.set('Origin', origin);
    if (body != null) req.headers.contentType = ContentType.json;
    if (accept != null) req.headers.set('Accept', accept);
    if (body != null) req.write(jsonEncode(body));    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    return (res, text);
  }

  Map<String, dynamic> resultOf(String text) =>
      (jsonDecode(text) as Map)['result'] as Map<String, dynamic>;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('dsplayer_mcp_test');
    await GStorage.init(dir: temp.path);
    token = McpServer.instance.token; // 首启生成
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}/mcp';
    server.listen(McpServer.instance.handle);
  });

  tearDownAll(() async {
    await server.close(force: true);
    await Hive.close();
    await temp.delete(recursive: true).catchError((_) => temp);
  });

  test('鉴权：无 token / 错 token → 403（不泄露存在性）', () async {
    final (r1, _) = await rpc({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'});
    expect(r1.statusCode, 403);
    final (r2, _) =
        await rpc({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, tok: 'wrong');
    expect(r2.statusCode, 403);
  });

  test('Origin：外部 origin → 403；本机 origin / 无 origin / 同源 → 过', () async {
    final ok = {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'};
    final (r1, _) = await rpc(ok, tok: token, origin: 'http://evil.example.com');
    expect(r1.statusCode, 403);
    final (r2, _) = await rpc(ok, tok: token, origin: 'http://127.0.0.1:8080');
    expect(r2.statusCode, 200);
    final (r3, _) = await rpc(ok, tok: token); // 非浏览器客户端无 Origin
    expect(r3.statusCode, 200);
  });

  test('initialize：版本回显 + Mcp-Session-Id + listChanged', () async {
    final (res, text) = await rpc({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {
        'protocolVersion': '2025-06-18',
        'clientInfo': {'name': 't'},
      },
    }, tok: token);
    expect(res.statusCode, 200);
    expect(res.headers.value('Mcp-Session-Id'), isNotNull);
    final result = resultOf(text);
    expect(result['protocolVersion'], '2025-06-18');
    expect(((result['capabilities'] as Map)['tools'] as Map)['listChanged'],
        true);
  });

  test('initialize：不支持的版本回落 currentVersion', () async {
    final (_, text) = await rpc({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {'protocolVersion': '1999-01-01'},
    }, tok: token);
    expect(resultOf(text)['protocolVersion'], '2025-06-18');
  });

  test('通知（无 id）→ 202；batch → 400；坏 JSON → 400/-32700', () async {
    final (r1, _) = await rpc(
        {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
        tok: token);
    expect(r1.statusCode, 202);
    final (r2, t2) = await rpc([
      {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}
    ], tok: token);
    expect(r2.statusCode, 400);
    expect(t2, contains('batch'));
    final req3 = await HttpClient().openUrl('POST', Uri.parse(base));
    req3.headers.set('Authorization', 'Bearer $token');
    req3.write('not json');
    final r3 = await req3.close();
    expect(r3.statusCode, 400);
  });

  test('未知方法 → 404/-32601；未知 session → 404；DELETE 终止 session', () async {
    // initialize 拿 session 头
    final init = await HttpClient().openUrl('POST', Uri.parse(base));
    init.headers.set('Authorization', 'Bearer $token');
    init.headers.contentType = ContentType.json;
    init.write(jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {'protocolVersion': '2025-06-18'},
    }));
    final initRes = await init.close();
    final sessionId = initRes.headers.value('Mcp-Session-Id')!;
    expect(sessionId, isNotEmpty);

    final (rUnknown, tUnknown) = await rpc(
        {'jsonrpc': '2.0', 'id': 2, 'method': 'no/such'}, tok: token, sid: sessionId);
    expect(rUnknown.statusCode, 404);
    expect(jsonDecode(tUnknown)['error']['code'], -32601);

    final (rBadSid, _) = await rpc({'jsonrpc': '2.0', 'id': 2, 'method': 'ping'},
        tok: token, sid: 'deadbeef');
    expect(rBadSid.statusCode, 404);

    // DELETE 后同 session → 404
    final del = await HttpClient().openUrl('DELETE', Uri.parse(base));
    del.headers.set('Authorization', 'Bearer $token');
    del.headers.set('Mcp-Session-Id', sessionId);
    final delRes = await del.close();
    expect(delRes.statusCode, 200);
    final (rAfterDel, _) = await rpc({'jsonrpc': '2.0', 'id': 2, 'method': 'ping'},
        tok: token, sid: sessionId);
    expect(rAfterDel.statusCode, 404);
  });

  test('无 session 头的无状态模式照常服务（curl/legacy 兼容）', () async {
    final (res, text) = await rpc(
        {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, tok: token);
    expect(res.statusCode, 200);
    expect(resultOf(text), {});
  });

  test('tools/list：全量工具可见；控制开关关闭后控制组消失', () async {
    final (_, t1) = await rpc(
        {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'}, tok: token);
    final names1 = (resultOf(t1)['tools'] as List)
        .map((e) => (e as Map)['name'])
        .toSet();
    expect(names1.length, McpToolRegistry.tools.length);
    expect(names1.length, greaterThanOrEqualTo(70));
    // 每域至少一个代表项（域拆分后按域聚合，防某个域被漏接）
    for (final probe in [
      'list_sites', 'site_filters', 'site_check', 'fav_list', 'live_list',
      'music_status', 'shelf_list', 'settings_get', 'logs_read',
      'backup_list', 'write_source', 'sandbox_status', 'app_action',
      'ui_tap',
    ]) {
      expect(names1.contains(probe), isTrue, reason: 'tools/list 缺: $probe');
    }

    Pref.mcpControlEnabled = false;
    final (_, t2) = await rpc(
        {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'}, tok: token);
    final names2 = (resultOf(t2)['tools'] as List)
        .map((e) => (e as Map)['name'])
        .toSet();
    final expectedReadOnly = McpToolRegistry.tools
        .where((t) => !t.control)
        .map((t) => t.name)
        .toSet();
    expect(names2, expectedReadOnly);
    expect(names2.contains('app_action'), isFalse);
    expect(names2.contains('ui_tap'), isFalse);
    expect(names2.contains('sandbox_exec'), isFalse,
        reason: '沙盒四件 control=true 同受门控');
    expect(names2.contains('settings_set'), isFalse);
    expect(names2.contains('fav_list'), isTrue, reason: '读取面免门控');
    expect(names2.contains('site_filters'), isTrue, reason: '筛选读取是只读的');

    // 关闭态 call 控制工具 → isError 拦截
    final (_, t3) = await rpc({
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'tools/call',
      'params': {
        'name': 'ui_list',
        'arguments': {},
      },
    }, tok: token);
    expect(resultOf(t3)['isError'], true);

    Pref.mcpControlEnabled = true;
    final (_, t4) = await rpc({
      'jsonrpc': '2.0',
      'id': 4,
      'method': 'tools/call',
      'params': {
        'name': 'ui_list',
        'arguments': {},
      },
    }, tok: token);
    final r4 = resultOf(t4);
    expect(r4['isError'], isNull);
    expect(jsonEncode(r4['content']), contains('ids'));

    // unknown tool → isError
    final (_, t5) = await rpc({
      'jsonrpc': '2.0',
      'id': 5,
      'method': 'tools/call',
      'params': {'name': 'nope', 'arguments': {}},
    }, tok: token);
    expect(resultOf(t5)['isError'], true);
  });

  test('tools/list_changed 广播到 GET 长流', () async {
    final req = await HttpClient().openUrl('GET', Uri.parse(base));
    req.headers.set('Authorization', 'Bearer $token');
    req.headers.set('Accept', 'text/event-stream');
    final res = await req.close();
    expect(res.statusCode, 200);
    expect(res.headers.contentType?.toString(), contains('text/event-stream'));

    // 等服务端 handler 完全 settle（判别竞态 vs 确定性 bug）
    await Future<void>.delayed(const Duration(milliseconds: 300));
    McpServer.instance.notifyToolsChanged();
    // firstWhere 直取目标帧（toList+timeout 会把已收帧一并丢弃）
    final frame = await res.transform(utf8.decoder).firstWhere(
          (s) => s.contains('tools/list_changed'),
          orElse: () => '<none>',
        ).timeout(const Duration(seconds: 3), onTimeout: () => '<timeout>');
    expect(frame, contains('tools/list_changed'));  });

  test('GET 非 SSE Accept → 405；非 POST/GET/DELETE → 405', () async {
    final (r1, _) = await rpc(null, tok: token, method: 'GET');
    expect(r1.statusCode, 405);
    final (r2, _) = await rpc(null, tok: token, method: 'PUT');
    expect(r2.statusCode, 405);
  });

  test('token 行业格式：新生成带 mcp_ 前缀；mcpServersJson 构造', () {
    expect(token, startsWith('mcp_'),
        reason: '行业标准 token 形态（sk-/ghp_ 同型），存量旧 hex 不迁移');
    final json = McpServer.mcpServersJson('http://192.168.1.5:9978', token);
    expect(json, contains('"mcpServers"'));
    expect(json, contains('"dsplayer"'));
    expect(json, contains('"url": "http://192.168.1.5:9978/mcp"'));
    // 干净 URL：JSON 里端点不带 query token，鉴权走头
    expect(json.contains('token='), isFalse);
    expect(json, contains('"Authorization": "Bearer $token"'));
  });

  test('LocalGatewayDump 可用（app_status 依赖，防回归）', () {
    expect(LocalGatewayDump.line, isA<String>());
  });

  // 2026-10-19 用户实锤：点「重置 token」后弹窗里的鉴权头没变，要退出重进
  // 才更新——因为 token 是弹窗外层 `final` 局部快照，setDlg 重绘拿不到新值。
  // 修法：鉴权头行改为构建期现读 `McpServer.instance.token`。本测试锁语义：
  // 置空后**立即**读取必须拿到与旧值不同的新 token（惰性再生）。
  test('重置 token：resetToken 换新值并 bump tokenRevision（UI 就地刷新）', () {
    final first = McpServer.instance.token;
    final revBefore = McpServer.tokenRevision.value;
    final second = McpServer.instance.resetToken();
    expect(second, isNotEmpty, reason: '惰性再生：读即生成');
    expect(second, isNot(first), reason: '重置后必须换新凭证');
    expect(second, startsWith('mcp_'));
    expect(second, McpServer.instance.token, reason: '再生后稳定不变');
    expect(McpServer.tokenRevision.value, greaterThan(revBefore),
        reason: '必须 bump 版本号，UI 靠它 ValueListenableBuilder 就地刷新');
    // 恢复本文件其它用例共用的 token（它们用 setUpAll 时取的值鉴权）
    Pref.mcpToken = token;
  });

  // 2026-10-19 真机实锤（Claude/Cursor 连真机「调用啥都各种 500」）：
  // SSE 分支的 content-type 缺 charset → dart:io 默认 latin1 编码 →
  // 任何含中文的工具结果在 res.write 抛 Invalid argument → HTTP 500。
  // 当时 78 个工具里 61 个（结果带中文的）全挂，纯 ASCII 的 17 个侥幸过。
  test('SSE 分支必须带 charset=utf-8，中文结果不得 500', () async {
    const sseAccept = 'application/json, text/event-stream';
    final (res, text) = await rpc(
      {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'ui_list',
          'arguments': <String, dynamic>{},
        },
      },
      tok: token,
      accept: sseAccept,
    );
    expect(res.statusCode, 200, reason: 'SSE 分支不得 500');
    // content-type 必须声明 utf-8（否则中文必炸）
    expect(
      res.headers.contentType?.toString() ?? '',
      contains('charset=utf-8'),
      reason: 'SSE content-type 缺 charset=utf-8 → dart:io 回落 latin1',
    );
    expect(text, contains('result'));
  });

  test('SSE 分支：含中文的工具描述请求也走通（tools/list）', () async {
    final (res, text) = await rpc(
      {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'},
      tok: token,
      accept: 'application/json, text/event-stream',
    );
    expect(res.statusCode, 200);
    // 工具描述是中文——latin1 编码必抛异常，走到这里就说明 charset 生效
    expect(text.length, greaterThan(1000));
  });
}
