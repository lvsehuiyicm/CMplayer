import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart' show SmartDialog;

import 'package:ds_player/services/diag/detail_trace.dart'
    show DetailTrace;
import 'package:ds_player/services/drpy3/drpy3_service.dart'
    show Drpy3Service;
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart'
    show QjsRunnerPool;

/// 去广告结果统计（JS 头尾对比产出，toast 感知用）
typedef FixAdStat = ({int ts, double sec});

/// m3u8 智能去广告服务（docs/player/FIXAD-M3U8-DESIGN.md）。
///
/// 链路：播放收口 [PlayResolver.applyFixAd] 把显式 .m3u8 直链包成
/// `/fixad?url=<enc>&headers=<enc json>` 本机网关地址 → 内核请求该路由 →
/// 本服务在 qjs eval 档跑 `assets/qjs/fixad_m3u8.js` 的 fixAdM3u8Ai 清洗
/// 清单（相对地址已转绝对，ts 分片播放器直连）→ 200 回写。
///
/// 失败语义（去广告永不阻断播放）：qjs 不可用 / JS 异常 / 结果非法 →
/// 一律 302 `/mediaProxy` 透传原始地址；内核报 error 时宿主侧还有
/// rawUrl 直连自愈兜底（三级降级）。
class FixAdService {
  FixAdService._();
  static final FixAdService instance = FixAdService._();

  static const _scriptAsset = 'assets/qjs/fixad_m3u8.js';

  /// 资产文本：主 isolate 加载（qjs worker isolate 读不到 rootBundle），
  /// evalScript 每次现场建引擎，内容可全局缓存
  String? _script;

  Future<String> _loadScript() async =>
      _script ??= await rootBundle.loadString(_scriptAsset);

  /// qjs 引擎可用性（与 dr2/dr3/cat 同闸的单一判定，reason 可直接展示；
  /// UI 开关置灰与此处共用，播放收口侧不再重复判定——本路由 302 兜底
  /// 已保证不可用时播放照常透传）
  Future<({bool usable, String? reason})> availability() =>
      Drpy3Service.availability();

  // ============ /fixad 路由 ============

  /// 点播清单内容不变：LRU 结果缓存防重载/切内核重进全屏时重跑 JS。
  /// ponytail: 简单 LinkedHashMap 上限 32 + 10min TTL（兜 token 时效），
  /// 无磁盘持久化——重启失效可接受，需要更大规模再上磁盘缓存。
  static const _cacheMax = 32;
  static const _cacheTtl = Duration(minutes: 10);
  final _cache = <String, (DateTime, String, FixAdStat?)>{};

  /// 同 URL 并发去重（Exo 重试/多请求窗口防重复计算与重复 toast）
  final _inflight = <String, Future<(String, FixAdStat?)>>{};

  Future<void> handle(HttpRequest req) async {
    final url = req.uri.queryParameters['url'] ?? '';
    final headersRaw = req.uri.queryParameters['headers'] ?? '{}';
    // 信任边界：网关绑 0.0.0.0（LAN 可达），url 只放行 http(s)——
    // JS 侧 req 对 file:// 会同步读本地文件，防本地文件外泄
    if (url.isEmpty ||
        !(url.startsWith('http://') || url.startsWith('https://'))) {
      req.response.statusCode = 400;
      req.response.write('bad url');
      return;
    }
    Map<String, String> headers;
    try {
      headers = _parseHeaders(headersRaw);
    } catch (_) {
      headers = const {};
    }
    // 非 GET（HEAD 等）不跑清洗，直接透传
    if (req.method != 'GET') {
      _redirectProxy(req, url, headers);
      return;
    }

    final key = '$url\n${jsonEncode(headers)}';
    final hit = _cache[key];
    if (hit != null && DateTime.now().isBefore(hit.$1.add(_cacheTtl))) {
      await _writeM3u8(req, hit.$2);
      return;
    }

    try {
      final (out, stat) = await (_inflight[key] ??= _process(url, headers))
          .whenComplete(() => _inflight.remove(key));
      // 电视清单规避（2026-10-17 用户实锤「点播界面播电视流」）：无
      // #EXT-X-ENDLIST = 滚动窗口——**不缓存**（每次拉取都必须是实时
      // 清单，LRU 会把滚动窗口钉死）不弹统计（JS 侧同谓词已跳过清洗），
      // 直接直出原文
      if (isLivePlaylist(out)) {
        debugPrint('[fixad] live playlist, pass-through: $url');
        await _writeM3u8(req, out);
        return;
      }
      _cache[key] = (DateTime.now(), out, stat);
      while (_cache.length > _cacheMax) {
        _cache.remove(_cache.keys.first);
      }
      // 首次计算且实际拦截到广告才提醒（缓存命中不重复打扰）；
      // 网关跑主 isolate，SmartDialog 可直达
      if (stat != null && stat.ts > 0) {
        SmartDialog.showToast(
            '智能去广告：拦截 ${stat.ts} 条，共 ${_fmtSec(stat.sec)} 秒');
      }
      await _writeM3u8(req, out);
    } catch (e) {
      debugPrint('[fixad] degrade to mediaProxy: $e');
      _redirectProxy(req, url, headers);
    }
  }

  /// 电视（滚动窗口）清单判定：**媒体清单**（有 #EXTINF）且无
  /// #EXT-X-ENDLIST（VOD 结束标记）。与 `assets/qjs/fixad_m3u8.js` 的
  /// 电视守卫同谓词（双端各判：JS 端决定跳过清洗、此处决定不缓存/不
  /// 统计）——「点播界面播电视流」的规避（有的源把电视写进点播）。
  /// master（无 EXTINF）不算电视：清洗层对其嵌套跟进/绝对化照常处理
  static bool isLivePlaylist(String m3u8) =>
      m3u8.contains('#EXTINF') && !m3u8.contains('#EXT-X-ENDLIST');

  /// qjs 执行清洗：返回 (清洗后 m3u8, 拦截统计)。调用串包 IIFE 返回
  /// JSON（算法本体保持返回纯 m3u8 文本，统计经 globalThis 带出）。
  Future<(String, FixAdStat?)> _process(
      String url, Map<String, String> headers) async {
    final script = await _loadScript();
    // jsonEncode 产物即合法 JS 字面量——url/headers 永不裸拼接进脚本
    final call = '(function(){const r=fixAdM3u8Ai('
        '${jsonEncode(url)}, ${jsonEncode(headers)});'
        'return JSON.stringify({m3u8:r, stat:(globalThis.__fixadStat||null)});'
        '})()';
    final res = await QjsRunnerPool.instance.evalScript('$script\n$call');
    final err = res?['error'];
    if (err != null) {
      throw StateError('fixad script error: $err');
    }
    final log = res?['log']?.toString() ?? '';
    final decoded = _tryJsonDecode(res?['result']?.toString());
    if (decoded == null) throw StateError('fixad result not json');
    final out = decoded['m3u8']?.toString() ?? '';
    if (out.isEmpty || !out.contains('#EXTM3U')) {
      debugPrint('[fixad] invalid result, log tail: '
          '${log.length > 600 ? log.substring(log.length - 600) : log}');
      throw StateError('fixad result invalid');
    }
    debugPrint('[fixad] ok $url'
        '\n${log.length > 2000 ? '${log.substring(0, 2000)}…' : log}');
    final rawStat = decoded['stat'];
    // 清洗取证落 DetailTrace（2026-12-10 旺旺过删定罪：原清单与
    // 清洗后时长/段数、守卫是否触发，一版记全）
    if (rawStat is Map) {
      DetailTrace.line('fixad-stat',
          'host=${Uri.tryParse(url)?.host ?? ''} '
          'origTs=${rawStat['origTs']} origDur=${rawStat['origDur']} '
          'newTs=${rawStat['newTs']} newDur=${rawStat['newDur']} '
          'removedTs=${rawStat['ts']} removedSec=${rawStat['sec']} '
          'guard=${rawStat['guard']}');
    }
    if (rawStat is! Map) return (out, null);
    final n = rawStat['ts'];
    final s = rawStat['sec'];
    if (n is! num || s is! num || n <= 0) return (out, null);
    return (out, (ts: n.toInt(), sec: s.toDouble()));
  }

  static String _fmtSec(double sec) =>
      sec % 1 == 0 ? '${sec.toInt()}' : sec.toStringAsFixed(1);

  static Map? _tryJsonDecode(String? raw) {
    if (raw == null) return null;
    try {
      return jsonDecode(raw) as Map?;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeM3u8(HttpRequest req, String body) async {
    req.response
      ..statusCode = 200
      ..headers.set(
          HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    req.response.write(body);
  }

  /// 302 到 /mediaProxy 流式透传（拼法对齐 `_writeProxyResult` 的现存范式）
  void _redirectProxy(HttpRequest req, String url, Map<String, String> headers) {
    final redirectUrl = '/mediaProxy?url=${Uri.encodeComponent(url)}'
        '&headers=${Uri.encodeComponent(jsonEncode(headers))}'
        '&thread=1';
    req.response.redirect(Uri.parse(redirectUrl), status: 302);
  }

  static Map<String, String> _parseHeaders(String raw) {
    if (raw.isEmpty) return const {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    return decoded.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
  }

  // ============ 播放收口侧（PlayResolver.applyFixAd 消费） ============

  /// 上游地址是否显式 m3u8（判定口径与 applyProxy 的 `_proxyTypeOf` 一致）。
  /// 注意：applyProxy 产出的代理 URL 把真实地址编码进 base64 query、不含
  /// 明文 .m3u8——上游判定必须用改写前的原始直链。
  static bool isM3u8Url(String url) {
    final lower = url.toLowerCase().split('?').first;
    return lower.endsWith('.m3u8') || lower.contains('.m3u8');
  }

  /// 包裹任意播放 URL 为 /fixad 代理地址（不做 m3u8 判定）。静态纯函数：
  /// applyFixAd 与单测共用，端口运行期取值永不持久化（网关端口随启动在
  /// 9978..9998 漂移，落盘地址必失效）。
  static String buildFixAdUrl(
      String url, Map<String, String> headers, int port) {
    return 'http://127.0.0.1:$port/fixad'
        '?url=${Uri.encodeComponent(url)}'
        '&headers=${Uri.encodeComponent(jsonEncode(headers))}';
  }

  /// 包裹单个播放 URL；**非 m3u8 返回 null**（调用方据此跳过）。
  static String? wrapFixAdUrl(
          String url, Map<String, String> headers, int port) =>
      isM3u8Url(url) ? buildFixAdUrl(url, headers, port) : null;
}
