import 'dart:async';
import 'dart:convert' show base64, jsonEncode;

import 'package:flutter/foundation.dart' show compute, debugPrint;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter/widgets.dart' show Navigator;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

import 'package:ds_player/http/basic_auth_url.dart' show ConfigAuthStore;
import 'package:ds_player/http/init.dart' show T4Request;
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:ds_player/services/jar_plugin/jar_action_crash_marker.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/py_plugin/py_result_cache.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show toIntOrNull;
import 'package:ds_player/utils/json_utils.dart';

/// 大响应 isolate 解析（与 PySpiderClient 同口径：>256KB 走 compute）
Map<String, dynamic>? _decodeMap(String raw) => JsonUtils.parseMap(raw);

/// jar 蜘蛛 ext 是否需要先取内容再传（纯函数，契约测试覆盖）。
///
/// FongMi 语义（Site.fetchExt + UrlUtil.convert）：ext 是 http(s)
/// 地址时先把内容取回来、把文本传给 spider.init；本地包 ext 是
/// file:// 地址时经本地服务器转 http 同样取文本。XBPQ 这类蜘蛛
/// 的 init 只认两种 ext：http 开头自己取、或直接是规则 JSON
/// 文本——把 file:// 路径原样传过去会被当文本解析、必然失败
/// （VOX 包 XBPQ 首页空白实锤，2026-12-10）。
/// 返回 'fetch' = 先取内容（http/file 都走 T4Request.get，
/// file:// 在其内读盘短路）；'raw' = 原样传（JSON 文本、空、
/// 业务串不动）。
String jarExtFetchKind(String ext) {
  final e = ext.trim();
  if (e.startsWith('http://') || e.startsWith('https://')) return 'fetch';
  if (e.startsWith('file://')) return 'fetch';
  return 'raw';
}

/// 蜘蛛 finish 时是否退回列表页（纯函数，契约测试覆盖）：
/// 只在详情页（Routes.detail = '/detail'）时退——蜘蛛 finish
/// 的意图是关详情页；在其他页面收到（不应发生）不误退。
bool shouldPopDetailOnSpiderFinish(String? currentRoute) =>
    currentRoute == '/detail';

/// 蜘蛛 finish 事件流（2.2.57）：点卡入口（openVod）在跳详情
/// 前先发 detailContent 并短暂等这个事件——Config 类蜘蛛
/// 1~2ms 内就 finish，事件先到就不跳页，省掉详情页滑入又
/// 滑出的「卡片移动」感（xu 2026-12-10 真机反馈）。
final StreamController<void> _spiderFinishEvents =
    StreamController<void>.broadcast();

/// 蜘蛛 finish 事件（广播，无监听时丢弃）。
Stream<void> get spiderFinishEvents => _spiderFinishEvents.stream;

/// jar 蜘蛛代理播放地址改写（纯函数，契约测试覆盖）。
///
/// 蜘蛛经本地代理供流有两种地址形态，播放器都直连不了：
/// 1. `proxy://do=...&...`（FongMi SiteApi 语义的占位 scheme）；
/// 2. catvod `Spider.proxyUrl()` 拼的 `http://127.0.0.1:<port>/proxy?`
///    `do=jar&siteKey=...`——port 取宿主 Proxy.getPort()，宿主没
///    Proxy.set 时恒 -1（哔哩 jar 源播放失败实锤，2026-12-10），
///    写死 9978 的蜘蛛在网关顺延端口时同样连不上。
/// 两者统一改写为网关代理基址 [base]（`http://127.0.0.1:<实际端口>`
/// `/api/<key>/`），query 原样保留（do/siteKey 与蜘蛛参数全透传，
/// 网关路径段 siteKey 优先、query siteKey 不覆盖）。
/// [format] 声明 dash/hls 时路径补容器后缀段（x.mpd/x.m3u8）：
/// 内核选核（DASH→Exo）与格式提示都认路径后缀，proxy 清单地址
/// 本身无后缀必误判。非代理形态（直链等）原样返回。
///
/// 2.2.56 补两种形态（VOX 包设置卡图片全灭实锤，2026-12-10）：
/// 3. 空主机 `http://:9978/proxy?do=...`——蜘蛛用
///    Proxy.getUrl(false) 拼地址，宿主 Util.getIp() 取不到局域网
///    IP 时主机段为空，图片/播放全连不上；
/// 4. 局域网 IP 主机但端口 = 网关实际端口（[gatewayPort]）——
///    蜘蛛拿到的就是网关地址，改写回 loopback 基址更稳（网关
///    绑 anyIPv4 本可达，但 IP 可能是蜘蛛缓存的旧值）。
///    端口不符的外部 /proxy 地址不动（可能是真远程代理）。
String rewriteJarProxyUrl(
  String url,
  String base, {
  String format = '',
  int? gatewayPort,
}) {
  String? query;
  if (url.startsWith('proxy://')) {
    query = url.substring('proxy://'.length);
  } else {
    // 端口 -1 的 URL 过不了 Uri 解析（Invalid port），先按字符串形态
    // 认 loopback /proxy，再走 Uri 正规路（写死 9978/顺延端口形态）。
    final manual = RegExp(
            r'^https?://(?:127\.0\.0\.1|localhost)(?::[^/?#]*)?/proxy(?:\?([^#]*))?(?:#.*)?$')
        .firstMatch(url);
    // 空主机形态：http://:9978/proxy?do=...（getUrl(false) 取不到 IP）
    final emptyHost = manual == null
        ? RegExp(r'^https?://(?::\d+)?/proxy(?:\?([^#]*))?(?:#.*)?$')
            .firstMatch(url)
        : null;
    if (manual != null) {
      query = manual.group(1) ?? '';
    } else if (emptyHost != null) {
      query = emptyHost.group(1) ?? '';
    } else {
      final uri = Uri.tryParse(url);
      if (uri == null) return url;
      final loopback = uri.host == '127.0.0.1' || uri.host == 'localhost';
      final gatewayHost = gatewayPort != null && uri.port == gatewayPort;
      if ((!loopback && !gatewayHost) || uri.path != '/proxy') return url;
      query = uri.query;
    }
  }
  final f = format.toLowerCase();
  final seg = f.contains('dash') || f.contains('mpd')
      ? 'x.mpd'
      : (f.contains('hls') || f.contains('m3u8') || f.contains('mpegurl'))
          ? 'x.m3u8'
          : '';
  return '$base$seg${query.isEmpty ? '' : '?$query'}';
}

/// 播放地址形态摘要（追踪用）：只记 scheme/host/port/path 与 query
/// 键名，参数值不落盘（可能带签名/token）；[rewritten] 标是否改写。
String playUrlShape(String url, String format, bool rewritten) {
  final uri = Uri.tryParse(url);
  if (uri == null) {
    // 端口 -1 等畸形 URL 过不了 Uri 解析：按字符串摘 query 键名，
    // 形态仍可辨（host/port 原样摘出，正是取证要看的）。
    final qIdx = url.indexOf('?');
    final head = qIdx < 0 ? url : url.substring(0, qIdx);
    final keys = qIdx < 0
        ? const <String>[]
        : url
            .substring(qIdx + 1)
            .split('#')
            .first
            .split('&')
            .map((kv) => kv.split('=').first)
            .where((k) => k.isNotEmpty)
            .toList();
    return 'unparsable head=$head qkeys=${keys.join(',')} '
        'format=$format rewritten=$rewritten';
  }
  List<String> keys;
  try {
    keys = uri.queryParameters.keys.toList();
  } on FormatException {
    keys = const ['<bad-query>'];
  }
  return 'scheme=${uri.scheme} host=${uri.host} port=${uri.port} '
      'path=${uri.path} qkeys=${keys.join(',')} format=$format '
      'rewritten=$rewritten';
}

/// jar 源调用失败（桥侧 JAR_FAILED 透传的类名+消息原样保留，诊断用；
/// 调用方按「异常 = 失败、null = 空数据」区分，不吞成空列表）
class JarSpiderException implements Exception {
  final String message;
  const JarSpiderException(this.message);
  @override
  String toString() => 'JarSpiderException: $message';
}

/// 是否蜘蛛内部抛错（桥透传的 Java 异常类名打头，如
/// `NullPointerException: ...`）。动作入口据此决定不弹
/// 「动作执行失败」：蜘蛛常在抛错前已把自己的框/提示发出来
/// （闪电 4K「切换域名」实锤：action 1~2ms 内空指针，但选
/// 域名框照常出现、切换照常生效），再弹一条英文异常只会误导。
/// FongMi 同口径：ACTION 抛错不弹 toast（handleError 只给
/// RESULT 弹，通用异常 getError 返回 null）。咱们自己的装载
/// 失败文案（中文）不命中本判定，照常提示。追踪里 call-throw
/// 与 throw-stack 行保留，定罪证据不丢。
bool isSpiderInternalThrow(Object e) {
  if (e is! JarSpiderException) return false;
  return RegExp(r'^[A-Z][A-Za-z0-9_$]*(Exception|Error):')
      .hasMatch(e.message);
}

/// jar 源客户端：与 T4Client/PySpiderClient/QjsSpiderClient 六方法同构
/// （对外返回同构结构，调用点无感）。实际执行在主进程 DexClassLoader
/// 加载的 jar 爬虫里，经 MethodChannel `com.dsplayer/jar_spider`
///（J1 JarSpiderBridge）调用；spider 调用是同步阻塞网络，桥侧已切
/// 后台线程池，Dart 侧只做档位限时与结果解析。
///
/// 超时与缓存（复用 py 通道口径）：方法级超时走 LocalSourceLimits 档位表
/// （读 15s / play 20s / action·proxy 60s，性能档）；首次调用的 jar
/// 装载（下载/拷贝 + DexClassLoader + spider 实例化 + init）走
/// coldStartLimit（性能档 45s）；home 5min / category 60s 结果缓存
/// 复用 PyResultCache（按 site.key 隔离，与 py 源同库；空结果不进缓存）。
class JarSpiderClient {
  JarSpiderClient(this.site) {
    _registerSpiderFinishHandler();
  }
  final T4Site site;

  static const _channel = MethodChannel('com.dsplayer/jar_spider');
  static const _bigResp = 256 * 1024;

  /// 蜘蛛 finish 拦截的 Dart 侧落点（2.2.55）：vox 类配置蜘蛛
  /// （撒旦包 csp_Config 实锤）在 detailContent 一进来就往主线程
  /// post 一个 finish() 关闭当前 Activity——多 Activity 宿主
  /// （FongMi）里这只是关掉详情页、随后蜘蛛在列表页上弹自己的
  /// 配置框；CMplayer 是单 FlutterActivity，finish 即退应用。
  /// 原生侧 MainActivity.finish 已识别蜘蛛栈并拦截 finish，
  /// 经本通道通知 Dart：当前在详情页时退回列表页（等价多
  /// Activity 宿主关详情页），蜘蛛随后弹的原生配置框照常显示。
  static const _finishChannel = MethodChannel('com.dsplayer/spider_finish');
  static bool _finishHandlerRegistered = false;

  static void _registerSpiderFinishHandler() {
    if (_finishHandlerRegistered) return;
    _finishHandlerRegistered = true;
    _finishChannel.setMethodCallHandler((call) async {
      if (call.method != 'spiderFinish') return;
      DetailTrace.line(
        'spider-finish',
        'route=${Get.currentRoute} '
        'pop=${shouldPopDetailOnSpiderFinish(Get.currentRoute)}',
      );
      // 2.2.57：先广播事件——点卡入口 openVod 跳页前短暂等它，
      // 事件先到就不跳页（省掉滑入滑出）；已在详情页时走下面的
      // 瞬时退页兜底（冷 jar 首点、预取触发等入口没等到的情形）。
      _spiderFinishEvents.add(null);
      if (shouldPopDetailOnSpiderFinish(Get.currentRoute)) {
        _popDetailInstantly();
        // 2.2.56：蜘蛛关页后还要等约 1.5 秒才弹自己的框（其
        // doDetailContent 内置 sleep），这段时间页面毫无反应、
        // 像卡死（xu 2026-12-10 真机反馈「停顿时间太长」）。
        // 退页后立刻给个「正在打开」加载提示，蜘蛛的原生框
        // 弹出后盖在它上面；2.5 秒后自动收（框没来也不留死
        // 提示）。只在真退页时提示，不误报其他 finish。
        SmartDialog.showLoading(msg: '正在打开…');
        Future.delayed(const Duration(milliseconds: 2500), () {
          SmartDialog.dismiss(status: SmartStatus.loading);
        });
      }
    });
  }

  /// 瞬时退详情页（2.2.57）：removeRoute 直接摘掉路由、无滑出
  /// 动画——Get.back 的反向滑动正是 xu 说的「卡片移动了一下」
  /// 的一半来源。拿不到路由/上下文时回落 Get.back。
  static void _popDetailInstantly() {
    final route = Get.routing.route;
    final ctx = Get.context;
    if (route != null && ctx != null) {
      Navigator.of(ctx).removeRoute(route);
    } else {
      Get.back();
    }
  }

  /// 网关实际端口同步给桥侧 catvod Proxy（LocalGateway 绑定成功/停止
  /// 时调用）：蜘蛛 proxyUrl() 据此拼 `http://127.0.0.1:<port>/proxy`。
  /// 未同步时 Proxy.port 恒 -1，哔哩类 jar 源播放地址必坏
  /// （2026-12-10 代码实锤：Proxy.set 全仓零调用）。桥未注册
  /// （桌面/测试环境）静默忽略——网关启动不依赖 jar 桥。
  static Future<void> setProxyPort(int port) async {
    try {
      await _channel.invokeMethod('setProxyPort', {'port': port});
    } catch (_) {}
  }

  /// 配置认证记账推给桥侧 catvod OkHttp（2.2.69）：蜘蛛/jar 下载
  /// 请求配置域名下的干净地址时自动补 Basic 头（坚果云 WebDAV
  /// 直链接口的网盘蜘蛛取下载链接靠它）。桥未注册静默忽略。
  static Future<void> setConfigAuth() async {
    ConfigAuthStore.addListener(setConfigAuth);
    try {
      await _channel.invokeMethod('setConfigAuth',
          {'host': ConfigAuthStore.host, 'header': ConfigAuthStore.header});
    } catch (_) {}
  }

  /// 已预热（loadJar 成功）的源 key；jar 内容变化时桥侧 parseJar 按
  /// md5/长度/修改时间逐出重载，Dart 侧无需跟版本号。失败不记入，
  /// 下次调用重试。
  static final _loaded = <String>{};

  /// 在途装载（按源 key 合流，跨 client 实例共享；与 Drpy3SpiderClient
  /// 的 _loading 同款竞态防护——首页并行 + 切源并发时不重复 loadJar）
  static final _warming = <String, Future<void>>{};

  /// 源失效（下拉刷新/源内容变化）：清预热标记 + 结果缓存；桥侧
  /// DexClassLoader 缓存不清（多源共享，逐出由 bridge 的 clear 管）
  static void invalidate(String key) {
    _loaded.remove(key);
    _warming.remove(key);
    PyResultCache.invalidate(key);
  }

  /// 首次调用装载 jar（远程 url;md5;hash 下载 / 本地拷贝 / assets），
  /// 后续调用直接走桥侧缓存的 spider 实例。jar 未配置 = 明确失败，
  /// 不进调用。
  Future<void> _ensureLoaded() {
    if (_loaded.contains(site.key)) return Future.value();
    final existing = _warming[site.key];
    if (existing != null) return existing;
    final fut = _loadJar().whenComplete(() {
      _warming.remove(site.key);
    });
    _warming[site.key] = fut;
    return fut;
  }

  /// ext 取内容缓存（2.2.56）：key = 源 key + ext 原串；只缓存
  /// 成功取到的文本，取失败不缓存、下次调用重试（用户补齐文件
  /// 后刷新即恢复，与 jar 装载失败同口径）。
  static final Map<String, String> _extTextCache = {};

  /// 传给桥的 ext：地址形态（http/file）先取内容传文本，其余
  /// 原样（见 [jarExtFetchKind]）。取失败回落原串——蜘蛛侧
  /// 报错可见，不静默吞。
  Future<String> _resolvedExt() async {
    final raw = site.ext;
    if (jarExtFetchKind(raw) != 'fetch') return raw;
    final ck = '${site.key}\n$raw';
    final hit = _extTextCache[ck];
    if (hit != null) return hit;
    try {
      final data = await T4Request.get(raw.trim());
      final text = data == null
          ? ''
          : data is String
              ? data
              : jsonEncode(data);
      if (text.isEmpty) return raw;
      _extTextCache[ck] = text;
      DetailTrace.line(
          'ext-fetch', 'site=${site.name} len=${text.length}');
      return text;
    } catch (_) {
      return raw;
    }
  }

  Future<void> _loadJar() async {
    if (site.jar.isEmpty) {
      throw const JarSpiderException('该源未配置 jar');
    }
    try {
      await LocalSourceLimits.run(
        _channel.invokeMethod('loadJar', {'jar': site.jar, 'mainJar': site.mainJar}),
        'init',
        limitOverride: LocalSourceLimits.coldStartLimit,
        onTimeout: () => throw const JarSpiderException('jar 加载超时'),
      );
    } on PlatformException catch (e) {
      throw JarSpiderException(e.message ?? 'jar 加载失败');
    }
    _loaded.add(site.key);
  }

  /// 预热（2.1.2）：首次调用装载 jar，后续直接走桥侧缓存的 spider 实例。
  /// 与 [_ensureLoaded] 同体（合流 + 已加载短路），失败不记入，下次重试。
  Future<void> warmup() => _ensureLoaded();

  /// 被动读（首页/分类）前的装载探针：jar 装载失败返回 false，调用方按
  /// 空结果处理，不抛。装载成功返回 true。只拦 JarSpiderException
  /// （文件缺失/不可加载/类缺失/超时/未配置 jar 这一类装载失败）；
  /// 其它异常仍上抛。失败不记入 _loaded，下次重拉再试（用户补齐文件
  /// 后刷新即恢复）；在途装载经 _warming 合流复用，不重复 loadJar。
  Future<bool> _loadOkForPassiveRead() async {
    try {
      await _ensureLoaded();
      return true;
    } on JarSpiderException catch (e) {
      debugPrint('[jar] ${site.key} 被动读跳过（jar 装载失败）：$e');
      return false;
    }
  }

  /// 桥 call 直调：返回 JSON 字符串；空串 = 无数据（null）；桥失败 =
  /// PlatformException(JAR_FAILED) → JarSpiderException。
  /// [limitMethod] 是 LocalSourceLimits 档位名（home/homeVod/category/
  /// search/detail/play/action），与 spider 方法名不是同一个词。
  ///
  /// 崩溃标记（2.2.24 建、2.2.25 分阶段、2.2.40 挪到这里）：配置中心
  /// 点卡闪退定位——旧标记只包 action()，点卡走 detail/category 等路
  /// 时一次都没记上；_callRaw 是全部蜘蛛调用的唯一漏斗（home/
  /// category/detail/search/play/action 都经这里），标记放这里，
  /// 不管点卡走哪条路都留得下，并记下方法名和人话标签。调前写盘
  /// （阶段 'call'），回来（成功/失败都走 finally）改 'returned'、
  /// 5 秒后再清；死在调里或回来后 5 秒内，标记都在，下次启动定罪。
  Future<String?> _callRaw(
    String method,
    Map<String, dynamic> args,
    String limitMethod,
  ) async {
    await _ensureLoaded();
    final label = _callLabel(method, args);
    // 2.2.41 取证 v3：详情调用的后路追踪从这里开始——段头写进追踪文件，
    // 之后解码/解析/详情页/起播的每一步都追加在同一段里。
    if (method == 'detailContent') {
      DetailTrace.start(
        siteName: site.name,
        method: method,
        label: label,
      );
    }
    final startedAt = await JarActionCrashMarker.mark(
      siteKey: site.key,
      siteName: site.name,
      method: method,
      label: label,
    );
    // 2.2.44 取证一次记全：全部蜘蛛调用的开始/回来都记独立行，
    // 与原生侧 invoke/runtime/jar 行按时间对齐（此前只有
    // detailContent 有段头，其余调用在追踪文件里看不见）。
    final sw = Stopwatch()..start();
    DetailTrace.line('call-start', '$method $label site=${site.name}');
    String? result;
    try {
      final ext = await _resolvedExt();
      result = await LocalSourceLimits.run(
        _channel.invokeMethod<String>('call', {
          'jar': site.jar,
          'mainJar': site.mainJar,
          'key': site.key,
          'api': site.api,
          'ext': ext,
          'method': method,
          'args': args,
        }),
        limitMethod,
        onTimeout: () => throw const JarSpiderException('引擎调用超时'),
      );
      return result;
    } on PlatformException catch (e) {
      DetailTrace.line(
        'call-throw',
        '$method ms=${sw.elapsedMilliseconds} ${e.message}',
      );
      throw JarSpiderException(e.message ?? 'jar 调用失败');
    } finally {
      DetailTrace.line(
        'call-returned',
        '$method ms=${sw.elapsedMilliseconds} len=${result?.length ?? -1} '
            'empty=${result == null || result.isEmpty}',
      );
      // 2.2.25：回来后标记再留 5 秒——2.2.24 日志证明死在调用回来
      // 之后 1~2 秒，回来就清掉抓不到。先改阶段 'returned'，5 秒后
      // 再清（身份对不上时不动，并行里后起的调用不受影响）。
      await JarActionCrashMarker.updateStage(
        siteKey: site.key,
        label: label,
        startedAt: startedAt,
        stage: 'returned',
      );
      unawaited(Future.delayed(const Duration(seconds: 5), () async {
        await JarActionCrashMarker.clear(
          siteKey: site.key,
          label: label,
          startedAt: startedAt,
        );
      }));
    }
  }

  /// 崩溃标记用的人话标签：方法名 + 关键参数（截断，避免超长 id 撑爆
  /// 标记文件）。空值回落方法名，保证标签永不为空（身份比对用）。
  String _callLabel(String method, Map<String, dynamic> args) {
    String trunc(String s, [int n = 80]) =>
        s.length > n ? '${s.substring(0, n)}…' : s;
    final String label;
    switch (method) {
      case 'action':
        label = trunc(args['action']?.toString() ?? '');
      case 'detailContent':
        final ids = args['ids'];
        final id = ids is List && ids.isNotEmpty ? ids.first.toString() : '';
        label = '详情 ${trunc(id)}';
      case 'categoryContent':
        label = '分类 ${args['tid'] ?? ''} 第${args['pg'] ?? '1'}页';
      case 'searchContent':
        label = '搜索 ${trunc(args['key']?.toString() ?? '')}';
      case 'playerContent':
        label = '播放 ${trunc(args['id']?.toString() ?? '')}';
      case 'homeContent':
      case 'homeVideoContent':
        label = '首页';
      default:
        label = method;
    }
    final trimmed = label.trim();
    return trimmed.isEmpty ? method : trimmed;
  }

  /// call + JSON 解析（大响应走 isolate，与 PySpiderClient 同口径）
  Future<Map<String, dynamic>?> _invoke(
    String method,
    Map<String, dynamic> args,
    String limitMethod,
  ) async {
    final raw = await _callRaw(method, args, limitMethod);
    if (raw == null || raw.isEmpty) return null;
    // 2.2.41 取证 v3：详情原串在解码前记下来——解码死在这里也能看到
    // 蜘蛛到底回了什么。
    if (method == 'detailContent') DetailTrace.recordRaw(raw);
    return raw.length > _bigResp ? compute(_decodeMap, raw) : _decodeMap(raw);
  }

  // ============ T4Client 同构六方法 ============

  /// 首页：homeContent(class+filters) + homeVideoContent(list) 并行；
  /// 结果缓存 5min（PyResultCache，命中零桥调用）。空结果不进缓存
  /// （上游偶发空一旦落缓存，自愈重拉会撞脏缓存秒回空，py 同款教训）
  ///
  /// jar 装载失败时按空结果处理，不抛：两个 _invoke 都从 _ensureLoaded
  /// 起步，装载失败会让记录 .wait 攒出 ParallelWaitError 拖垮整页
  /// （2.1.5 实锤：帧享影视 xm817.png 文件缺失 → 首页整页报错）。
  /// 降级只限被动首页拉取——主动点开/播放仍经 detail/play 走
  /// _ensureLoaded 抛错提示；装载成功后的方法调用失败仍上抛（源可达
  /// 但方法报错，是另一类失败，不在此处吞掉）。
  Future<({List<T4Category> classes, Map<String, List<T4FilterGroup>> filters,
          List<T4Vod> list})?>
      home() async {
    final ck = PyResultCache.keyOf(site.key, 'home', ['1']);
    final hit = PyResultCache.get(ck, isHome: true);
    if (hit != null) {
      final rec = hit as ({List<T4Category> classes,
          Map<String, List<T4FilterGroup>> filters, List<T4Vod> list});
      // 拷贝出队：防调用方改动污染缓存
      return (
        classes: List<T4Category>.of(rec.classes),
        filters: rec.filters
            .map((k, v) => MapEntry(k, List<T4FilterGroup>.of(v))),
        list: List<T4Vod>.of(rec.list),
      );
    }
    if (!await _loadOkForPassiveRead()) return null;
    final (content, vod) = await (
      _invoke('homeContent', {'filter': true}, 'home'),
      _invoke('homeVideoContent', {}, 'homeVod'),
    ).wait;
    if (content == null) return null;
    final classes = (content['class'] as List? ?? [])
        .map((e) => T4Category.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
    final filters = <String, List<T4FilterGroup>>{};
    final rawFilters = content['filters'];
    if (rawFilters is Map) {
      rawFilters.forEach((tid, groups) {
        if (groups is List) {
          filters[tid.toString()] = groups
              .map((g) => T4FilterGroup.fromJson(Map<String, dynamic>.from(g as Map)))
              .toList();
        }
      });
    }
    final result = (
      classes: classes,
      filters: filters,
      list: _parseVodList(vod?['list']),
    );
    if (result.classes.isNotEmpty || result.list.isNotEmpty) {
      PyResultCache.put(site.key, ck, result);
    }
    // 拷贝出队：返回的 record 必须与缓存对象解耦（py home 同款投毒问题：
    // 调用方改动 classes/list 会直接改缓存，之后 5min 内全部撞脏缓存
    // 0ms 秒回空；命中分支已拷贝，两路同口径）。
    return (
      classes: List<T4Category>.of(result.classes),
      filters: result.filters
          .map((k, v) => MapEntry(k, List<T4FilterGroup>.of(v))),
      list: List<T4Vod>.of(result.list),
    );
  }

  /// 分类：结果缓存 60s；空页仅在已到底时缓存（「空页+还有下一页」是
  /// 上游异常信号，落缓存会把空态固化到自愈重拉，py 同款教训）。
  ///
  /// jar 装载失败时按空页处理（与 home() 同口径：首页分类浏览也不
  /// 进报错页）。降级返回的空页不进缓存（提前返回，跳过 put），
  /// 用户补齐文件后刷新即恢复；主动点开/播放不受影响。
  Future<T4Page> category({
    required String tid,
    int pg = 1,
    Map<String, String> ext = const {},
  }) async {
    final ck = PyResultCache.keyOf(site.key, 'category', [tid, pg, 1, ext]);
    final hit = PyResultCache.get(ck);
    if (hit is T4Page) {
      return T4Page(
          list: List.of(hit.list),
          page: hit.page,
          hasNext: hit.hasNext,
          style: hit.style);
    }
    if (!await _loadOkForPassiveRead()) {
      return T4Page(list: [], page: pg, hasNext: false);
    }
    final json = await _invoke('categoryContent',
        {'tid': tid, 'pg': '$pg', 'filter': true, 'extend': ext}, 'category');
    final list = _parseVodList(json?['list']);
    final page = T4Page(
      list: list,
      page: pg,
      hasNext: _resolveHasNext(json, list, pg),
      style: T4CardStyle.fromStyleJson(json?['style']),
    );
    if (page.list.isNotEmpty || !page.hasNext) {
      PyResultCache.put(site.key, ck, page);
    }
    // 拷贝出队：与缓存的 T4Page 解耦（py _categoryRemote 同款投毒问题；
    // 命中分支已拷贝，两路同口径）。
    return T4Page(
        list: List.of(page.list),
        page: page.page,
        hasNext: page.hasNext,
        style: page.style);
  }

  /// 详情：ids 按 spider 语义传数组；回显缺 vod_id 时用请求参数回填
  Future<T4Vod?> detail(String vodId) async {
    final json =
        await _invoke('detailContent', {'ids': [vodId]}, 'detail');
    final rawList = json?['list'];
    if (rawList is List) {
      for (final raw in rawList) {
        if (raw is Map && (raw['vod_id'] == null || raw['vod_id'] == '')) {
          raw['vod_id'] = vodId;
        }
      }
    }
    final list = _parseVodList(rawList);
    // 2.2.41 取证 v3：解析出的片名、线路数、播放地址头——蜘蛛回的详情
    // 到底长什么样（比如 login 卡是不是带了特殊播放地址）。
    DetailTrace.step(
      'detail-parsed',
      list.isEmpty
          ? 'list=0 空'
          : 'list=${list.length} first=${list.first.vodName} | ${list.first.playUrl}',
    );
    for (final vod in list) {
      if (vod.vodId == vodId) return vod;
    }
    return list.isEmpty ? null : list.first;
  }

  /// 搜索：quick 恒 false（quickSearch 站点开关只影响是否参与全局聚合）
  Future<T4Page> search(String keyword, {int pg = 1}) async {
    final json = await _invoke('searchContent',
        {'key': keyword, 'quick': false, 'pg': '$pg'}, 'search');
    final list = _parseVodList(json?['list']);
    return T4Page(list: list, page: pg, hasNext: _resolveHasNext(json, list, pg));
  }

  /// 播放：返回与 T4 playRaw 同构的原始 JSON（进既有 PlayResolver 管线，
  /// parse/jx/header 字段原样透传）。代理形态播放地址统一改写为本地
  /// 网关 `/api/<key>/` 代理地址（见 [rewriteJarProxyUrl]：proxy:// 与
  /// 蜘蛛 proxyUrl() 拼的 `127.0.0.1:<port>/proxy` 两种形态都接；
  /// 网关未启动时原样透传，播放器侧失败）。format 字段声明的容器
  /// （dash/hls）落进改写路径后缀，内核选核与格式提示才认得出
  /// （哔哩 jar 源经 proxy 出 DASH 清单、无后缀必误判）。
  Future<Map<String, dynamic>?> playRaw({
    required String playUrl,
    String flag = '',
  }) async {
    final json = await _invoke('playerContent',
        {'flag': flag, 'id': playUrl, 'vipFlags': const <String>[]}, 'play');
    if (json == null) return null;
    final url = json['url']?.toString() ?? '';
    final format = json['format']?.toString() ?? '';
    final base = LocalGatewayPort.proxyBase(site.key);
    final rewritten = base == null
        ? url
        : rewriteJarProxyUrl(url, base,
            format: format, gatewayPort: LocalGatewayPort.value);
    if (rewritten != url) json['url'] = rewritten;
    // 取证一次记全：播放地址形态（host/port/path/query 键 + format +
    // 是否改写）落追踪——此前追踪只记 playerContent 长度，哔哩播放
    // 失败时看不到蜘蛛到底回了什么地址（2026-12-10 实锤缺口）。
    DetailTrace.line('play-url', playUrlShape(url, format, rewritten != url));
    // 蜘蛛回的播放 JSON 形态（2.2.60 取证）：键名 + parse/jx 值 +
    // header 键名——XBPQ 播放失败时要分清是地址死、缺请求头还是
    // parse 标记问题（trace_152 只有地址形态、无这些信息）。
    final header = json['header'];
    DetailTrace.line(
        'play-json',
        'keys=${json.keys.join(',')} parse=${json['parse']} '
            'jx=${json['jx']} headerKeys='
            '${header is Map ? header.keys.join(',') : ''}');
    return json;
  }

  /// 源内动作透传（响应可能为对象或纯文本，同 T4Client.action 语义）。
  /// value 透传给桥（spider.action 是单参协议，桥侧只取 action；带值
  /// 的源把值拼进 action 串，catvod 约定如此）。
  ///
  /// 崩溃标记不在这里写了（2.2.40）：标记挪到 _callRaw（全部蜘蛛调用的
  /// 唯一漏斗），点卡走哪条路都记得上；这里只留日志三行（开始/回来/
  /// 失败）进悬浮日志。
  Future<dynamic> action({required String action, String value = ''}) async {
    final sw = Stopwatch()..start();
    LogBus.instance.log(
      LogLevel.info,
      'jar',
      '${site.name} · action 开始：$action',
    );
    try {
      await _ensureLoaded();
      final raw = await _callRaw(
          'action', {'action': action, 'value': value}, 'action');
      LogBus.instance.log(
        LogLevel.info,
        'jar',
        '${site.name} · action 回来了 ${sw.elapsedMilliseconds}ms',
      );
      if (raw == null || raw.isEmpty) return null;
      return JsonUtils.parse(raw) ?? raw;
    } catch (e) {
      LogBus.instance.log(
        LogLevel.error,
        'jar',
        '${site.name} · action 失败 ${sw.elapsedMilliseconds}ms · $e',
      );
      rethrow;
    }
  }

  // ============ 代理与解析（网关 /proxy、解析池用） ============

  /// 源 proxy 调用（本地网关 /proxy 转发，PySpiderClient.proxyRaw 同构）。
  /// 返回三元组 [status, contentType, bodyBytes] 供 _writeProxyResult
  /// 直写；桥侧 data 是 base64，这里解成字节（toBytes=1 的 base64Url
  /// 解码与桥的标注 base64 不兼容，不走那条路）。
  Future<List?> proxyRaw(Map<String, String> params) async {
    await _ensureLoaded();
    // 2.2.44 取证：proxy 调用也记开始/回来（蜘蛛可能经 proxy 做事）。
    final sw = Stopwatch()..start();
    DetailTrace.line('proxy-start', 'keys=${params.keys.join(',')}');
    try {
      final res = await LocalSourceLimits.run(
        _channel.invokeMapMethod<String, dynamic>('proxy', {
          'jar': site.jar,
          'mainJar': site.mainJar,
          'params': params,
        }),
        'proxy',
        onTimeout: () => throw const JarSpiderException('代理调用超时'),
      );
      if (res == null) throw const JarSpiderException('代理无响应');
      final code = (res['code'] as num?)?.toInt() ?? 502;
      final contentType =
          res['contentType']?.toString() ?? 'application/octet-stream';
      final data = res['data']?.toString() ?? '';
      var bytes = <int>[];
      if (data.isNotEmpty) {
        try {
          bytes = base64.decode(data);
        } catch (_) {
          bytes = <int>[];
        }
      }
      DetailTrace.line(
        'proxy-returned',
        'ms=${sw.elapsedMilliseconds} code=$code bytes=${bytes.length}',
      );
      // 桥透传的响应头（2.2.62）作四元组第 4 位，网关回写时带上。
      final headers = res['headers'];
      if (headers is Map && headers.isNotEmpty) {
        return [code, contentType, bytes, headers.cast<String, dynamic>()];
      }
      return [code, contentType, bytes];
    } on PlatformException catch (e) {
      DetailTrace.line(
        'proxy-throw',
        'ms=${sw.elapsedMilliseconds} ${e.message}',
      );
      throw JarSpiderException(e.message ?? '代理调用失败');
    }
  }

  /// 解析池用（FongMi ParseJob.jsonExtend 同语义）：jar 内 Json* 解析器
  /// 对 parses 表 + 待解析 URL 做解析；返回原始 JSON（J3 解析池接线时消费）
  Future<Map<String, dynamic>?> jsonExt(
    Map<String, String> jxs,
    String url,
  ) async {
    await _ensureLoaded();
    try {
      final raw = await LocalSourceLimits.run(
        _channel.invokeMethod<String>('jsonExt', {
          'jar': site.jar,
          'key': site.key,
          'jxs': jxs,
          'url': url,
        }),
        'proxy',
        onTimeout: () => throw const JarSpiderException('解析调用超时'),
      );
      if (raw == null || raw.isEmpty) return null;
      return _decodeMap(raw);
    } on PlatformException catch (e) {
      throw JarSpiderException(e.message ?? '解析调用失败');
    }
  }

  /// 解析池用（FongMi ParseJob.jsonExtendMix 同语义）：混合解析器
  Future<Map<String, dynamic>?> jsonExtMix(
    String flag,
    String name,
    Map<String, Map<String, String>> jxs,
    String url,
  ) async {
    await _ensureLoaded();
    try {
      final raw = await LocalSourceLimits.run(
        _channel.invokeMethod<String>('jsonExtMix', {
          'jar': site.jar,
          'flag': flag,
          'key': site.key,
          'name': name,
          'jxs': jxs,
          'url': url,
        }),
        'proxy',
        onTimeout: () => throw const JarSpiderException('解析调用超时'),
      );
      if (raw == null || raw.isEmpty) return null;
      return _decodeMap(raw);
    } on PlatformException catch (e) {
      throw JarSpiderException(e.message ?? '解析调用失败');
    }
  }

  /// 列出 jar 内的 spider 类（csp_XXX 形态；J3 源检测/校验用）
  Future<List<String>> listSpiders() async {
    await _ensureLoaded();
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
          'listSpiders', {'jar': site.jar});
      final list = res?['spiders'];
      if (list is List) return list.map((e) => e.toString()).toList();
      return const [];
    } on PlatformException catch (e) {
      throw JarSpiderException(e.message ?? '列出爬虫失败');
    }
  }

  /// 桥测活（不触 jar 加载）
  Future<bool> ping() async {
    try {
      final res =
          await _channel.invokeMapMethod<String, dynamic>('ping', {});
      return res?['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  // ============ 内部 ============

  List<T4Vod> _parseVodList(dynamic raw) {
    if (raw is! List) return [];
    final base = LocalGatewayPort.proxyBase(site.key);
    return raw
        .map((e) => T4Vod.fromJson(Map<String, dynamic>.from(e as Map)))
        .where((v) => v.isValid)
        .map((v) {
      // 2.2.56：卡片图同样过代理改写——VOX 包设置卡的图是蜘蛛
      // Proxy.getUrl(false) 拼的空主机 /proxy 地址，不改写图片
      // 全灭（2026-12-10 实锤）；网关未启动时原样透传。
      if (base == null || v.vodPic.isEmpty) return v;
      final pic = rewriteJarProxyUrl(v.vodPic, base,
          gatewayPort: LocalGatewayPort.value);
      return pic == v.vodPic ? v : v.copyWith(vodPic: pic);
    }).toList();
  }

  bool _resolveHasNext(Map<String, dynamic>? json, List<T4Vod> list, int pg) {
    if (json == null) return false;
    final pagecount =
        toIntOrNull(json['pagecount']) ?? toIntOrNull(json['totalPages']);
    if (pagecount != null) return pg < pagecount;
    if (list.isEmpty) return false;
    final total = toIntOrNull(json['total']) ?? toIntOrNull(json['recordcount']);
    final limit = toIntOrNull(json['limit']) ?? toIntOrNull(json['pagesize']);
    if (total != null && limit != null && limit > 0) return pg * limit < total;
    return true;
  }
}
