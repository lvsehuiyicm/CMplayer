import 'dart:async' show TimeoutException;
import 'dart:convert' show base64, utf8;

import 'package:crypto/crypto.dart' show md5;
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_rule.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter/services.dart' show rootBundle;

/// 书源 JS 段宿主：跑在现有 QuickJS eval 通道上（与洛雪音源同款
/// 一次 eval 一次请求）。垫片提供 legado 的 java.* 子集：
/// ajax/get/post（同步 _http）、base64、md5、put/get 变量、
/// getString/getElements（字面量规则由 Dart 侧预求值注入）、
/// cookie/cache 存根、result/baseUrl/key/page/book/chapter/source。
/// 不支持的 java 方法调用抛错，由上层按源报错。
abstract final class LegadoJs {
  static const _marker = '__LEGADO_RESULT__';
  static const _softTimeout = Duration(seconds: 40);
  static String? _cryptoJs;

  /// 构造可挂到 [RuleContext.jsEval] 的求值函数。
  /// [content] 为当前页原文（java.getString 预求值用）。
  static Future<Object?> Function(String, Object?, RuleContext) evaluator({
    required LegadoSource source,
    required Object? content,
  }) {
    return (js, result, ctx) => _eval(
          source: source,
          content: content,
          js: js,
          result: result,
          ctx: ctx,
        );
  }

  static Future<Object?> _eval({
    required LegadoSource source,
    required Object? content,
    required String js,
    required Object? result,
    required RuleContext ctx,
  }) async {
    // java.getString("规则") / java.getElements("规则") 字面量预求值：
    // 同步 JS 里回调不了 Dart，先在 Dart 侧算好注入缓存表。
    final ruleCache = <String, Object?>{};
    final ruleCall = RegExp(
      r'''java\.(getString|getElements|getStringList)\(\s*(?:"([^"]*)"|'([^']*)')''',
    );
    for (final m in ruleCall.allMatches(js)) {
      final rule = m.group(2) ?? m.group(3) ?? '';
      if (rule.isEmpty || ruleCache.containsKey(rule)) continue;
      try {
        if (m.group(1) == 'getElements') {
          final els = await LegadoRule.getElements(content, rule, ctx);
          ruleCache[rule] = [
            for (final e in els) e?.toString() ?? '',
          ];
        } else {
          ruleCache[rule] =
              await LegadoRule.getString(content, rule, ctx);
        }
      } catch (_) {
        ruleCache[rule] = m.group(1) == 'getElements' ? const [] : '';
      }
    }

    final buf = StringBuffer();
    if (js.contains('CryptoJS') ||
        js.contains('md5Encode') ||
        js.contains('aes') ||
        js.contains('des')) {
      _cryptoJs ??=
          await rootBundle.loadString('assets/qjs/catlib/crypto-js.js');
      buf.writeln(_cryptoJs);
    }
    final inject = <String, Object?>{
      'result': result,
      'baseUrl': ctx.baseUrl,
      'vars': ctx.vars,
      'ruleCache': ruleCache,
      'sourceUrl': source.url,
      'sourceName': source.name,
      ...ctx.jsVars,
    };
    buf
      ..writeln('globalThis.__legadoInject = ${JsonUtils.encode(inject)};')
      ..writeln(_prelude)
      ..writeln('globalThis.__legadoRun(${JsonUtils.encode(js)});');

    final Map? res;
    try {
      res = await QjsRunnerPool.instance
          .evalScript(buf.toString())
          .timeout(_softTimeout);
    } on TimeoutException {
      throw LegadoException('书源脚本执行超时');
    } on QjsException catch (e) {
      throw LegadoException('书源脚本失败：${e.message}');
    }
    final log = res?['log']?.toString() ?? '';
    Map<String, dynamic>? payload;
    for (final line in log.split('\n')) {
      final i = line.indexOf(_marker);
      if (i < 0) continue;
      payload = JsonUtils.parseMap(line.substring(i + _marker.length));
    }
    if (payload == null) {
      final err = res?['error']?.toString();
      throw LegadoException(
          err != null && err.isNotEmpty ? '书源脚本失败：$err' : '书源脚本无响应');
    }
    // java.put 的变量回写共享表
    final vars = payload['vars'];
    if (vars is Map) {
      vars.forEach((k, v) => ctx.vars[k.toString()] = v?.toString() ?? '');
    }
    if (payload['ok'] != true) {
      throw LegadoException(payload['error']?.toString() ?? '书源脚本失败');
    }
    return payload['result'];
  }

  /// Dart 侧 md5（java.md5Encode 的 JS 实现走 CryptoJS 时用不到，
  /// 保留给上层拼 URL 签名等场景）。
  static String md5Hex(String s) => md5.convert(utf8.encode(s)).toString();

  static String base64Encode(String s) => base64.encode(utf8.encode(s));

  static const _prelude = r'''
(function () {
  var inj = globalThis.__legadoInject || {};
  var vars = inj.vars || {};
  var ruleCache = inj.ruleCache || {};
  globalThis.result = inj.result;
  globalThis.baseUrl = inj.baseUrl || '';
  globalThis.key = inj.key || '';
  globalThis.page = inj.page || 1;
  globalThis.book = inj.book || {};
  globalThis.chapter = inj.chapter || {};
  globalThis.source = {
    key: inj.sourceUrl || '',
    bookSourceName: inj.sourceName || '',
    bookSourceUrl: inj.sourceUrl || '',
    getKey: function () { return inj.sourceUrl || ''; },
    getTag: function () { return inj.sourceName || ''; },
    getVariable: function () { return vars.__sourceVar || ''; },
    setVariable: function (v) { vars.__sourceVar = String(v); },
  };
  globalThis.cookie = {
    getCookie: function () { return vars.__cookie || ''; },
    setCookie: function (u, c) { vars.__cookie = String(c); },
    removeCookie: function () { vars.__cookie = ''; },
  };
  globalThis.cache = {
    get: function (k) { return vars['cache:' + k] || null; },
    put: function (k, v) { vars['cache:' + k] = String(v); },
    delete: function (k) { delete vars['cache:' + k]; },
  };

  function httpSync(url, method, body, headers) {
    var res = _http(String(url), {
      method: String(method || 'get').toLowerCase(),
      headers: headers || {},
      body: body == null ? null : String(body),
      timeout: 20000,
    });
    return res && res.content != null ? String(res.content) : '';
  }
  function parseOption(option) {
    if (!option) return {};
    if (typeof option === 'string') {
      try { return JSON.parse(option); } catch (e) { return {}; }
    }
    return option;
  }
  function b64encode(s) {
    if (typeof CryptoJS !== 'undefined') {
      return CryptoJS.enc.Base64.stringify(CryptoJS.enc.Utf8.parse(String(s)));
    }
    return btoa(unescape(encodeURIComponent(String(s))));
  }
  function b64decode(s) {
    if (typeof CryptoJS !== 'undefined') {
      return CryptoJS.enc.Utf8.stringify(CryptoJS.enc.Base64.parse(String(s)));
    }
    return decodeURIComponent(escape(atob(String(s))));
  }

  globalThis.java = {
    ajax: function (url) {
      var u = String(url);
      var opt = {};
      var idx = u.indexOf(',{');
      if (idx >= 0) {
        opt = parseOption(u.substring(idx + 1));
        u = u.substring(0, idx);
      }
      return httpSync(u, opt.method || 'GET', opt.body, opt.headers);
    },
    get: function (url, headers) {
      return httpSync(url, 'GET', null, headers);
    },
    post: function (url, body, headers) {
      return httpSync(url, 'POST', body, headers);
    },
    connect: function (url) {
      return { body: function () { return httpSync(url, 'GET', null, null); } };
    },
    base64Encode: b64encode,
    base64Decode: b64decode,
    base64DecodeToString: b64decode,
    md5Encode: function (s) {
      if (typeof CryptoJS !== 'undefined') {
        return CryptoJS.MD5(String(s)).toString();
      }
      throw new Error('md5Encode 不可用');
    },
    md5Encode16: function (s) {
      return globalThis.java.md5Encode(s).substring(8, 24);
    },
    put: function (k, v) { vars[String(k)] = String(v); return v; },
    get: function (k) { return vars[String(k)] || ''; },
    getString: function (rule) {
      var v = ruleCache[String(rule)];
      return v == null ? '' : String(v);
    },
    getStringList: function (rule) {
      var v = ruleCache[String(rule)];
      return Array.isArray(v) ? v : (v ? [String(v)] : []);
    },
    getElements: function (rule) {
      var v = ruleCache[String(rule)];
      var arr = Array.isArray(v) ? v : [];
      arr.toArray = function () { return arr.slice(); };
      return arr;
    },
    getElement: function (rule) {
      var arr = globalThis.java.getElements(rule);
      return arr.length ? arr[0] : '';
    },
    setContent: function (c) { globalThis.result = c; },
    getSource: function () { return globalThis.source; },
    getBook: function () { return globalThis.book; },
    getChapter: function () { return globalThis.chapter; },
    timeFormat: function (t) {
      var d = new Date(Number(t) || Date.now());
      function p(n) { return (n < 10 ? '0' : '') + n; }
      return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) +
        ' ' + p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
    },
    timeFormatUTC: function (t) { return globalThis.java.timeFormat(t); },
    encodeURI: function (s) { return encodeURI(String(s)); },
    getVerificationCode: function () {
      throw new Error('该书源需要验证码，暂不支持');
    },
    startBrowser: function () { throw new Error('该书源需要浏览器验证，暂不支持'); },
    startBrowserAwait: function () { throw new Error('该书源需要浏览器验证，暂不支持'); },
    webView: function () { throw new Error('该书源需要 WebView，暂不支持'); },
    toast: function () {},
    log: function () {},
    longToast: function () {},
  };
  // 常见全局别名
  globalThis.Packages = {};
  globalThis.JavaImporter = function () {
    return { importPackage: function () {}, importClass: function () {} };
  };
  if (typeof globalThis.atob === 'undefined') {
    globalThis.atob = function (s) { return b64decode(s); };
    globalThis.btoa = function (s) { return b64encode(s); };
  }
  if (typeof globalThis.setTimeout === 'undefined') {
    globalThis.setTimeout = function (fn) { if (fn) fn(); return 0; };
    globalThis.clearTimeout = function () {};
  }

  globalThis.__legadoRun = function (js) {
    function out(obj) {
      obj.vars = vars;
      try { console.log('__LEGADO_RESULT__' + JSON.stringify(obj)); } catch (e) {}
    }
    try {
      var r = eval(js);
      if (r && typeof r.then === 'function') {
        r.then(function (v) {
          out({ ok: true, result: v === undefined ? null : v });
        }).catch(function (e) {
          out({ ok: false, error: String((e && e.message) || e) });
        });
      } else {
        out({ ok: true, result: r === undefined ? globalThis.result : r });
      }
    } catch (e) {
      out({ ok: false, error: String((e && e.message) || e || '脚本错误') });
    }
  };
})();
''';
}
