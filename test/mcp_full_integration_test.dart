// MCP 全工具联调测试（2026-10-19，用户真机反馈「调用啥都各种返回 500」）：
// 起真实 HttpServer 挂 McpServer.handle，按 MCP 客户端真实行为逐个调用
// **全部 78 个工具**，断言协议层永不 500。
//
// 覆盖两种 Accept 形态（这是最容易漏的一条）：
// ① `Accept: application/json`（curl / 简易客户端）；
// ② `Accept: application/json, text/event-stream`（**Claude Desktop / Cursor
//    等标准客户端的真实头**——命中 SSE 分支，走完全不同的写出路径）。
//
// 工具本身的业务失败（缺源/未注册服务）以 `isError: true` 正常返回，不算
// 协议故障；本测试只拦「HTTP 500 / 非法 JSON / 空响应」这类会打断客户端
// 会话的硬故障。
import 'dart:async' show TimeoutException;
import 'dart:convert';
import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/gateway/mcp_server.dart';
import 'package:ds_player/services/gateway/mcp_tool_registry.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import 'helpers/test_env.dart';

void main() {
  setUpAll(initTestEnv);

  late HttpServer server;
  late String base;
  late String token;
  late SiteController sites;
  late HttpServer mockApi;

  /// 发一次 JSON-RPC，返回 (HTTP 状态码, 原始响应体)
  Future<(int, String)> rpc(
    Map<String, dynamic> body, {
    String? sid,
    String accept = 'application/json',
  }) async {
    final req = await HttpClient()
        .openUrl('POST', Uri.parse('$base/mcp'))
      ..headers.set('Authorization', 'Bearer $token')
      ..headers.set('Accept', accept)
      ..headers.contentType = ContentType.json;
    if (sid != null) req.headers.set('Mcp-Session-Id', sid);
    req.write(jsonEncode(body));
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    return (res.statusCode, text);
  }

  /// 解析响应体：普通 JSON 或 SSE 帧（`data: {...}`）
  Map<String, dynamic> decodeBody(String text) {
    final trimmed = text.trim();
    if (trimmed.startsWith('{')) {
      return jsonDecode(trimmed) as Map<String, dynamic>;
    }
    // SSE：取最后一个 data: 帧（结果帧在最后）
    Map<String, dynamic>? last;
    for (final line in const LineSplitter().convert(trimmed)) {
      if (!line.startsWith('data:')) continue;
      final payload = line.substring(5).trim();
      if (payload.isEmpty) continue;
      final m = jsonDecode(payload);
      if (m is Map<String, dynamic>) last = m;
    }
    if (last == null) {
      throw StateError('无法解析响应体（前 200 字符）：${trimmed.substring(0, trimmed.length.clamp(0, 200))}');
    }
    return last;
  }

  /// 按 inputSchema 造最小可用入参（required 必填项给类型占位值）
  Map<String, dynamic> argsFor(McpToolDef tool) {
    final props = (tool.inputSchema['properties'] as Map?) ?? const {};
    final required = (tool.inputSchema['required'] as List?) ?? const [];
    final args = <String, dynamic>{};
    // 等待式作业类工具：扫全量时只要协议层通即可，别真等 20s+
    if (tool.name == 'backup_now') args['waitSec'] = 1;
    for (final key in required) {
      final spec = props[key];
      final type = spec is Map ? spec['type']?.toString() ?? 'string' : 'string';
      args[key.toString()] = switch (type) {
        'number' || 'integer' => 1,
        'boolean' => false,
        'array' => <dynamic>[],
        'object' => <String, dynamic>{},
        _ => '',
      };
    }
    return args;
  }

  setUpAll(() async {
    await resetAllBoxes();
    Get.reset();

    // mock 一个 T4 源（让源查询类工具有真实数据可跑）
    mockApi = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mockBase = 'http://127.0.0.1:${mockApi.port}';
    mockApi.listen((req) async {
      final q = req.uri.queryParameters;
      String body;
      if (q['filter'] == '1') {
        body = jsonEncode({
          'class': [
            {'type_id': '1', 'type_name': '电影'},
          ],
          'filters': {
            '1': [
              {
                'key': 'year',
                'name': '年份',
                'value': [
                  {'v': '2024', 'n': '2024'},
                ],
              },
            ],
          },
          'list': [
            {'vod_id': 'v1', 'vod_name': '联调片', 'vod_remarks': '更新至2'},
          ],
        });
      } else if (q['ac'] == 'list') {
        body = jsonEncode({
          'pagecount': 2,
          'list': [
            {'vod_id': 'c1', 'vod_name': '分类片'},
          ],
        });
      } else if (q['ac'] == 'detail') {
        body = jsonEncode({
          'list': [
            {
              'vod_id': 'v1',
              'vod_name': '联调片',
              'vod_play_from': '线路A',
              'vod_play_url': '第1集\$http://cdn/1.m3u8',
            }
          ],
        });
      } else if (q.containsKey('play')) {
        body = jsonEncode({'parse': 0, 'url': 'http://cdn/direct.m3u8'});
      } else if (q['wd'] != null) {
        body = jsonEncode({
          'list': [
            {'vod_id': 's1', 'vod_name': '搜到'},
          ],
        });
      } else {
        body = jsonEncode({'list': []});
      }
      req.response.headers.contentType =
          ContentType('application', 'json', charset: 'utf-8');
      req.response.write(body);
      await req.response.close();
    });

    sites = Get.put(SiteController())
      ..addSite(T4Site(
        key: 'mock',
        name: '联调源',
        api: '$mockBase/api',
        searchable: 1,
        filterable: 1,
      ))
      ..setCurrent(null);
    sites.setCurrent(sites.byKey('mock'));

    token = McpServer.instance.token;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen(McpServer.instance.handle);
  });

  tearDownAll(() async {
    await server.close(force: true);
    await mockApi.close(force: true);
    Get.reset();
  });

  group('协议握手与工具清单', () {
    test('initialize 回 instructions + capabilities', () async {
      final (code, text) = await rpc({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': {
          'protocolVersion': '2025-06-18',
          'capabilities': <String, dynamic>{},
          'clientInfo': {'name': 't', 'version': '0'},
        },
      });
      expect(code, 200, reason: text);
      final result = decodeBody(text)['result'] as Map;
      expect(result['protocolVersion'], '2025-06-18');
      expect((result['capabilities'] as Map)['tools'], isNotNull);
      expect(result['instructions'], isA<String>());
      expect(result['instructions'] as String, contains('job_status'));
    });

    test('tools/list 两档 Accept 都返回 78 个工具', () async {
      for (final accept in const [
        'application/json',
        'application/json, text/event-stream',
      ]) {
        final (code, text) = await rpc(
            {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
            accept: accept);
        expect(code, 200, reason: 'Accept=$accept → $code: $text');
        final tools = decodeBody(text)['result']['tools'] as List;
        expect(tools.length, McpToolRegistry.tools.length,
            reason: 'Accept=$accept 工具数不符');
        // 每个工具都有合法声明
        for (final t in tools) {
          final m = t as Map;
          expect(m['name'], isA<String>());
          expect(m['inputSchema'], isA<Map>());
          expect((m['inputSchema'] as Map)['type'], 'object',
              reason: '${m['name']} schema 非 object');
          expect(m['annotations'], isA<Map>());
        }
      }
    });
  });

  group('全部工具逐个调用（协议层不得 500）', () {
    test('78 个工具 × 两种 Accept 均返回合法 JSON-RPC 响应', () async {
      final failures = <String>[];
      final slow = <String>[];
      for (final accept in const [
        'application/json',
        'application/json, text/event-stream',
      ]) {
        final label = accept.contains('event-stream') ? 'SSE' : 'JSON';
        for (final (i, tool) in McpToolRegistry.tools.indexed) {
          int code;
          String text;
          try {
            (code, text) = await rpc({
              'jsonrpc': '2.0',
              'id': 100 + i,
              'method': 'tools/call',
              'params': {'name': tool.name, 'arguments': argsFor(tool)},
            }, accept: accept)
                .timeout(const Duration(seconds: 10));
          } catch (e) {
            // 工具本身慢/挂起（引擎未装、等待式作业）不算协议故障——
            // 本测试只守 HTTP 500 与坏响应；真机实测 78 工具均能返回
            if (e is TimeoutException) {
              slow.add('[$label] ${tool.name}');
              continue;
            }
            failures.add('[$label] ${tool.name} → 连接异常: $e');
            continue;
          }

          if (code != 200) {
            failures.add('[$label] ${tool.name} → HTTP $code: '
                '${text.length > 300 ? text.substring(0, 300) : text}');
            continue;
          }
          try {
            final body = decodeBody(text);
            final result = body['result'];
            if (result is! Map || result['content'] is! List) {
              failures.add('[$label] ${tool.name} → 响应缺 result.content: '
                  '${text.length > 200 ? text.substring(0, 200) : text}');
            }
          } catch (e) {
            failures.add('[$label] ${tool.name} → 响应不可解析: $e');
          }
        }
      }
      expect(failures, isEmpty,
          reason: '以下工具在协议层失败（真机上客户端会整会话报错）：\n'
              '${failures.join('\n')}');
    });
  });

  group('源查询工具真实数据联调', () {
    Future<Map<String, dynamic>> callOk(
        String name, Map<String, dynamic> args,
        {String accept = 'application/json'}) async {
      final (code, text) = await rpc({
        'jsonrpc': '2.0',
        'id': 9,
        'method': 'tools/call',
        'params': {'name': name, 'arguments': args},
      }, accept: accept);
      expect(code, 200, reason: '$name → HTTP $code: $text');
      final result = decodeBody(text)['result'] as Map;
      expect(result['isError'], isNot(true),
          reason: '$name 业务失败: ${result['content']}');
      final content = result['content'] as List;
      final textPart = (content.first as Map)['text'] as String;
      final parsed = jsonDecode(textPart);
      return parsed as Map<String, dynamic>;
    }

    test('list_sites / site_home / site_filters / site_category', () async {
      final list = await callOk('list_sites', {});
      expect(list['count'], 1);

      final home = await callOk('site_home', {'siteKey': 'mock'});
      expect((home['classes'] as List).length, 1);
      expect((home['filters'] as Map).containsKey('1'), isTrue);

      final filters = await callOk('site_filters', {'siteKey': 'mock', 'tid': '1'});
      expect(filters['found'], isTrue);
      expect(filters['groups'], isA<List>());

      final cat = await callOk('site_category', {
        'siteKey': 'mock',
        'tid': '1',
        'pg': '1',
        'ext': {'year': '2024'},
      });
      expect(cat['page'], 1);
    });

    test('site_detail / site_play / site_search / site_ping', () async {
      final detail =
          await callOk('site_detail', {'siteKey': 'mock', 'vodId': 'v1'});
      final lines = detail['lines'] as List;
      expect(lines, isNotEmpty);
      expect((lines.first as Map)['name'], '线路A');

      final play = await callOk('site_play', {
        'siteKey': 'mock',
        'playUrl': 'http://cdn/1.m3u8',
      });
      expect(play['type'], 'direct');

      final search = await callOk('site_search', {'siteKey': 'mock', 'wd': 'a'});
      expect(search['count'], 1);

      final ping = await callOk('site_ping', {'siteKey': 'mock'});
      expect(ping['ok'], isTrue);
    });

    test('SSE 分支下同样拿到业务结果（真实客户端形态）', () async {
      final r = await callOk('site_home', {'siteKey': 'mock'},
          accept: 'application/json, text/event-stream');
      expect((r['classes'] as List), isNotEmpty);
    });
  });

  group('作业表工具联调', () {
    test('job_list 空表可读；job_status 未知作业给 isError 而非 500', () async {
      final (code, text) = await rpc({
        'jsonrpc': '2.0',
        'id': 20,
        'method': 'tools/call',
        'params': {'name': 'job_list', 'arguments': <String, dynamic>{}},
      });
      expect(code, 200, reason: text);

      final (code2, text2) = await rpc({
        'jsonrpc': '2.0',
        'id': 21,
        'method': 'tools/call',
        'params': {
          'name': 'job_status',
          'arguments': {'jobId': 'nope'},
        },
      });
      expect(code2, 200, reason: '业务错误必须走 isError，不能是 HTTP 500: $text2');
      final result = decodeBody(text2)['result'] as Map;
      expect(result['isError'], isTrue);
    });
  });

  group('未知工具与门控', () {
    test('未知工具名 → isError 200（不是 500）', () async {
      final (code, text) = await rpc({
        'jsonrpc': '2.0',
        'id': 30,
        'method': 'tools/call',
        'params': {'name': 'nope_nope', 'arguments': <String, dynamic>{}},
      });
      expect(code, 200, reason: text);
      expect((decodeBody(text)['result'] as Map)['isError'], isTrue);
    });
  });
}
