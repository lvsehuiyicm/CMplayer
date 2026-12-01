import 'dart:async';
import 'dart:convert' show base64, jsonEncode, utf8;
import 'dart:io';
import 'dart:math' show Random;

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart' show sha1;
import 'package:ds_player/common/constants.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/detail/detail_controller.dart' show DetailArgs, DetailController;
import 'package:ds_player/pages/shell/shell_page.dart' show ShellController;
import 'package:ds_player/plugin/player_kernel/models/data_status.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;
import 'package:ds_player/services/history_service.dart' show HistoryService;
import 'package:ds_player/services/media/idm_downloader.dart' show IdmDownloader;
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:ds_player/services/site/site_service.dart'
    show SiteController, SiteTuple;
import 'package:ds_player/services/web/web_ds_js.dart' show dsJsSource;
import 'package:ds_player/services/web/web_resolvers.dart';
import 'package:ds_player/services/web/web_store.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, MethodChannel;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:ds_player/pages/web/webview_page.dart' show WebviewPageArgs;

/// Web 源 ds 桥（docs/web/WEB-SOURCE-DESIGN.md §四 + §十四 fm 兼容层）。
///
/// 单 handler 信封协议：页面 JS `__dsCall(ns, method, args)` →
/// `window.flutter_inappwebview.callHandler('dsBridge', envelope)` →
/// Dart 分发 → 返回 `{seq, ok, data?, error?}` → JS Promise resolve。
/// fm 兼容层（window.fm/fongmiBridge/fongmiClient）由 ds.js 在
/// AT_DOCUMENT_START 同步定义——标杆源 head polyfill 第一行就探测它们。
/// 原生窗口钩子（docs/web/WEB-WINDOW-DESIGN.md v2）：窗口桥实例无 iaw
/// controller，导航/提示/哨兵注册经钩子转发到原生 WebWindowActivity。
/// 实现见 WebWindowBridge（winId 通道路由）。
abstract class DsWindowHook {
  /// ds.nav.back → 窗口 WebView goBack（无可退历史由原生侧 finish）
  void winGoBack();

  /// ds.nav.toast → 原生 Toast（主引擎 SmartDialog 在主任务窗口看不见）
  void winToast(String msg);

  /// ds.nav.reload → 窗口页面 URL 重写重载（主窗 loadUrl 同款的 JS 侧落法）
  void winReload();

  /// episodes 哨兵注册（远端 resolver 形态——回查经窗口桥 evalJs 在
  /// 窗口页面执行 `__dsResolver(ep)`）；返回 `webresolve://<token>`
  String registerEp(Map<dynamic, dynamic> ep);
}

class DsBridge {
  DsBridge._({
    required this.siteKey,
    required this.scope,
    this.siteName = '',
    this.homePage = '',
    this.siteExt = '',
  }) : windowHook = null;

  /// 原生窗口实例（信封经 WebWindowBridge 转入，controller 恒 null）
  DsBridge.forWindow({
    required this.siteKey,
    required this.scope,
    required DsWindowHook hook,
    this.siteName = '',
    this.homePage = '',
    this.siteExt = '',
  }) : windowHook = hook;

  final String siteKey;
  final String scope;

  /// 站点名/homePage（info.site/config 回显；缺省回落 siteKey）。
  /// homePage = WebPane 实际加载 URL（web:// 剥后形态）
  final String siteName;
  final String homePage;

  /// 源配置 ext（booster 增强脚本；ext.info 的 matched/enabled 判据）
  final String siteExt;

  /// 非 null = 原生窗口模式（无 controller，能力经钩子转发）
  final DsWindowHook? windowHook;

  /// env 快照提供者（ui.getViewport 直读；无 WebPane 语境回落空表）
  Map<String, dynamic> Function()? envProvider;

  /// ds.req 并发闸（单 WebView 并发 16，超限直接 error——防页面失控）
  int _inflight = 0;
  static const _maxInflight = 16;

  /// openVod 1s 窗口去重（恶意源/页面 bug 狂开详情页防护，Web 源设计 §十三）；
  /// 上限 32 条防进程级无限增长（超限丢最旧）
  final _lastOpenVod = <String, DateTime>{};
  static const _maxOpenVodSig = 32;

  /// 宿主回调（实例化——双 WebPane（home/vod）+ 全屏页并存时 static 单槽
  /// 会被最后 attach 者覆盖串台：点播页源 B 的 ds.fullscreen 会打开首页
  /// 源 A 的全屏页。回调绑定发起调用的桥实例，各回各家）
  void Function(String title)? onTitle;
  void Function(bool enter)? onFullscreen;

  /// 已 attach 桥注册表（生命周期随 WebView；automation/生命周期事件的
  /// 广播目标）。末位 = 前台桥：全屏页 attach 晚于小窗居末，dispose 摘除
  /// 后末位回落小窗——requestFullscreen 的转发目标恰好随前台迁移
  static final List<DsBridge> _attached = <DsBridge>[];

  /// automation/宿主侧全屏请求（webfs action 等）：转发给前台桥
  ///（无活桥 = 无 Web 页面在跑，no-op）
  static void requestFullscreen(bool enter) {
    if (_attached.isEmpty) return;
    _attached.last.onFullscreen?.call(enter);
  }

  // ============ attach 工厂 ============

  /// 注册 handler（onWebViewCreated 回调里调用）。
  /// ds.js 脚本经 [userScripts] 在 InAppWebView **构造参数**传入——
  /// iaw 的 initialUserScripts 只在创建期生效，运行期补挂无效。
  static DsBridge registerHandler(
    iaw.InAppWebViewController controller, {
    required String siteKey,
    required String scope,
    String siteName = '',
    String homePage = '',
    String siteExt = '',
  }) {
    final bridge = DsBridge._(
      siteKey: siteKey,
      scope: scope,
      siteName: siteName,
      homePage: homePage,
      siteExt: siteExt,
    );
    controller.addJavaScriptHandler(
      handlerName: 'dsBridge',
      callback: (List<dynamic> args) {
        // iaw Android：handler 返回 Future 时原生侧等完成再回 JS（Promise 直返）
        return bridge._onEnvelope(args, controller);
      },
    );
    _attached.add(bridge);
    debugPrint('[WEB] bridge attach site=$siteKey scope=$scope');
    return bridge;
  }

  /// WebView dispose 摘除（WebPane/全屏页 dispose 调用）：退出注册表，
  /// automation/生命周期事件不再转发到已死 WebView
  void detach() {
    _attached.remove(this);
  }

  /// ds.js 注入脚本（构造 InAppWebView 时挂 initialUserScripts）
  static List<iaw.UserScript> userScripts(Map<String, dynamic> env) => [
    iaw.UserScript(
      source: dsJsSource(env),
      injectionTime: iaw.UserScriptInjectionTime.AT_DOCUMENT_START,
      forMainFrameOnly: true,
    ),
  ];

  // ============ 信封分发 ============

  Future<Map<String, dynamic>> _onEnvelope(
    List<dynamic> args,
    iaw.InAppWebViewController? controller,
  ) {
    Map? envelope;
    final first = args.isNotEmpty ? args.first : null;
    if (first is Map) {
      envelope = first;
    } else if (first is String) {
      envelope = JsonUtils.parseMap(first);
    }
    return handleEnvelope(envelope, controller);
  }

  /// 信封处理主体（WebView handler 与原生窗口桥转发共用入口）。
  /// 窗口模式 controller 传 null（能力经 windowHook 转发）
  Future<Map<String, dynamic>> handleEnvelope(
    Map? envelope,
    iaw.InAppWebViewController? controller,
  ) async {
    final seq = envelope?['seq']?.toString() ?? '0';
    final ns = envelope?['ns']?.toString() ?? '';
    final method = envelope?['method']?.toString() ?? '';
    final payload = envelope?['args'];
    try {
      final data = await _dispatch(ns, method, payload, controller);
      return {'seq': seq, 'ok': true, 'data': data};
    } catch (e) {
      debugPrint('[WEB] ds.$ns.$method error: $e');
      return {'seq': seq, 'ok': false, 'error': e.toString()};
    }
  }

  Future<dynamic> _dispatch(
    String ns,
    String method,
    dynamic args,
    iaw.InAppWebViewController? controller,
  ) {
    final a = args is Map ? args : const <String, dynamic>{};
    switch (ns) {
      case 'req':
        return _httpReq(a);
      case 'store':
        return _storeCall(method, a);
      case 'openVod':
        // ds 规范形态：vod 字段直传（vod_play_url 由页面自拼）；episodes
        // 数组形态与 fm.vodInline 同一条拍平+哨兵路径
        return _openVodSpec(a, controller);
      case 'fmplay':
        // fm.play(uri,title,opt) / ds.play(spec) 统一归一后走单集 openVod
        return _openVodSpec(_normalizePlaySpec(a), controller);
      case 'fmvod':
        // fm.vodInline（vod_play_url/episodes 直推）与 fm.vod（原生详情
        // 链路，siteKey+vodId 现拉）同 ns 分 method
        return method == 'vod'
            ? _fmVodCall(a)
            : _openVodSpec(a, controller);
      case 'info':
        return _infoCall(method, a);
      case 'pan':
        return _panCall(method, a, controller);
      case 'player':
        return _playerCall(method, a);
      case 'ext':
        return _extCall(method, a);
      case 'nav':
      case 'ui':
        return _navCall(method, a, controller);
      case 'sys':
        return _sysCall(method, a, controller);
      default:
        throw 'unknown ds namespace: $ns.$method';
    }
  }

  /// 路由类动作共享 1s 窗节流（设计 §六：恶意源防路由轰炸弹层叠加）。
  /// 返回 true = 本次调用落在窗口内被丢弃（调用方 resolve `{throttled:true}`）
  bool _throttleRoute(String sig) {
    final now = DateTime.now();
    final last = _lastOpenVod[sig];
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      debugPrint('[WEB] route throttled: $sig');
      return true;
    }
    if (_lastOpenVod.length >= _maxOpenVodSig) {
      _lastOpenVod.remove(_lastOpenVod.keys.first);
    }
    _lastOpenVod[sig] = now;
    return false;
  }

  // ============ L1 网络 ds.req ============

  static Map<String, String>? _stringMap(dynamic raw) {
    if (raw is! Map) return null;
    return raw.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
  }

  // ============ 网关自护（2026-10-20 外部安全评估驱动的桥面审计）============
  //
  // 漏洞链（已实证可达，静态链路完整）：任意 web 源页面（含页面内被导航/
  // iframe 的第三方页面）→ ds.req（原生栈发请求，无 CORS）→ 本机网关
  // 9978-9998 → `/t4.json` 全量导出用户源配置（含 URL 内嵌 pwd）、
  // `/remote/key/<code>` 遥控按键注入（默认开）、`/action` 推送注入。
  // 页面对自家网关没有任何正当业务理由——桥层一刀切拒绝；LAN 侧网关
  // 端点的鉴权是独立的产品决策，不在此处处理。

  /// 本机地址集（回环字面量 + 各网卡 IP），会话内缓存。
  static Set<String>? _ownAddrCache;

  static Future<Set<String>> _ownAddrs() async {
    final c = _ownAddrCache;
    if (c != null) return c;
    final addrs = <String>{'127.0.0.1', '::1', 'localhost'};
    try {
      final ifs = await NetworkInterface.list(includeLoopback: true);
      for (final n in ifs) {
        for (final a in n.addresses) {
          addrs.add(a.address);
        }
      }
    } catch (_) {
      // 网卡枚举失败：只剩回环字面量兜底
    }
    return _ownAddrCache = addrs;
  }

  /// 纯判定（单测直入）：URL 是否指向自家网关。
  /// 端口先比（无显式端口时 [Uri.port] 是 80/443 默认值，必不等于网关端口，
  /// 常规请求零成本短路）；host 命中本机地址集或其解析结果命中即拒。
  @visibleForTesting
  static bool isGatewayTarget(
    Uri uri,
    int? gwPort,
    Set<String> ownAddrs,
    List<String> resolvedHostIps,
  ) {
    if (gwPort == null) return false;
    if (uri.port != gwPort) return false;
    final host = uri.host.toLowerCase();
    if (ownAddrs.contains(host)) return true;
    return resolvedHostIps.any(ownAddrs.contains);
  }

  /// [isGatewayTarget] 的运行时包装：host 非本机字面量时做 DNS 解析
  /// （防 rebinding——`gw.attacker.com` 解到 127.0.0.1）。只在端口已命中
  /// 网关端口时才解析，正常请求零开销。
  static Future<bool> _targetsGateway(Uri uri) async {
    final port = LocalGatewayPort.value;
    if (port == null) return false;
    if (uri.port != port) return false;
    final own = await _ownAddrs();
    final host = uri.host.toLowerCase();
    if (InternetAddress.tryParse(host) != null) {
      return own.contains(host);
    }
    if (own.contains(host)) return true;
    try {
      final list = await InternetAddress.lookup(host)
          .timeout(const Duration(seconds: 3));
      return list.any((a) => own.contains(a.address));
    } catch (_) {
      return false;
    }
  }

  static Map<String, dynamic> _gatewayBlocked(String url) => {
        'ok': false,
        'status': 0,
        'headers': const {},
        'url': url,
        'cookies': const <String>[],
        'error': 'blocked: local gateway',
      };

  /// ds.req 实现（参数对齐 qjs `_http` 契约，host_api.dart）。
  /// 桥内独立 HttpClient（不走全局 Dio），请求由 Dart 原生栈发出，
  /// 天然绕过 WebView 同源策略。
  Future<Map<String, dynamic>> _httpReq(Map<dynamic, dynamic> a) async {
    if (_inflight >= _maxInflight) {
      return {
        'ok': false,
        'status': 0,
        'headers': const {},
        'url': a['url']?.toString() ?? '',
        'cookies': const <String>[],
        'error': '并发超限',
      };
    }
    _inflight++;
    try {
      return await _httpReqInner(a);
    } finally {
      _inflight--;
    }
  }

  Future<Map<String, dynamic>> _httpReqInner(Map<dynamic, dynamic> a) async {
    final url = a['url']?.toString() ?? '';
    if (url.isEmpty) {
      return {
        'ok': false,
        'status': 0,
        'headers': const {},
        'url': '',
        'cookies': const <String>[],
        'error': 'empty url',
      };
    }
    // 网关自护：初始 URL 直指自家网关（含本机 LAN IP/重绑定域名）即拒
    {
      final uri = Uri.tryParse(url);
      if (uri != null && await _targetsGateway(uri)) {
        return _gatewayBlocked(url);
      }
    }
    final method = (a['method']?.toString() ?? 'GET').toUpperCase();
    var headers = _stringMap(a['headers']) ?? <String, String>{};
    final responseType = a['responseType']?.toString() ?? 'text';
    final timeoutSec = (a['timeout'] is num)
        ? (a['timeout'] as num).toDouble()
        : (int.tryParse('${a['timeout']}') ?? 20);
    // 单请求 60s 硬顶（防页面失控）；非法值一律落顶
    final effTimeout = timeoutSec <= 0 || timeoutSec > 60
        ? const Duration(seconds: 60)
        : Duration(milliseconds: (timeoutSec * 1000).round());
    final redirectNum = a['redirect'] is num
        ? (a['redirect'] as num).toInt()
        : int.tryParse('${a['redirect']}') ?? 1;
    final followRedirects = redirectNum != 0;

    var effectiveUrl = url;
    String? body;
    // body：原始串直传优先（fm 兼容/标杆源用法）；data 按 postType 序列化
    //（GET 时拼 query，qjs http 语义）
    final rawData = a['data'];
    final rawBody = a['body']?.toString();
    final postType = a['postType']?.toString() ?? 'json';
    if (method == 'GET' || method == 'HEAD') {
      if (rawData is Map && rawData.isNotEmpty) {
        final q = rawData.map(
          (k, v) => MapEntry(
            Uri.encodeComponent(k.toString()),
            Uri.encodeComponent(v?.toString() ?? ''),
          ),
        );
        effectiveUrl =
            '$url${url.contains('?') ? '&' : '?'}${q.entries.map((e) => '${e.key}=${e.value}').join('&')}';
      }
    } else if (rawBody != null && rawBody.isNotEmpty) {
      body = rawBody;
    } else if (rawData is Map && rawData.isNotEmpty) {
      switch (postType) {
        case 'form':
          body = rawData
              .map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''))
              .entries
              .map(
                (e) =>
                    '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}',
              )
              .join('&');
          headers.putIfAbsent(
            'Content-Type',
            () => 'application/x-www-form-urlencoded',
          );
        case 'form-data':
          final boundary = 'dsb${DateTime.now().microsecondsSinceEpoch}';
          final sb = StringBuffer();
          rawData.forEach((k, v) {
            sb
              ..write('--$boundary\r\n')
              ..write('Content-Disposition: form-data; name="$k"\r\n\r\n')
              ..write('${v ?? ''}\r\n');
          });
          sb.write('--$boundary--\r\n');
          body = sb.toString();
          headers.putIfAbsent(
            'Content-Type',
            () => 'multipart/form-data; boundary=$boundary',
          );
        default: // json
          body = jsonEncode(rawData);
          headers.putIfAbsent('Content-Type', () => 'application/json');
      }
    }
    // credentials:'include' 会话 cookie 注入（显式 headers 优先）
    headers = await _applyCredentials(headers, a['credentials'], effectiveUrl);
    return _doRequest(
      effectiveUrl,
      method,
      headers,
      body,
      responseType,
      effTimeout,
      followRedirects,
    );
  }

  /// fm.req credentials:'include'（设计 §4.1）：取该 URL 域 WebView 会话
  /// cookie 拼 `Cookie: k=v; …`；**显式 headers.Cookie 优先**（webhtv 同
  /// 语义，纯函数 mergeCredentialsHeader 单测直入）。读 cookie 失败降级空串
  /// （不放行失败——请求照发，只是无会话 cookie）
  static Future<Map<String, String>> _applyCredentials(
    Map<String, String> headers,
    dynamic credentials,
    String url,
  ) async {
    if (credentials?.toString() != 'include') return headers;
    String cookie = '';
    try {
      final list =
          await iaw.CookieManager.instance().getCookies(url: iaw.WebUri(url));
      cookie = list
          .where((c) => c.name.isNotEmpty)
          .map((c) => '${c.name}=${c.value}')
          .join('; ');
    } catch (e) {
      debugPrint('[WEB] credentials cookie read failed: $e');
    }
    return mergeCredentialsHeader(headers, cookie);
  }

  /// credentials 头合并（纯函数）：空 cookie / 已有显式 Cookie 头 → 原样
  static Map<String, String> mergeCredentialsHeader(
    Map<String, String> headers,
    String cookieHeader,
  ) {
    if (cookieHeader.isEmpty) return headers;
    final hasExplicit =
        headers.keys.any((k) => k.toLowerCase() == 'cookie');
    if (hasExplicit) return headers;
    return {...headers, 'Cookie': cookieHeader};
  }

  Future<Map<String, dynamic>> _doRequest(
    String url,
    String method,
    Map<String, String> headers,
    String? body,
    String responseType,
    Duration timeout,
    bool followRedirects,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.openUrl(method, Uri.parse(url)).timeout(timeout)
        ..followRedirects = followRedirects
        ..maxRedirects = followRedirects ? 5 : 0;
      headers.forEach((k, v) {
        try {
          req.headers.set(k, v);
        } catch (_) {}
      });
      if (body != null && method != 'GET' && method != 'HEAD') {
        req.add(utf8.encode(body));
      }
      final resp = await req.close().timeout(timeout);
      final status = resp.statusCode;
      // 网关自护（重定向防线）：HttpClient 自动跟随的重定向逐跳复查——
      // `evil.com → 302 → 127.0.0.1:9978/t4.json` 形态绕过初始 URL 检查，
      // 命中即扣留响应体（请求已发生但页面读不到任何返回）。
      if (resp.redirects.isNotEmpty) {
        final base = Uri.parse(url);
        var hit = false;
        for (final r in resp.redirects) {
          final hop = base.resolve(r.location.toString());
          if (await _targetsGateway(hop)) {
            hit = true;
            break;
          }
        }
        if (hit) {
          unawaited(resp.drain<void>().catchError((Object _) {}));
          return _gatewayBlocked(url);
        }
      }
      final respHeaders = <String, String>{};
      resp.headers.forEach((name, values) {
        if (values.isNotEmpty) respHeaders[name] = values.join(', ');
      });
      // set-cookie 单列数组（fm.req resp.cookies，设计 §4.1；headers 里的
      // join 形态同时保留——两种消费姿势都可用）
      final respCookies = resp.headers['set-cookie'] ?? const <String>[];
      final bytes = await resp.fold<List<int>>(
        <int>[],
        (acc, c) => acc..addAll(c),
      );
      // responseType base64 = 原始字节 base64；json/text 走容错解码
      final bodyText = responseType == 'base64'
          ? base64.encode(bytes)
          : utf8.decode(bytes, allowMalformed: true);
      // ok 语义与浏览器 fetch 一致：<400；4xx/5xx ok=false（status 保留）。
      // responseType json 解析失败不抛（返回 text + ok 原值），由页面自
      // parse——qjs 范式「B 站 gson 严格模式会炸」直接继承（标杆源一律
      // responseType:'text' 自 parse，此分支仅规范完整性）
      return {
        'ok': status < 400,
        'status': status,
        'headers': respHeaders,
        // url 回显请求值（一期不含重定向终值：dart:io 自动跟随不暴露
        // final URL，页面用它做缓存键不受影响，设计 §4.1）
        'url': url,
        'cookies': respCookies,
        'body': bodyText,
        if (status >= 400) 'error': 'HTTP $status',
      };
    } catch (e) {
      return {
        'ok': false,
        'status': 0,
        'headers': const <String, String>{},
        // 错误路径同形（字段缺席会让页面侧 undefined 解构炸，形态一致性
        // 优先于「无响应无 cookie」的严格语义）
        'url': url,
        'cookies': const <String>[],
        'error': e.toString(),
      };
    } finally {
      client.close(force: true);
    }
  }

  // ============ L2 存储 ============

  Future<dynamic> _storeCall(String method, Map<dynamic, dynamic> a) async {
    final ns = a['ns']?.toString() ?? '';
    switch (method) {
      case 'get':
        return WebStore.get(siteKey, ns, a['key']?.toString() ?? '');
      case 'set':
        await WebStore.set(
          siteKey,
          ns,
          a['key']?.toString() ?? '',
          a['value']?.toString() ?? '',
        );
        return {'ok': true};
      case 'remove':
        await WebStore.remove(siteKey, ns, a['key']?.toString() ?? '');
        return {'ok': true};
      case 'keys':
        return WebStore.keys(siteKey, ns);
      default:
        throw 'unknown store method: $method';
    }
  }

  // ============ info 域（fm.device/site/config/history，设计 §4.4/§4.5） ============

  /// 设备 uuid 存储槽（WebStore 全局 ns——与站点命名空间天然隔离）
  static const _devUuidSite = '__dsglobal__';
  static const _devUuidNs = 'device';
  static const _devUuidKey = 'uuid';

  /// 历史窗口/截断（设计 §六：60 天窗 + 500 条/次防巨响应）
  static const historyWindowMs = 60 * 24 * 60 * 60 * 1000;
  static const historyMax = 500;

  Future<dynamic> _infoCall(String method, Map<dynamic, dynamic> a) async {
    switch (method) {
      case 'device':
        return _deviceInfo();
      case 'site':
        return {
          'key': siteKey,
          'name': siteName.isEmpty ? siteKey : siteName,
          'homePage': homePage,
          // web 家族给 3 对齐 webhtv 语义（设计 §4.4）
          'type': 3,
          // web 源恒无 header（envelope 由页面 api 决定，桥层不注入）
          'header': const <String, dynamic>{},
        };
      case 'config':
        // driveCheck 恒 false：无网盘驱动（供页面判 pan.check 前置）
        return {
          'id': siteKey,
          'url': homePage,
          'desc': siteName.isEmpty ? siteKey : siteName,
          'driveCheck': false,
        };
      case 'history':
        return _historyList();
      default:
        throw 'unknown info method: $method';
    }
  }

  /// fm.device（设计 §4.4，隐私红线）：uuid = app 级持久随机 id（首调生成，
  /// 存 WebStore 全局 ns）——**刻意不回 AndroidId/IMEI 等硬件标识**；
  /// serial/eth/wlan 恒空。name 复用 kernel_plugin 的 deviceInfo 通道
  /// （Android 原生 manufacturer+model；device_info_plus 未引入依赖，
  /// 裁量记录见报告）
  Future<Map<String, dynamic>> _deviceInfo() async {
    var uuid = await WebStore.get(_devUuidSite, _devUuidNs, _devUuidKey);
    if (uuid == null || uuid.isEmpty) {
      uuid = _randomUuidHex();
      await WebStore.set(_devUuidSite, _devUuidNs, _devUuidKey, uuid);
    }
    return {
      'uuid': uuid,
      'name': await _deviceName(),
      'ip': await _firstLocalIp(),
      // type：TV→0 / 桌面→2 / 手机→1（DLNA 语义借位桌面，设计 §4.4）
      'type': PlatformUtils.isTv
          ? 0
          : (PlatformUtils.isDesktop ? 2 : 1),
      'serial': '',
      'eth': '',
      'wlan': '',
      'time': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    };
  }

  /// 32 位 hex 随机 id（16 字节 secure random；无硬件标识参与）
  static String _randomUuidHex() {
    final r = Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < 16; i++) {
      buf.write(r.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  static Future<String> _firstLocalIp() async {
    try {
      final ifs = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final i in ifs) {
        for (final a in i.addresses) {
          if (!a.isLoopback) return a.address;
        }
      }
    } catch (_) {}
    return '';
  }

  static Future<String> _deviceName() async {
    if (!PlatformUtils.isAndroid) return Platform.operatingSystem;
    try {
      final r = await const MethodChannel('com.dsplayer/kernel_plugin')
          .invokeMethod<Map<dynamic, dynamic>>('deviceInfo');
      final m = r?.cast<String, dynamic>();
      return '${m?['manufacturer'] ?? ''} ${m?['model'] ?? ''}'.trim();
    } catch (_) {
      return '';
    }
  }

  /// fm.history（设计 §4.5）：HistoryService 60 天内记录，time 降序、500 截断
  List<Map<String, dynamic>> _historyList() {
    if (!Get.isRegistered<HistoryService>()) return const [];
    return fmHistoryFrom(
      HistoryService.to.sortedEntries,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 历史条目 → fm.history 元素（纯函数单测直入；字段映射=设计 §4.5 表）。
  /// 输入须为 sortedEntries 形态（time 降序）
  static List<Map<String, dynamic>> fmHistoryFrom(
    List<MapEntry<String, Map<String, dynamic>>> entries, {
    required int nowMs,
  }) {
    final cutoff = nowMs - historyWindowMs;
    final out = <Map<String, dynamic>>[];
    for (final e in entries) {
      final v = e.value;
      final t = v['time'] is int ? v['time'] as int : 0;
      if (t < cutoff) continue;
      final tupleRaw = v['site'];
      final tuple = tupleRaw is Map ? SiteTuple.fromMap(tupleRaw) : null;
      out.add({
        'key': e.key,
        'vodPic': v['vodPic']?.toString() ?? '',
        'vodName': v['vodName']?.toString() ?? '',
        'vodRemarks': v['vodRemarks']?.toString() ?? '',
        'vodFlag': tuple?.sourceType ?? 't4',
        'createTime': t,
        'opening': v['headSkip'] ?? 0,
        'ending': v['tailSkip'] ?? 0,
        'position': v['position'] ?? 0,
        'duration': v['duration'] ?? 0,
        // 未存字段按 webhtv 契约形态回默认（页面自判/自取）
        'episodeUrl': '',
        'revSort': false,
        'revPlay': 1,
        'speed': 1,
        'scale': 1,
        'cid': '',
        // 增益字段（DsPlayer 特有；页面可拼 fm.vod(siteKey, vodId) 复原回放）
        'siteKey': tuple?.key ?? '',
        'episodeIndex': v['episodeIndex'] ?? 0,
        'lineIndex': v['lineIndex'] ?? 0,
      });
      if (out.length >= historyMax) break;
    }
    return out;
  }

  // ============ pan 域（网盘降级实现，设计 §4.6） ============

  /// webhtv 网盘类型枚举 + thunder/jianpian：无驱动 → 明错降级
  static const panTypes = {
    'quark',
    'aliyun',
    'baidu',
    'uc',
    'xunlei',
    'tianyi',
    '123',
    '115',
    'mobile',
    'thunder',
    'jianpian',
  };

  /// fm.pan.play 分档（纯函数单测直入）：httpDirect=转 fm.play 链路 /
  /// magnet=IDM+ 拉起 / unsupported=明错 + toast
  static String classifyPan(String type, String url) {
    final t = type.toLowerCase();
    final u = url.toLowerCase();
    if (panTypes.contains(t)) return 'unsupported';
    if (t == 'magnet' || t == 'ed2k' ||
        u.startsWith('magnet:') || u.startsWith('ed2k:')) {
      return 'magnet';
    }
    if (t == 'http' || u.startsWith('http')) return 'httpDirect';
    return 'unsupported';
  }

  Future<dynamic> _panCall(
    String method,
    Map<dynamic, dynamic> a,
    iaw.InAppWebViewController? controller,
  ) async {
    switch (method) {
      case 'check':
        // 协议级诚实降级：每项原样返回 unsupported（配合 config.driveCheck
        // =false 双保险，页面按 webhtv 协议展示「不支持」而非报错）
        final items = a['items'];
        final list = items is List ? items : const [];
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        return [
          for (final it in list)
            {
              'type': it is Map ? (it['type']?.toString() ?? '') : '',
              'url': it is Map ? (it['url']?.toString() ?? '') : '${it ?? ''}',
              'normalized_url':
                  it is Map ? (it['url']?.toString() ?? '') : '${it ?? ''}',
              'state': 'unsupported',
              'cache_hit': false,
              'checked_at': now,
              'expires_at': 0,
              'summary': 'DsPlayer 未内置网盘检测',
            },
        ];
      case 'play':
        return _panPlay(a, controller);
      default:
        throw 'unknown pan method: $method';
    }
  }

  Future<dynamic> _panPlay(
    Map<dynamic, dynamic> a,
    iaw.InAppWebViewController? controller,
  ) async {
    final type = a['type']?.toString() ?? '';
    final url = a['url']?.toString() ?? '';
    final title = a['title']?.toString() ?? '';
    if (url.isEmpty) return {'ok': false, 'error': 'empty url'};
    switch (classifyPan(type, url)) {
      case 'httpDirect':
        // 复用 fm.play 链路（openVod 电视/单集，headers 代理同款）
        return _openVodSpec(
          _normalizePlaySpec({'url': url, 'title': title, 'pic': a['pic']}),
          controller,
        );
      case 'magnet':
        // 磁力/ed2k → IDM+（ACTION_VIEW + extra_filename；未装明示）
        final ok = await IdmDownloader.download(
          url,
          const {},
          filename: IdmDownloader.buildFilename(vodName: title, url: url),
        );
        if (!ok) {
          _toast('未安装 IDM+，无法处理磁力/ed2k 链接');
          return {'ok': false, 'error': 'IDM+ not installed'};
        }
        return {'ok': true};
      default:
        // 网盘类型/thunder/jianpian：明错 + toast 一次（防页面轮询刷屏）
        if (!_panToastShown) {
          _panToastShown = true;
          _toast('暂不支持该网盘链接（DsPlayer 未内置网盘驱动）');
        }
        return {'ok': false, 'error': 'unsupported pan type'};
    }
  }

  // ============ toast（速率闸 + 窗口模式转原生，设计 §六） ============

  /// toast 速率闸参数：1s 窗 3 条（恶意源防 toast 轰炸）
  static const toastWindowMs = 1000;
  static const toastMaxPerWindow = 3;

  /// pan 不支持提示一次性标记（每桥实例一次）
  bool _panToastShown = false;

  /// 近 1s 内 toast 时间戳（速率闸状态）
  final List<int> _toastHits = [];

  /// 速率闸判定（纯函数单测直入）：true=放行（并记录），false=丢弃
  static bool toastAllowed(List<int> hits, int nowMs) {
    hits.removeWhere((t) => nowMs - t >= toastWindowMs);
    if (hits.length >= toastMaxPerWindow) return false;
    hits.add(nowMs);
    return true;
  }

  /// 统一 toast 出口：窗口模式转原生 Toast（主任务 SmartDialog 不可见）；
  /// 速率闸超限丢弃 + debugPrint；UI 层异常绝不断桥（catch 兜底）
  void _toast(String msg) {
    if (msg.isEmpty) return;
    if (!toastAllowed(_toastHits, DateTime.now().millisecondsSinceEpoch)) {
      debugPrint('[WEB] toast 速率闸丢弃: $msg');
      return;
    }
    try {
      if (windowHook != null) {
        windowHook!.winToast(msg);
      } else {
        SmartDialog.showToast(msg);
      }
    } catch (e) {
      debugPrint('[WEB] toast failed: $e');
    }
  }

  // ============ player 域（播放会话，设计 §4.2.2/§4.2.3，P1） ============

  /// state 映射（设计 §4.2.2 硬契约）：playing→3 / paused·ready→2 /
  /// buffering→6 / 无会话及其它→1。纯函数单测直入
  static int fmPlayerState({
    required bool hasSession,
    required bool playing,
    required bool paused,
    required bool buffering,
  }) {
    if (!hasSession) return 1;
    if (buffering) return 6;
    if (playing) return 3;
    if (paused) return 2;
    return 1;
  }

  /// 会话快照 → fm.stat 载荷（纯函数；时长/位置单位=秒）。字段名与 webhtv
  /// 契约逐字（设计 §4.2.2）
  static Map<String, dynamic> fmStatOf({
    required bool hasSession,
    required bool playing,
    required bool paused,
    required bool buffering,
    double speed = 1,
    num durationSec = 0,
    num positionSec = 0,
    String url = '',
    String title = '',
    String artist = '',
    String artwork = '',
  }) {
    return {
      'state': fmPlayerState(
        hasSession: hasSession,
        playing: playing,
        paused: paused,
        buffering: buffering,
      ),
      'speed': speed,
      'duration': durationSec,
      'position': positionSec,
      'url': url,
      'title': title,
      'artist': artist,
      'artwork': artwork,
    };
  }

  /// ctrl 动作白名单（未知动作明错；纯函数单测直入）
  static const ctrlActions = {
    'play',
    'pause',
    'stop',
    'prev',
    'next',
    'loop',
    'replay',
  };

  Future<dynamic> _playerCall(String method, Map<dynamic, dynamic> a) {
    switch (method) {
      case 'stat':
        return Future<Map<String, dynamic>>.value(_playerStat());
      case 'ctrl':
        return _playerCtrl(a['action']?.toString() ?? '');
      case 'preloadArtwork':
        return _preloadArtwork(a['pic']?.toString() ?? '');
      default:
        throw 'unknown player method: $method';
    }
  }

  /// fm.stat（设计 §4.2.2）：会话解析静态优先级 DetailController >
  /// 空态（Get.isRegistered 才 find，零新注册表）
  Map<String, dynamic> _playerStat() {
    final d =
        Get.isRegistered<DetailController>() ? Get.find<DetailController>() : null;
    if (d != null) {
      final k = d.player;
      final lines = d.lines;
      final li = d.lineIndex.value;
      final ei = d.episodeIndex.value;
      final epName = (li >= 0 &&
              li < lines.length &&
              ei >= 0 &&
              ei < lines[li].episodes.length)
          ? lines[li].episodes[ei].name
          : '';
      final title = [
        d.vod.vodName,
        epName,
      ].where((s) => s.isNotEmpty).join(' ');
      return fmStatOf(
        hasSession: k != null || d.resolving.value,
        playing: k?.playerStatus.value.isPlaying ?? false,
        paused: k?.playerStatus.value.isPaused ?? false,
        // 未出内核 = 解析中（buffering）；出内核后看 dataStatus
        buffering: k == null
            ? d.resolving.value
            : k.dataStatus.value == DataStatus.loading,
        speed: k?.playbackSpeed ?? 1,
        durationSec: k?.duration.value ?? 0,
        positionSec: k?.position.value ?? 0,
        url: d.currentPlayResult.value?.url ?? '',
        title: title,
        artist: '',
        artwork: d.vod.vodPic,
      );
    }
    return fmStatOf(
      hasSession: false,
      playing: false,
      paused: false,
      buffering: false,
    );
  }

  /// fm.ctrl（设计 §4.2.2）：play/pause/stop/prev/next/loop/replay；
  /// 无会话 resolve {ok:true, noop:true}（不抛）
  Future<dynamic> _playerCtrl(String action) async {
    if (!ctrlActions.contains(action)) {
      return {'ok': false, 'error': 'unknown ctrl action: $action'};
    }
    final d =
        Get.isRegistered<DetailController>() ? Get.find<DetailController>() : null;
    final k = d?.player;
    if (k != null) {
      switch (action) {
        case 'play':
          if (k.playerStatus.value.isCompleted) {
            await k.play(repeat: true);
          } else {
            await k.play();
          }
        case 'pause':
          await k.pause();
        case 'stop':
          // 停播=暂停（不做强制退场导航：页面无权销毁用户会话，裁量见报告）
          await k.pause();
        case 'prev':
          d!.playPrev();
        case 'next':
          d!.playNext();
        case 'loop':
          d!.cycleRepeatMode();
        case 'replay':
          await k.seekTo(Duration.zero);
          await k.play();
      }
      return {'ok': true};
    }
    return {'ok': true, 'noop': true};
  }

  // ---------- preloadArtwork（设计 §4.2.3：轻量预取，无 Glide 级基建） ----------

  /// 独立子目录 `.cache/web/art`（与 §14.4 data: 缓存同根）
  static const artSubdir = 'art';
  static const artMaxFiles = 64;
  static const artMaxBytes = 50 * 1024 * 1024;

  /// LRU 淘汰计划（纯函数单测直入）：files = (path,size,mtime) 全量列表，
  /// 返回按 mtime 最旧优先应删除的 path（直至文件数/字节数都进限）
  static List<String> artEvictPlan(
    List<({String path, int size, int mtime})> files, {
    int maxFiles = artMaxFiles,
    int maxBytes = artMaxBytes,
  }) {
    final sorted = [...files]..sort((a, b) => a.mtime.compareTo(b.mtime));
    var count = sorted.length;
    var bytes = sorted.fold<int>(0, (s, f) => s + f.size);
    final out = <String>[];
    for (final f in sorted) {
      if (count <= maxFiles && bytes <= maxBytes) break;
      out.add(f.path);
      count--;
      bytes -= f.size;
    }
    return out;
  }

  static Future<Directory?> _artDir() async {
    try {
      final base = await WebDataCache.dirPath();
      if (base.isEmpty) return null;
      final d = Directory('$base/$artSubdir');
      if (!d.existsSync()) d.createSync(recursive: true);
      return d;
    } catch (e) {
      debugPrint('[WEB] art dir failed: $e');
      return null;
    }
  }

  /// fm.preloadArtwork：低优先 GET 落盘（命中即短路），失败/空参静默 resolve。
  /// 返回 {ok:true} 恒不抛（页面预热语义——永不阻塞）
  Future<dynamic> _preloadArtwork(String pic) async {
    if (pic.isEmpty || !pic.startsWith('http')) return {'ok': true};
    try {
      final dir = await _artDir();
      if (dir == null) return {'ok': true};
      final file = File('${dir.path}/${_artKey(pic)}');
      if (file.existsSync()) return {'ok': true, 'hit': true};
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await client.openUrl('GET', Uri.parse(pic)).timeout(
              const Duration(seconds: 10),
            );
        final resp = await req.close().timeout(const Duration(seconds: 15));
        if (resp.statusCode != 200) return {'ok': true};
        final bytes = await resp.fold<List<int>>(
          <int>[],
          (acc, c) => acc..addAll(c),
        );
        if (bytes.isEmpty) return {'ok': true};
        file.writeAsBytesSync(bytes, flush: false);
        _pruneArt(dir);
        return {'ok': true};
      } finally {
        client.close(force: true);
      }
    } catch (e) {
      debugPrint('[WEB] preloadArtwork failed: $e');
      return {'ok': true};
    }
  }

  /// 缓存键：sha1(url)（稳定、无路径注入面）
  static String _artKey(String pic) => sha1.convert(utf8.encode(pic)).toString();

  static void _pruneArt(Directory dir) {
    try {
      final files = <({String path, int size, int mtime})>[];
      for (final e in dir.listSync()) {
        if (e is! File) continue;
        files.add((
          path: e.path,
          size: e.statSync().size,
          mtime: e.statSync().modified.millisecondsSinceEpoch,
        ));
      }
      for (final p in artEvictPlan(files)) {
        try {
          File(p).deleteSync();
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[WEB] art prune failed: $e');
    }
  }

  // ============ ext 域（扩展生态，设计 §4.9，P2） ============

  /// fm.ext（设计 §4.9）：info/log/toast。DsPlayer 无 Registry 三层扩展
  /// 系统——info 如实反映单层 booster 状态（`*.web.json` 的 ext 非空）
  Future<dynamic> _extCall(String method, Map<dynamic, dynamic> a) async {
    switch (method) {
      case 'info':
        final hasExt = siteExt.trim().isNotEmpty;
        return {
          'siteKey': siteKey,
          'siteName': siteName.isEmpty ? siteKey : siteName,
          'homePage': homePage,
          'enabled': hasExt,
          'matched': hasExt,
          'ready': true,
        };
      case 'log':
        final msg = a['message']?.toString() ?? a['msg']?.toString() ?? '';
        final data = a['data'];
        debugPrint('[Web/ext] $msg${data == null ? '' : ' $data'}');
        return {'ok': true};
      case 'toast':
        _toast(a['message']?.toString() ?? a['msg']?.toString() ?? '');
        return {'ok': true};
      default:
        throw 'unknown ext method: $method';
    }
  }

  // ============ L3 导航 / L4/L5 能力 ============

  Future<dynamic> _navCall(
    String method,
    Map<dynamic, dynamic> a,
    iaw.InAppWebViewController? controller,
  ) async {
    switch (method) {
      case 'tab':
        final name = a['name']?.toString() ?? '';
        // 路由类节流（设计 §六）：防恶意页 tab 轰炸（切换/弹层叠加）
        if (_throttleRoute('nav:tab:$name')) {
          return {'ok': true, 'throttled': true};
        }
        final shell = ShellController.to;
        // 全部经 switchToId（2026-10-20）：点播/电视/书架等可关后裸下标会
        // 落到相邻页；home 目标在首页关闭时退化为点播（页面恒挂载，恒可达）
        final id = switch (name) {
          'home' => shell.showHomeTab.value ? 'nav.home' : 'nav.vod',
          'vod' => 'nav.vod',
          'live' => 'nav.live',
          'search' => 'nav.search',
          'shelf' => 'nav.shelf',
          'profile' => 'nav.profile',
          _ => throw 'unknown tab: ${a['name']}',
        };
        if (!shell.switchToId(id)) {
          // 该 tab 已被用户关闭（如搜索/书架常驻关）→ 明确回执而非静默
          return {'ok': false, 'reason': 'tab disabled: $name'};
        }
        return {'ok': true};
      case 'openVod':
        // fm.openVod() = ds.tab('vod')（设计 §4.3）
        if (_throttleRoute('nav:openVod')) return {'ok': true, 'throttled': true};
        ShellController.to.switchToId('nav.vod');
        return {'ok': true};
      case 'openLive':
        if (_throttleRoute('nav:openLive')) return {'ok': true, 'throttled': true};
        ShellController.to.switchToId('nav.live');
        return {'ok': true};
      case 'openKeep':
        // fm.openKeep() → 收藏列表（设计 §4.3）
        if (_throttleRoute('nav:openKeep')) return {'ok': true, 'throttled': true};
        unawaited(Get.toNamed(Routes.favorite, preventDuplicates: false) as Future);
        return {'ok': true};
      case 'openSetting':
        if (_throttleRoute('nav:openSetting')) return {'ok': true, 'throttled': true};
        unawaited(Get.toNamed(Routes.settings, preventDuplicates: false) as Future);
        return {'ok': true};
      case 'reload':
        return _navReload(controller);
      case 'back':
        if (controller != null) {
          if (await controller.canGoBack()) {
            await controller.goBack();
          } else if (Get.currentRoute != '/') {
            Get.back<void>();
          }
        } else {
          // 原生窗口：历史回退/关窗由原生侧判定（canGoBack 原生自查）
          windowHook?.winGoBack();
        }
        return {'ok': true};
      case 'search':
        final kw = a['keyword']?.toString() ?? a['kw']?.toString() ?? '';
        if (kw.isNotEmpty) {
          Get.toNamed(Routes.search, arguments: kw, preventDuplicates: false);
        }
        return {'ok': true};
      case 'external':
        final url = a['url']?.toString() ?? '';
        if (url.startsWith('http')) {
          // 2026-10-12 起内嵌打开（全平台同栈，PC 不再外链浏览器）——
          // AppWebviewPage 有完整历史返回/错误页闭环
          unawaited(Get.toNamed(
            Routes.actionWebview,
            arguments: WebviewPageArgs(url: url, title: '网页'),
          ) as Future);
        }
        return {'ok': true};
      case 'toast':
        final msg = a['message']?.toString() ?? a['msg']?.toString() ?? '';
        // 速率闸 + 窗口模式转原生（_toast 统一出口）
        _toast(msg);
        return {'ok': true};
      case 'clipboardGet':
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        return data?.text ?? '';
      case 'clipboardSet':
        await Clipboard.setData(
          ClipboardData(text: a['text']?.toString() ?? ''),
        );
        return {'ok': true};
      case 'setTitle':
        onTitle?.call(a['title']?.toString() ?? '');
        return {'ok': true};
      case 'fullscreen':
        onFullscreen?.call(a['value'] == true);
        return {'ok': true};
      case 'getViewport':
        // fm.ui.getViewport（设计 §4.7）：ENV 快照直读
        return _viewportSnapshot();
      case 'restoreChrome':
      case 'setToolbar':
        // WebPane 恒 edge-to-edge，无 chrome 形态可切——no-op resolve
        //（与 setChrome 同理由；接受调用防页面 catch）
        return {'ok': true, 'noop': true};
      default:
        throw 'unknown nav/ui method: $method';
    }
  }

  /// 重载（设计 §4.3）：当前 URL 剥旧 `_fm_reload` → 拼 epoch 秒 → loadUrl。
  /// 原生窗口无 loadUrl 通道，经 hook 在页面侧做同款 URL 重写导航
  Future<dynamic> _navReload(iaw.InAppWebViewController? controller) async {
    if (_throttleRoute('nav:reload')) return {'ok': true, 'throttled': true};
    if (controller == null) {
      windowHook?.winReload();
      return {'ok': true};
    }
    final cur = (await controller.getUrl())?.toString() ?? '';
    if (cur.isEmpty) return {'ok': false, 'error': 'no url'};
    final next = reloadUrl(
      cur,
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    await controller.loadUrl(urlRequest: iaw.URLRequest(url: iaw.WebUri(next)));
    return {'ok': true, 'url': next};
  }

  /// `_fm_reload` URL 重写（纯函数单测直入）：保留原 query，覆盖重载戳
  static String reloadUrl(String url, int stamp) {
    if (url.isEmpty) return url;
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final q = Map<String, String>.from(uri.queryParameters);
    q['_fm_reload'] = '$stamp';
    return uri.replace(queryParameters: q).toString();
  }

  /// ui.getViewport 载荷（设计 §4.7）：ENV 快照 + keyboardBottom（无快照恒 0）
  Map<String, dynamic> _viewportSnapshot() {
    final env = envProvider?.call() ?? const <String, dynamic>{};
    final vp = env['viewport'] is Map ? env['viewport'] as Map : const {};
    final si = env['safeInsets'] is Map ? env['safeInsets'] as Map : const {};
    num n(dynamic v) => v is num ? v : 0;
    final top = n(si['top']);
    final bottom = n(si['bottom']);
    return {
      'width': n(vp['width']),
      'height': n(vp['height']),
      'safeInsets': {
        'top': top,
        'bottom': bottom,
        'left': n(si['left']),
        'right': n(si['right']),
      },
      'gestureLeft': 0,
      'gestureRight': 0,
      'statusBarHeight': top,
      'navigationBarHeight': bottom,
      'keyboardBottom': n(env['keyboardBottom']),
      'chromeMode': 'edge',
    };
  }

  // ============ L3 播放链（openVod/play/vodInline） ============

  /// fm.play(uri, title, opt{pic,wallPic,headers,format}) → 统一 spec。
  /// ds.play(spec{url,title,pic,headers,format}) 直传。wallPic 无对应
  /// 概念忽略（Web 源设计 §14.2）
  static Map<dynamic, dynamic> _normalizePlaySpec(Map<dynamic, dynamic> a) {
    final opt = a['opt'] is Map ? (a['opt'] as Map) : a;
    return {
      'url': a['url']?.toString() ?? '',
      'title': a['title']?.toString() ?? '播放',
      'vod_pic': opt['pic']?.toString() ?? '',
      'headers': opt['headers'],
      'format': opt['format'],
    };
  }

  /// spec → (playFrom, playUrl) 四形态组装（纯函数单测直入）：
  /// - `lines: [{name,episodes:[…]}]` 多线路（页面增强器）：vod_play_from
  ///   `$$$` + 二维拍平（CMS 黑白双源类一键全量推送形态）
  /// - `episodes: […]`：拍平 + 哨兵注册（resolve:true 经 regEp 换 token）
  /// - `url` 单集直链（fm.play(uri,title) / pan.play(http 直链)）——2026-10-14
  ///   根修：此前该键无人消费，fm.play 直链必抛「无播放数据」
  /// - `vod_play_url` 串：原样透传（哨兵须经 episodes 形态注册才能回查）
  static ({String playFrom, String playUrl}) buildSpecPlayUrl(
    Map<dynamic, dynamic> spec,
    String Function(Map<dynamic, dynamic> ep) regEp,
  ) {
    final lines = spec['lines'];
    final episodes = spec['episodes'];
    var playFrom = spec['vod_play_from']?.toString() ?? '默认线路';
    String playUrl;
    if (lines is List && lines.isNotEmpty) {
      final buf = <String>[];
      final names = <String>[];
      for (final raw in lines) {
        if (raw is! Map) continue;
        final eps = raw['episodes'];
        if (eps is! List || eps.isEmpty) continue;
        final flat = flattenWebEpisodes(eps, regEp);
        if (flat.isEmpty) continue;
        buf.add(webEpisodesToPlayUrl(flat));
        // 线路名同清洗 $（vod_play_from 的 $$$ 分隔符冲突）
        final name = cleanWebEpToken(raw['name']?.toString() ?? '').trim();
        names.add(name.isEmpty ? '线路${names.length + 1}' : name);
      }
      if (buf.isEmpty) throw '无有效线路';
      playUrl = buf.join(r'$$$');
      playFrom = names.join(r'$$$');
    } else if (episodes is List && episodes.isNotEmpty) {
      final flat = flattenWebEpisodes(episodes, regEp);
      if (flat.isEmpty) throw '无有效剧集';
      playUrl = webEpisodesToPlayUrl(flat);
    } else if ((spec['url']?.toString() ?? '').isNotEmpty) {
      final name = cleanWebEpToken(spec['title']?.toString() ?? '').trim();
      playUrl = '${name.isEmpty ? '播放' : name}\$${spec['url']}';
    } else {
      playUrl = spec['vod_play_url']?.toString() ?? '';
      if (playUrl.isEmpty) throw '无播放数据（vod_play_url/episodes/url 均空）';
    }
    return (playFrom: playFrom, playUrl: playUrl);
  }

  /// openVod/vodInline/play 统一入口：spec → T4Vod → 详情页。
  /// 四形态 playUrl 组装抽 [buildSpecPlayUrl]（纯函数单测直入）
  Future<dynamic> _openVodSpec(
    Map<dynamic, dynamic> spec,
    iaw.InAppWebViewController? controller,
  ) async {
    /// 哨兵注册统一入口：WebView 形态按 controller 键控；原生窗口走
    /// hook（远端 resolver——回查经窗口桥 evalJs 在窗口页面执行）
    String regEp(Map<dynamic, dynamic> ep) => controller != null
        ? WebResolveRegistry.register(controller, ep)
        : windowHook!.registerEp(ep);
    final built = buildSpecPlayUrl(spec, (ep) {
      final sentinel = regEp(ep);
      debugPrint('[WEB] sentinel registered: ${ep['name']}');
      return sentinel;
    });
    final playFrom = built.playFrom;
    // headers 一律经 /webResource 代理注入（Web 源设计 Web 批次）：带 headers
    // 的直链统一包代理，零播放器 per-play headers 依赖——与标杆 gwUrl
    // 行为一致。哨兵/网关 URL/本地路径原样跳过
    final playUrl = proxyHeaderedUrls(built.playUrl, spec['headers']);

    final vod = T4Vod(
      vodId:
          spec['vod_id']?.toString() ??
          'web_${DateTime.now().millisecondsSinceEpoch}',
      vodName:
          spec['vod_name']?.toString() ?? spec['title']?.toString() ?? 'Web 播放',
      vodPic: spec['vod_pic']?.toString() ?? spec['pic']?.toString() ?? '',
      vodRemarks: spec['vod_remarks']?.toString() ?? '',
      // CMS 元信息（提取本页播放，2026-10-11 用户需求：简介/演员/地区等
      // 通用详情字段尽量带上——详情页About区/搜索副行直接可读）
      content: spec['vod_content']?.toString() ?? '',
      year: spec['vod_year']?.toString() ?? '',
      area: spec['vod_area']?.toString() ?? '',
      actor: spec['vod_actor']?.toString() ?? '',
      director: spec['vod_director']?.toString() ?? '',
      vodClass: spec['vod_class']?.toString() ?? '',
      score: spec['vod_score']?.toString() ?? '',
      playFrom: playFrom,
      playUrl: playUrl,
    );
    WebVodRegistry.put(siteKey, vod);

    final sig = '${vod.vodId}|$playUrl'.hashCode.toString();
    if (_throttleRoute(sig)) {
      debugPrint('[WEB] openVod throttled: ${vod.vodName}');
      return {'ok': true, 'throttled': true};
    }

    // mark（fm 兼容）→ initialEpisode：点开自动选中该集名
    _routeToDetail(
      siteKey: siteKey,
      vod: vod,
      initialEpisode: spec['mark']?.toString(),
    );
    return {'ok': true};
  }

  /// 详情路由统一出口（fm.play/openVod/fm.vod 三条入口共用——栈顶已在
  /// 详情页时 offNamed 替换，防同名 /detail 叠栈双 controller 卡死）
  void _routeToDetail({
    required String siteKey,
    required T4Vod vod,
    String? initialEpisode,
  }) {
    final args = DetailArgs(
      siteKey: siteKey,
      vod: vod,
      initialEpisode: initialEpisode,
    );
    if (Get.currentRoute == Routes.detail) {
      Get.offNamed(Routes.detail, arguments: args, preventDuplicates: false);
    } else {
      Get.toNamed(Routes.detail, arguments: args);
    }
  }

  /// fm.vod(siteKey, vodId, title, pic, opt)（设计 §4.2.1）：siteKey 精确
  /// key 命中（未命中按名称）→ 占位 T4Vod → 进原生 T4 详情链路（DetailController
  /// 按 vodId 现拉全量）。未命中返回明错（不静默）
  Future<dynamic> _fmVodCall(Map<dynamic, dynamic> a) async {
    final key = a['siteKey']?.toString() ?? '';
    final vodId = a['vodId']?.toString() ?? '';
    if (key.isEmpty || vodId.isEmpty) {
      return {'ok': false, 'error': 'missing siteKey/vodId'};
    }
    if (_throttleRoute('fmvod:$key:$vodId')) {
      return {'ok': true, 'throttled': true};
    }
    final sites = Get.isRegistered<SiteController>()
        ? SiteController.to.sites
        : const <T4Site>[];
    var target = sites.firstWhereOrNull((s) => s.key == key);
    target ??= sites.firstWhereOrNull((s) => s.name == key);
    if (target == null) return {'ok': false, 'error': 'unknown site: $key'};
    final vod = T4Vod(
      vodId: vodId,
      vodName: a['title']?.toString() ?? '',
      vodPic: a['pic']?.toString() ?? '',
    );
    _routeToDetail(siteKey: target.key, vod: vod);
    return {'ok': true};
  }

  /// vod_play_url 串里对「带 headers 的直链」统一包 /webResource 代理
  ///（public static：单测直入）。仅处理 http(s) 裸链。
  static String proxyHeaderedUrls(String playUrl, dynamic headers) {
    final h = _stringMap(headers);
    if (h == null || h.isEmpty) return playUrl;
    return playUrl
        .split('#')
        .map((ep) {
          final i = ep.indexOf(r'$');
          if (i < 0) return ep;
          final url = ep.substring(i + 1);
          if (url.startsWith('http') &&
              !url.contains('/webResource') &&
              !url.contains('/mediaProxy') &&
              !url.contains('127.0.0.1')) {
            return '${ep.substring(0, i + 1)}${resUrl(url, headers: h, fmShape: true)}';
          }
          return ep;
        })
        .join('#');
  }

  // ============ sys ============

  Future<dynamic> _sysCall(
    String method,
    Map<dynamic, dynamic> a,
    iaw.InAppWebViewController? controller,
  ) async {
    switch (method) {
      case 'log':
        debugPrint('[Web/page] ${a['message'] ?? a['msg'] ?? ''}');
        return {'ok': true};
      default:
        throw 'unknown sys method: $method';
    }
  }

  // ============ L1 res（同步，JS 侧本地拼 URL，env 内联网关端口） ============

  /// 资源代理 URL。`/webResource` 形态（fm.res 兼容）或 `/mediaProxy`（ds
  /// 规范）——两路径同后端（T2 网关别名）。fm.res 的探测语义由标杆 gwUrl
  /// 的 `indexOf('/webResource')` 驱动，fm 形态必须走 webResource 路径。
  /// public static：Dart 侧（resolver 返回头包装）与 ds.js 同构复用。
  static String resUrl(
    String url, {
    Map<String, String>? headers,
    bool fmShape = false,
  }) {
    final port = LocalGatewayPort.value;
    if (port == null || url.isEmpty) return url;
    final path = fmShape ? 'webResource' : 'mediaProxy';
    final h = headers == null || headers.isEmpty
        ? ''
        : '&headers=${Uri.encodeComponent(jsonEncode(headers))}';
    // 网关能力令牌（2026-10-21）：Web 源页面在页面上下文直接请求这些端点，
    // 请求会带源站 Origin，必须靠令牌表明「我是应用内页面」才不被跨源防护
    // 拒绝。见 LocalGatewayPort.gatewayToken 说明。
    final tok = LocalGatewayPort.gatewayToken;
    final t = tok == null ? '' : '&_gwTok=$tok';
    return 'http://127.0.0.1:$port/$path'
        '?url=${Uri.encodeComponent(url)}$h$t';
  }

  // ============ Dart → JS 事件派发 ============

  /// 事件派发：dstheme / dsviewport / dsforeground / dsbackground /
  /// dsfullscreen。JS 侧 __dsDispatch 合并进 ds.env 增量并通知页面监听者
  Future<void> emitEvent(
    iaw.InAppWebViewController controller,
    String name,
    Object payload,
  ) async {
    try {
      await controller.evaluateJavascript(
        source: '__dsDispatch(${jsonEncode(name)}, ${jsonEncode(payload)})',
      );
    } catch (e) {
      debugPrint('[WEB] emitEvent $name failed: $e');
    }
  }

  /// env 快照（attach 内联与事件 payload 同构的基础字段）
  static Map<String, dynamic> baseEnv({bool fullscreen = false}) {
    return {
      'version': Constants.appVersion,
      'platform': PlatformUtils.isAndroid ? 'android' : 'windows',
      'isTv': PlatformUtils.isTv,
      'isDesktop': PlatformUtils.isDesktop,
      'fullscreen': fullscreen,
    };
  }
}
