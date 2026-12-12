import 'dart:convert' show jsonEncode, utf8;
import 'dart:io';

import 'package:ds_player/services/diag/detail_trace.dart'
    show DetailTrace;
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter/services.dart' show rootBundle;

/// execjs 桥（3.0.6）：py 蜘蛛 `import execjs` 的宿主侧。
///
/// 道长正版 py 源（爱奇艺/腾讯/西瓜/QQ音乐/PPTV/斗鱼）开头 import
/// execjs 并 compile+call 一段 JS 算签名；CMplayer 此前无 execjs，
/// 这批源一加载就失败。本桥把 py 侧 execjs.py 的同步 POST 转到
/// QjsRunnerPool.evalScript（独立 eval worker、每次现场建/毁引擎，
/// 全局不残留，正合 execjs 一次性语义），结果 JSON 回 py。
///
/// 安全：网关绑 0.0.0.0（局域网可达是产品功能），任意 JS 求值路由
/// 必须是 loopback-only——只放行本机 py 进程，非 loopback 一律 403。
abstract final class ExecJsBridge {
  static String? _cryptoJs;

  static Future<void> handle(HttpRequest req) async {
    final remote = req.connectionInfo?.remoteAddress;
    if (remote == null || !remote.isLoopback) {
      await _reply(req, 403, {'error': 'loopback only'});
      return;
    }
    if (req.method != 'POST') {
      await _reply(req, 405, {'error': 'POST only'});
      return;
    }
    try {
      // body 上限 2MB：签名 JS 远小于此，防本机异常源撑爆内存
      final bytes = <int>[];
      await for (final chunk in req) {
        bytes.addAll(chunk);
        if (bytes.length > 2 << 20) {
          await _reply(req, 413, {'error': 'body too large'});
          return;
        }
      }
      final body = utf8.decode(bytes);
      final decoded = JsonUtils.parse(body);
      if (decoded is! Map) {
        await _reply(req, 400, {'error': 'bad json'});
        return;
      }
      final code = decoded['code']?.toString() ?? '';
      final func = decoded['func']?.toString() ?? '';
      final args = decoded['args'];
      if (code.isEmpty || func.isEmpty) {
        await _reply(req, 400, {'error': 'code/func required'});
        return;
      }
      final script = await _buildScript(code, func, args);
      final res = await QjsRunnerPool.instance.evalScript(script);
      final err = res?['error'];
      if (err != null) {
        DetailTrace.line('execjs', 'func=$func error=$err');
        await _reply(req, 200, {'error': err.toString()});
        return;
      }
      final result = JsonUtils.parse(res?['result']?.toString() ?? '');
      DetailTrace.line('execjs', 'func=$func ok');
      await _reply(req, 200, {'result': result});
    } catch (e) {
      DetailTrace.line('execjs', 'bridge error=$e');
      await _reply(req, 200, {'error': e.toString()});
    }
  }

  /// 拼求值脚本：源 JS 原文 + IIFE 调用，JSON.stringify 带出结果
  /// （同 fixad 写法；参数经 jsonEncode 成为合法 JS 字面量，永不
  /// 裸拼接）。斗鱼源 JS 头是 Node 式 `require('crypto-js')`，
  /// QuickJS 无 require——代码含 crypto-js 时预置 catlib 的
  /// crypto-js 并垫一个只认 crypto-js 的 require。
  static Future<String> _buildScript(
      String code, String func, Object? args) async {
    final buf = StringBuffer();
    if (code.contains('crypto-js')) {
      _cryptoJs ??=
          await rootBundle.loadString('assets/qjs/catlib/crypto-js.js');
      buf
        ..writeln(_cryptoJs)
        ..writeln('var require = function (name) {'
            ' if (name === "crypto-js") return CryptoJS;'
            ' throw new Error("require not supported: " + name); };');
    }
    buf
      ..writeln(code)
      ..writeln('(function () {'
          ' var __f = eval(${jsonEncode(func)});'
          ' var __r = __f.apply(null, ${jsonEncode(args ?? const [])});'
          ' return JSON.stringify(__r === undefined ? null : __r);'
          ' })()');
    return buf.toString();
  }

  static Future<void> _reply(
      HttpRequest req, int status, Map<String, Object?> payload) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(payload));
    await req.response.close();
  }
}
