import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'dart:convert' show base64Url, jsonEncode, utf8;
import 'dart:io' show HttpClient, HttpClientResponse;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/gateway/direct_link_cache.dart'
    show DirectLinkCache;
import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:ds_player/services/gateway/fixad_m3u8.dart' show FixAdService;
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/web/web_resolvers.dart'
    show resolveWebSentinel;
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/services/t4/cms_client.dart' show isCmsDirectMedia;
import 'package:ds_player/services/t4/parser_service.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/local_path.dart' show isLocalOrLoopbackUrl;
import 'package:ds_player/services/t4/parse_manager.dart';
import 'package:flutter/foundation.dart' show debugPrint;

/// push:// 无可用 push_agent / 解析失败的明确报错（docs/t4/PUSH-PROTOCOL.md）
class PushAgentMissingException implements Exception {
  final String message;
  const PushAgentMissingException([this.message = '该源使用了推送协议，请在接口中提供 push_agent 源']);
  @override
  String toString() => message;
}

/// 播放状态机：ac=play 响应 → T4PlayResult
///
/// 响应 { parse, jx, url|play_url, headers|header, danmaku, js, parse_extra }：
/// - jx == 1        → parse 类型，url 交解析器
/// - parse == 0     → direct 直链（url 数组 → 多画质）
/// - parse == 1     → sniff 嗅探
/// - 其他/字符串响应 → direct 当直链
/// 媒体直链后缀（jx 升级判定用）：命中即认为是可直接播放的流地址，
/// 不升级 jx（对齐 drpy2 tellIsJx 的 m3u8/mp4/m4a 白名单并补全常见流后缀）
final RegExp _mediaSuffixRe =
    RegExp(r'\.(m3u8|mp4|m4a|ts|flv|mp3|aac|mkv|avi|webm)(\?|$)', caseSensitive: false);

class PlayResolver {
  final T4Client client;

  /// push_agent 查找（默认 SiteController；测试可注入）
  final T4Site? Function()? pushAgentFinder;

  PlayResolver(this.client, {this.pushAgentFinder});

  Future<T4PlayResult> resolve({
    required String playUrl,
    String flag = '',
  }) async {
    final sw = Stopwatch()..start();
    // 2.2.41 取证 v3：解析入口记一步——死在起播解析里时追踪停在这里。
    DetailTrace.step('resolve-start', 'url=$playUrl flag=$flag');
    try {
      final result = await _resolveInner(playUrl: playUrl, flag: flag);
      // 自定义阅读协议识别收口在出口（含 push 递归、画质分支之后），
      // detail_controller 只按 PlayType 分派，不做前缀判断
      final retagged = _retagCustomScheme(result);
      sw.stop();
      _logResult(retagged, sw.elapsedMilliseconds);
      return retagged;
    } catch (e) {
      sw.stop();
      LogBus.instance.log(LogLevel.error, 'play',
          '${client.site.name} · 解析失败 ${sw.elapsedMilliseconds}ms · $e');
      rethrow;
    }
  }

  /// play 结果日志（第二层）：类型/链路 + URL 脱敏截断。
  /// 耗时含嗅探与 jx 轮询全链路（resolve 是统一入口）。
  /// 慢查询阈值（与 T4Client 同标准；私有库不可跨文件引用）
  static const int _slowMs = 5000;

  void _logResult(T4PlayResult r, int ms) {
    const typeNames = {
      PlayType.direct: '直链',
      PlayType.parse: 'jx解析',
      PlayType.sniff: '嗅探',
      PlayType.novel: '小说',
      PlayType.pics: '漫画',
    };
    final type = typeNames[r.type] ?? '${r.type}';
    var via = '';
    if (r.type == PlayType.parse && r.parseUrl != null) {
      via = ' · via ${r.parseUrl}';
    }
    // URL 全量打点（此前截 120 丢查询参数，排查 jx/解析够不着要害；
    // 超长由 LogBus 单条 64K 上限与 UI 6000 显示截断兜底）
    final url = r.url.isEmpty
        ? (r.qualities.isNotEmpty ? '${r.qualities.length}画质' : '无URL')
        : LogBus.redact(r.url);
    final extra = r.danmakuUrl.isNotEmpty ? ' · 有弹幕' : '';
    LogBus.instance.log(ms > _slowMs ? LogLevel.warn : LogLevel.info,
        'play', '${client.site.name} · $type ${ms}ms · $url$via$extra');
  }

  Future<T4PlayResult> _resolveInner({
    required String playUrl,
    String flag = '',
  }) async {
    // push:// 前置拦截（先于 play_resolver 状态机，docs/t4/PUSH-PROTOCOL.md）
    final pushed = await resolvePush(playUrl);
    if (pushed != null) return applyPlayRewrites(pushed, client.site.api);

    // webresolve:// 哨兵前置拦截（Web 源设计 §14.5，与 push:// 同层）：回查
    // 源 WebView resolver 现解析（data: 落盘/headers 代理包均在其中）——
    // 结果已是最终直链/代理形态，不再过 applyPlayRewrites（防二次包装）。
    // resolver 兜底可返回 webview:// 嗅探前缀（「提取本页播放」CMS 站
    // 提不到直链时）——retag 进既有嗅探链（SniffRunner 劫持抓流）
    final web = await resolveWebSentinel(playUrl);
    if (web != null) {
      final lower = web.url.toLowerCase();
      if (lower.startsWith('webview://') || lower.startsWith('video://')) {
        return _retagCustomScheme(web);
      }
      return web;
    }

    // CMS 资源站（t0/t1，docs/t4/CMS-ADAPTER-DESIGN.md）无 ac=play 一步：
    // 集 URL 即播放地址。媒体后缀直链 → direct；其余当网页 → 既有嗅探链
    // （对齐 FongMi SiteApi.playerContent 的 parse=0/1 决策式）
    if (client.site.isCms) {
      return applyPlayRewrites(
        T4PlayResult(
          type: isCmsDirectMedia(playUrl) ? PlayType.direct : PlayType.sniff,
          url: playUrl,
        ),
        client.site.api,
      );
    }

    // 直链快路径（2.1.2，MarcoMovie 机制 3）：集地址本身就是 http(s) 视频
    // 直链（已知媒体后缀，与 jx 升级判定共用 _mediaSuffixRe）时直接进
    // 播放器，跳过爬虫 playerContent 那一次调用（py 首调还要等 Python
    // 起床）。music://、webview://、push:// 与本地文件不走这里；
    // 直播失败走既有播放错误链（含解析按钮），不比原来更差。
    // jar 源例外（2.2.60，XBPQ 旺旺实锤）：catvod 契约里 type-3 站
    // 永远调 spider.playerContent（FongMi SiteApi 同口径），蜘蛛在
    // 这一步做 WAF/cookie 等播放前处理（XBPQ 的 btwaf、规则
    // 「直接播放:0」即声明要走这一步）；快路径跳过它，详情直出的
    // m3u8 在 CMplayer 播不出、OK 同集同线正常（trace_152 +
    // OK 录屏对照定罪）。jar 直链改走蜘蛛，蜘蛛抛错/无返回/回空
    // 地址时回落直链（不比快路径更差）。
    final directUrl = _isDirectPlayUrl(playUrl);
    if (directUrl && !client.site.isJar) {
      return applyPlayRewrites(
        T4PlayResult(type: PlayType.direct, url: playUrl),
        client.site.api,
      );
    }
    if (directUrl) {
      DetailTrace.step('play-route', 'jar 直链经蜘蛛 playerContent flag=$flag');
    }

    Map<String, dynamic>? json;
    try {
      json = await client.playRaw(playUrl: playUrl, flag: flag);
    } catch (e) {
      if (!directUrl) rethrow;
      DetailTrace.step('play-fallback', 'jar playerContent 抛错回落直链: $e');
      return applyPlayRewrites(
        T4PlayResult(type: PlayType.direct, url: playUrl),
        client.site.api,
      );
    }
    if (json == null) {
      return T4PlayResult(type: PlayType.direct, url: playUrl);
    }

    debugPrint('[dr3diag] playRaw: $json');
    final jx = _intOf(json['jx']);
    final parse = _intOf(json['parse']);
    final url = _stringOf(json['url']) ?? _stringOf(json['play_url']) ?? '';
    final headers = _parseHeaders(json['headers'] ?? json['header']);
    final danmaku = _stringOf(json['danmaku']) ?? '';
    final js = _stringOf(json['js']);
    final parseExtra = _parseStringMap(json['parse_extra']);
    // jar 直链经蜘蛛后回空地址（无 url/urls 载荷）：回落集地址直链，
    // 不让蜘蛛的空返回把本来能播的直链变成嗅探/解析死路
    if (directUrl &&
        url.isEmpty &&
        json['url'] is! List &&
        json['urls'] is! List) {
      DetailTrace.step('play-fallback', 'jar playerContent 回空地址回落直链');
      return applyPlayRewrites(
        T4PlayResult(type: PlayType.direct, url: playUrl, headers: headers),
        client.site.api,
      );
    }
    // 源侧字幕下发（SUBTITLE-DESIGN.md §八 P2）：[{name,url,lang,format}]
    // 可选数组，缺失/形态不符解析为空表（服务端支持前零感）
    final subs = _parseSubs(json['subs']);
    // 音乐源直链附带件（drpyS lazy 返回，视频源恒缺省）：LRC 歌词原文 +
    // 单曲封面（pic，cover 为别名）。字符串外形态（对象等）忽略不崩
    final lrc = _stringOf(json['lrc']) ?? '';
    final pic = _stringOf(json['pic']) ?? _stringOf(json['cover']) ?? '';

    if (jx == 1) {
      // jx 解析：url 为待解析页/接口
      final direct = await ParserService.tryParse(url);
      if (direct != null) {
        // 解析产物不进磁盘缓存（2.1.27 收口口径：只缓存源站自声明的直链）
        return applyPlayRewrites(
          T4PlayResult(
            type: PlayType.direct,
            url: direct,
            headers: headers,
            danmakuUrl: danmaku,
          subs: subs,
          ),
          client.site.api,
          allowDiskCache: false,
        );
      }
      return T4PlayResult(
        type: PlayType.parse,
        parseUrl: ParserService.innerUrl(url) ?? url,
        headers: headers,
        danmakuUrl: danmaku,
          subs: subs,
        parseExtra: parseExtra,
      );
    }

    if (parse == 0) {
      // 直链：url 可能是 [名称,URL,名称,URL,...] 数组 → 多画质；
      // TVBox 形态（qjs/js 爬虫源）为独立 urls 键的同构扁平数组
      // music:// 前缀 = 音频直链显式声明（有的音乐源给直链加此前缀）：
      // 剥离后当音频直链，musicHint 标记随产物走音乐接管判定
      var musicHint = false;
      List<T4Quality>? qualities;
      if (url.contains('[') && json['url'] is List) {
        qualities = _parseQualities(json['url'] as List);
      } else if (json['urls'] is List) {
        qualities = _parseQualities(json['urls'] as List);
      }
      if (qualities != null && qualities.isNotEmpty) {
        var stripped = qualities;
        if (qualities.any((q) => q.url.startsWith('music://'))) {
          musicHint = true;
          stripped = [
            for (final q in qualities)
              q.url.startsWith('music://')
                  ? T4Quality(name: q.name, url: q.url.substring('music://'.length))
                  : q,
          ];
        }
        return applyPlayRewrites(
          T4PlayResult(
            type: PlayType.direct,
            qualities: stripped,
            url: stripped.first.url,
            headers: headers,
            danmakuUrl: danmaku,
          subs: subs,
            lrc: lrc,
            pic: pic,
            musicHint: musicHint,
          ),
          client.site.api,
        );
      }
      final (bareUrl, schemeHit) = _stripMusicScheme(url);
      if (schemeHit) musicHint = true;
      return applyPlayRewrites(
        T4PlayResult(
          type: PlayType.direct,
          url: bareUrl,
          headers: headers,
          danmakuUrl: danmaku,
          subs: subs,
          lrc: lrc,
          pic: pic,
          musicHint: musicHint,
        ),
        client.site.api,
      );
    }

    if (parse == 1) {
      // 正版平台页升级 jx（对齐 drpy2 引擎 tellIsJx 语义，2026-09-14）：
      // dr3 等不自带 tellIsJx 的引擎，对无 play 钩子源的正版页面直链
      // （如 drpy3 百忙无果的 mgtv 详情页）会以 parse:1 嗅探形态返回——
      // 嗅探正版 VIP 页永远拿不到流。url 非媒体直链后缀且命中官方平台
      // 域名（词边界）→ 升级走 jx 解析器池；drpy2 引擎已标 jx:1 的在此
      // 之前分流，不受影响
      final looksMedia = _mediaSuffixRe.hasMatch(url);
      debugPrint('[dr3diag] parse1: looksMedia=$looksMedia official=${OfficialPlatforms.matchFlag(url)}');
      if (!looksMedia && OfficialPlatforms.matchFlag(url) != null) {
        debugPrint('[dr3diag] jx upgrade, tryParse...');
        final direct = await ParserService.tryParse(url);
        debugPrint('[dr3diag] tryParse=${direct == null ? "null" : "hit"}');
        if (direct != null) {
          // 解析产物不进磁盘缓存（2.1.27 收口口径：只缓存源站自声明的直链）
          return applyPlayRewrites(
            T4PlayResult(
              type: PlayType.direct,
              url: direct,
              headers: headers,
              danmakuUrl: danmaku,
          subs: subs,
            ),
            client.site.api,
            allowDiskCache: false,
          );
        }
        return T4PlayResult(
          type: PlayType.parse,
          parseUrl: ParserService.innerUrl(url) ?? url,
          headers: headers,
          danmakuUrl: danmaku,
          subs: subs,
          parseExtra: parseExtra,
        );
      }
      return T4PlayResult(
        type: PlayType.sniff,
        url: url,
        headers: headers,
        danmakuUrl: danmaku,
          subs: subs,
        sniffScript: js,
        parseExtra: parseExtra,
      );
    }

    // 其他：当直链
    return applyPlayRewrites(
      T4PlayResult(
        type: PlayType.direct,
        url: url.isEmpty ? playUrl : url,
        headers: headers,
        danmakuUrl: danmaku,
          subs: subs,
      ),
      client.site.api,
    );
  }

  /// 直链快路径判定：http(s) + 已知媒体后缀。复用 [_mediaSuffixRe]
  /// （jx 升级判定同款「可直接播放的流地址」定义，不另起口径）。
  static bool _isDirectPlayUrl(String url) {
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return false;
    }
    return _mediaSuffixRe.hasMatch(url);
  }

  /// 需网页嗅探的显式前缀（源作者直接把网页地址塞给播放器）：剥前缀后的
  /// 页面交嗅探链拿直链。点播在 resolve 出口统一剥前缀 retag（direct 顺势
  /// 转 sniff，宿主既有嗅探分支自然接管）；电视由 LiveController 选址消费。
  /// 剥出来本身是媒体直链（.m3u8 等）时 webSniff 内部 isMediaUrl 短路直用
  static const List<String> sniffSchemes = ['webview://', 'video://'];

  /// 剥嗅探前缀：命中返回 (剥后地址, true)；裸域名补 https://
  static (String, bool) stripSniffScheme(String url) {
    for (final s in sniffSchemes) {
      if (url.length > s.length && url.startsWith(s)) {
        final bare = url.substring(s.length);
        return (bare.startsWith('http') ? bare : 'https://$bare', true);
      }
    }
    return (url, false);
  }

  /// novel:// / pics:// 识别（docs/reader/READER-DESIGN.md §3.1）：direct 且 url
  /// 前缀命中 → 改写 type（url 原样保留承载载荷，不参与代理/嗅探）
  static T4PlayResult _retagCustomScheme(T4PlayResult r) {
    // webview:// / video:// 显式嗅探标记：任意分支出口统一剥前缀；
    // direct 型顺势 retag 成 sniff。novel:// 等自有协议在后面判定不受影响
    final (bare, sniffHit) = stripSniffScheme(r.url);
    if (sniffHit) {
      r = r.copyWith(
        url: bare,
        type: r.type == PlayType.direct ? PlayType.sniff : null,
        qualities: [for (final q in r.qualities) _stripQualityScheme(q)],
      );
    }
    if (r.type == PlayType.direct) {
      if (r.url.startsWith('novel://')) {
        return r.copyWith(type: PlayType.novel);
      }
      if (r.url.startsWith('pics://')) {
        return r.copyWith(type: PlayType.pics);
      }
    }
    return r;
  }

  static T4Quality _stripQualityScheme(T4Quality q) {
    final (bare, hit) = stripSniffScheme(q.url);
    return hit ? T4Quality(name: q.name, url: bare) : q;
  }

  /// music:// 音频直链声明剥离：`music://<直链>` → (直链, 命中前缀)。
  /// 与 novel:// / pics:// 的区别：载荷是普通直链，剥离后仍是 direct，
  /// 前缀语义由 [T4PlayResult.musicHint] 携带（无后缀也走音乐接管）
  static (String, bool) _stripMusicScheme(String url) {
    if (url.startsWith('music://')) {
      return (url.substring('music://'.length), true);
    }
    return (url, false);
  }

  /// novel:// 载荷解析：去前缀 → 直接 jsonDecode；失败 → Uri.decodeFull
  /// 再 decode（兼容 URL 编码形态；DrPlayer 两处实现不一致，我方统一为
  /// 「先直接 parse、失败再 decode」宽松序，docs/reader/READER-DESIGN.md §1.1）。
  /// 仍失败抛 FormatException 走通用错误提示；content 允许为空串（渲染空态）
  static NovelChapterContent parseNovelPayload(String url) {
    final raw = url.substring('novel://'.length);
    for (final candidate in [raw, _decodeFullSafe(raw)]) {
      try {
        final decoded = JsonUtils.parse(candidate);
        if (decoded is Map) {
          return NovelChapterContent(
            title: decoded['title']?.toString() ?? '',
            content: decoded['content']?.toString() ?? '',
          );
        }
      } on FormatException {
        // 换下一种形态重试
      }
    }
    throw const FormatException('novel:// 载荷解析失败');
  }

  static String _decodeFullSafe(String raw) {
    try {
      return Uri.decodeFull(raw);
    } on FormatException {
      return raw;
    } on ArgumentError {
      // 裸 { } 等字符触发 Illegal percent encoding（非 FormatException）
      return raw;
    }
  }

  /// pics:// 载荷解析：&& 分隔的整话图片列表，逐张过防盗链尾缀解析，
  /// 并与 play headers 合并（单图 @尾缀优先，docs/reader/READER-DESIGN.md §1.2）
  static ComicChapterImages parsePicsPayload(
    String url, {
    Map<String, String> playHeaders = const {},
  }) {
    final raw = url.substring('pics://'.length);
    final images = <ComicImage>[];
    for (final item in raw.split('&&')) {
      var t = item.trim();
      if (t.isEmpty) continue;
      // 容错：个别源给每段都重复 pics:// 前缀，剥掉否则当路径加载失败
      if (t.startsWith('pics://')) t = t.substring('pics://'.length);
      final parsed = parseT4PicUrl(t);
      images.add(ComicImage(
        url: parsed.url,
        headers: parsed.headers.isEmpty
            ? playHeaders
            : {...playHeaders, ...parsed.headers},
      ));
    }
    return ComicChapterImages(title: '', images: images);
  }

  /// push:// 协议解析：找 push_agent → ac=detail&ids=`<content>` →
  /// 取第一线路第一集 → 走常规状态机。只递归一层（二层 push:// 直接报错）。
  /// 非 push:// 返回 null。
  Future<T4PlayResult?> resolvePush(String playUrl) async {
    if (!playUrl.startsWith('push://')) return null;
    final content = playUrl.substring('push://'.length);
    final agent = pushAgentFinder != null
        ? pushAgentFinder!()
        : SiteController.to.pushAgent;
    if (agent == null) {
      throw const PushAgentMissingException();
    }
    final agentClient = T4Client(agent);
    final vod = await agentClient.detail(content);
    String? firstUrl;
    for (final line in vod?.lines ?? const <T4PlayLine>[]) {
      if (line.episodes.isNotEmpty) {
        firstUrl = line.episodes.first.url;
        break;
      }
    }
    if (firstUrl == null || firstUrl.isEmpty) {
      throw const PushAgentMissingException('推送源未返回播放地址');
    }
    if (firstUrl.startsWith('push://')) {
      // 防环：只递归一层
      throw const PushAgentMissingException('推送地址嵌套过深（push:// 二层），暂不支持');
    }
    return resolve(playUrl: firstUrl);
  }

  /// 代理播放收口（docs/t4/PROXY-PLAY.md）：仅对 direct + http(s) 直链生效；
  /// 代理后 headers 不再注入播放器（代理服务端承担）。
  ///
  /// **本机资源主动豁免**（2026-10-17 用户要求）：本地文件（`file://` /
  /// 裸绝对路径）与网关 `/file` 转出的本机回环地址一律不包——远程代理模板
  /// 解析不到 127.0.0.1（发过去必失败），本地文件也不是 http 上游。
  /// 播放 URL 嵌账号密码（WebDAV 直链播放）→ 摘 userinfo 改
  /// Authorization 头：ExoPlayer 不会把 userinfo 变验证头、裸请求
  /// 被 401 打回（OK影视的 OkHttp 数据源自动带，本层同口径补齐）。
  /// 必须在三层收口最内层：fixad/directCache 包网关地址时 headers
  /// 随行、网关侧再带上游（网关侧亦有同口径兜底）。
  static T4PlayResult applyBasicAuth(T4PlayResult result) {
    if (!result.url.startsWith('http')) return result;
    final auth = withBasicAuthUrl(result.url);
    final qualities = <T4Quality>[];
    var changed = auth.headers != null;
    for (final q in result.qualities) {
      final qa = withBasicAuthUrl(q.url);
      if (qa.headers != null) changed = true;
      qualities.add(T4Quality(name: q.name, url: qa.url));
    }
    if (!changed) return result;
    return T4PlayResult(
      type: result.type,
      url: auth.url,
      qualities: qualities,
      headers: {...result.headers, ...?auth.headers},
      danmakuUrl: result.danmakuUrl,
      sniffScript: result.sniffScript,
      parseExtra: result.parseExtra,
      parseUrl: result.parseUrl,
      lrc: result.lrc,
      pic: result.pic,
      musicHint: result.musicHint,
      subs: result.subs,
      rawUrl: result.rawUrl ?? result.url,
      rawHeaders: result.rawHeaders ?? result.headers,
    );
  }

  static T4PlayResult applyProxy(T4PlayResult result, String siteApi) {
    if (!Pref.proxyPlayEnabled) return result;
    if (result.type != PlayType.direct) return result;
    if (isLocalOrLoopbackUrl(result.url)) return result;
    if (!result.url.startsWith('http')) return result;
    Uri origin;
    try {
      final parsed = Uri.parse(siteApi);
      if (!parsed.hasScheme ||
          (parsed.scheme != 'http' && parsed.scheme != 'https') ||
          parsed.host.isEmpty) {
        return result;
      }
      origin = parsed;
    } catch (_) {
      return result;
    }
    String b64(String s) => base64Url.encode(utf8.encode(s));
    String proxyUrl(String raw) => Pref.proxyPlayTemplate
        .replaceAll('{host}', origin.origin)
        .replaceAll('{url_b64}', b64(raw))
        .replaceAll('{headers_b64}', b64(jsonEncode(result.headers)))
        .replaceAll('{type}', _proxyTypeOf(raw));
    // 原始直链随结果存档（rawUrl/rawHeaders）：代理端点失效时宿主
    // 直连重试——代理污染是「某设备全部视频无法播」的实锤闭环
    return T4PlayResult(
      type: result.type,
      url: proxyUrl(result.url),
      qualities: [
        for (final q in result.qualities)
          T4Quality(name: q.name, url: proxyUrl(q.url)),
      ],
      headers: const {},
      danmakuUrl: result.danmakuUrl,
      lrc: result.lrc,
      pic: result.pic,
      musicHint: result.musicHint,
      subs: result.subs,
      rawUrl: result.url,
      rawHeaders: result.headers,
    );
  }

  static String _proxyTypeOf(String url) {
    final lower = url.toLowerCase().split('?').first;
    if (FixAdService.isM3u8Url(url)) return 'm3u8';
    if (lower.endsWith('.mp4')) return 'mp4';
    return 'other';
  }

  /// m3u8 智能去广告收口（docs/player/FIXAD-M3U8-DESIGN.md）：仅 direct +
  /// http 上游为显式 .m3u8 时，把播放 URL 包本机 `/fixad` 代理（qjs 跑
  /// fixAdM3u8Ai 清洗清单；路由侧任何失败 302 mediaProxy 透传，qjs 可用性
  /// 不在此判定）。**上游判定用改写前原始直链**——applyProxy 产出的代理
  /// URL 把真实地址编码进 base64 query、不含明文 .m3u8，按改写后 URL 判
  /// 会漏判。headers 保留注入播放器（与 applyProxy 清空不同：ts 分片仍由
  /// 播放器直连上游）。原始直链存档 rawUrl/rawHeaders 供内核 error 直连
  /// 自愈；已有 raw（applyProxy 已改写）不覆盖，保持指向最原始直链。
  static T4PlayResult applyFixAd(T4PlayResult result) {
    if (!Pref.m3u8FixAd) return result;
    if (result.type != PlayType.direct) return result;
    // 本机资源主动豁免（2026-10-17 用户要求）：
    // - 本地文件（file:// / 裸绝对路径）不是 http 上游，/fixad 拉不到，
    //   且本地清单的相对分片按本地目录解析，经网关/代理改基准必 404；
    // - 本机回环地址（/file、已改写过的 /mediaProxy 等）已是本机产物，
    //   再进 /fixad 只会多一跳。
    // 放在 http 判定之前显式表达（顺序无关，两道都有）
    if (isLocalOrLoopbackUrl(result.url)) return result;
    if (!result.url.startsWith('http')) return result;
    final port = LocalGatewayPort.value;
    if (port == null) return result; // 网关未起（理论不可达，兜底）
    final upstream = result.rawUrl ?? result.url;
    if (!FixAdService.isM3u8Url(upstream)) return result; // 非 m3u8 不动
    final newUrl = FixAdService.buildFixAdUrl(result.url, result.headers, port);
    // 完整构造复制（copyWith 无 rawUrl 参数；字段集与 applyProxy 同构，
    // 多保留 sniffScript/parseExtra/parseUrl 防 direct 分支意外携带丢失）
    return T4PlayResult(
      type: result.type,
      url: newUrl,
      qualities: [
        for (final q in result.qualities)
          T4Quality(
            name: q.name,
            // 上游已判 m3u8，qualities 理论同源——一律包（非 http 项跳过）
            url: q.url.startsWith('http')
                ? FixAdService.buildFixAdUrl(q.url, result.headers, port)
                : q.url,
          ),
      ],
      headers: result.headers,
      danmakuUrl: result.danmakuUrl,
      sniffScript: result.sniffScript,
      parseExtra: result.parseExtra,
      parseUrl: result.parseUrl,
      lrc: result.lrc,
      pic: result.pic,
      musicHint: result.musicHint,
      subs: result.subs,
      rawUrl: result.rawUrl ?? result.url,
      rawHeaders: result.rawHeaders ?? result.headers,
    );
  }

  /// 直链磁盘缓存准入（2.1.27）：单文件渐进式视频容器后缀。
  /// 仅 mp4/mkv/webm/avi/mov/m4v/flv——HLS（.m3u8）、DASH（.mpd）、音频
  /// （.mp3/.m4a/.aac）与分片（.ts）一律不进缓存；判定走改写前原始直链
  /// （rawUrl），代理/去广告改写后的地址不含明文后缀。无后缀地址（如
  /// `x.php?id=1`）也不进——与 2.1.2 直链快路径同口径。
  static bool isCacheableDirectLink(String url) {
    final path = url.toLowerCase().split('?').first.split('#').first;
    const exts = ['.mp4', '.mkv', '.webm', '.avi', '.mov', '.m4v', '.flv'];
    for (final e in exts) {
      if (path.endsWith(e)) return true;
    }
    return false;
  }

  /// 直链磁盘缓存收口（2.1.27）：仅 direct + http 上游为渐进式视频容器
  /// 时，把播放 URL 包本机 `/directCache` 代理（Range 分块落盘；路由侧
  /// 任何失败 302 回源直连，缓存永不阻断播放）。headers 保留注入播放器
  /// （与 applyProxy 清空不同：源站头同时编进网关 URL 供回源请求用）。
  /// 原始直链存档 rawUrl/rawHeaders 供内核 error 直连自愈；已有 raw
  /// （applyProxy 已改写）不覆盖，保持指向最原始直链。
  /// [allow] = false 时跳过（嗅探/jx 解析产物不进缓存的显式开关）。
  static T4PlayResult applyDirectCache(T4PlayResult result,
      {bool allow = true}) {
    if (!allow) return result;
    if (result.type != PlayType.direct) return result;
    if (result.musicHint) return result;
    // 本机资源主动豁免（与 applyFixAd 同理）：本地文件不是 http 上游，
    // 本机回环地址（/fixad、/file、已包过一次的 /directCache）再套一层
    // 零收益；回环判定同时挡住重复包裹（push 递归的二次改写）。
    if (isLocalOrLoopbackUrl(result.url)) return result;
    if (!result.url.startsWith('http')) return result;
    final port = LocalGatewayPort.value;
    if (port == null) return result; // 网关未起（理论不可达，兜底）
    final upstream = result.rawUrl ?? result.url;
    if (!isCacheableDirectLink(upstream)) return result;
    String wrap(String u) =>
        DirectLinkCache.buildCacheUrl(u, result.headers, port);
    // 完整构造复制（copyWith 无 rawUrl 参数；字段集与 applyFixAd 同构）
    return T4PlayResult(
      type: result.type,
      url: wrap(result.url),
      qualities: [
        for (final q in result.qualities)
          T4Quality(
            name: q.name,
            // 画质项无独立 rawUrl：按自身地址判定（代理改写后的画质项
            // 无明文后缀，自然跳过，仍走代理直连）
            url: q.url.startsWith('http') && isCacheableDirectLink(q.url)
                ? wrap(q.url)
                : q.url,
          ),
      ],
      headers: result.headers,
      danmakuUrl: result.danmakuUrl,
      sniffScript: result.sniffScript,
      parseExtra: result.parseExtra,
      parseUrl: result.parseUrl,
      lrc: result.lrc,
      pic: result.pic,
      musicHint: result.musicHint,
      subs: result.subs,
      rawUrl: result.rawUrl ?? result.url,
      rawHeaders: result.rawHeaders ?? result.headers,
    );
  }

  /// 播放 URL 三层收口（各 resolve 出口统一替换点）：applyProxy（远程
  /// 代理模板）在内、applyFixAd 居中、applyDirectCache 在外——顺序不可反，
  /// drpyS 服务端够不到本机 127.0.0.1，fixad 必须在 proxy 外；缓存最外，
  /// 因它按改写前 rawUrl 判定容器后缀、包改写后地址。三开关彼此独立，
  /// 各自短路。[allowDiskCache] = false 供嗅探/jx 解析产物调用点显式
  /// 关缓存（只缓存源站自声明的直链）。
  static T4PlayResult applyPlayRewrites(T4PlayResult result, String siteApi,
          {bool allowDiskCache = true}) =>
      applyDirectCache(applyFixAd(applyProxy(applyBasicAuth(result), siteApi)),
          allow: allowDiskCache);

  static List<T4Quality> _parseQualities(List raw) {
    final result = <T4Quality>[];
    for (var i = 0; i + 1 < raw.length; i += 2) {
      final name = raw[i]?.toString() ?? '';
      final url = raw[i + 1]?.toString() ?? '';
      if (url.isNotEmpty) {
        result.add(T4Quality(name: name, url: url));
      }
    }
    return result;
  }

  static Map<String, String> _parseHeaders(dynamic raw) =>
      _parseStringMap(raw) ?? const {};

  /// 源侧字幕数组解析（§八）：容错形态——元素非 Map / url 空的条目跳过
  static List<T4Sub> _parseSubs(dynamic raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map)
          T4Sub.fromMap(Map<String, dynamic>.from(item)),
    ].where((s) => s.url.isNotEmpty).toList();
  }

  static Map<String, String>? _parseStringMap(dynamic raw) {
    if (raw == null) return null;
    Map<String, dynamic>? map;
    if (raw is Map) {
      map = Map<String, dynamic>.from(raw);
    } else if (raw is String && raw.startsWith('{')) {
      try {
        map = JsonUtils.parseMap(raw);
      } catch (_) {
        return null;
      }
    }
    return map?.map((k, v) => MapEntry(k, v?.toString() ?? ''));
  }

  static int _intOf(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? -1;
    return -1;
  }

  static String? _stringOf(dynamic v) => v?.toString();
}

/// 直链探测结果：可用性 + HLS/DASH 格式判定（判不出为 null，内核
/// 回落既有推断）。isDash 供 Exo 选 DASH 媒体源（jar 蜘蛛经 proxy
/// 出的 DASH 清单无后缀，首字节 <MPD 终裁，2026-12-10 哔哩实锤链）
typedef StreamProbe = ({bool playable, bool? isHls, bool? isDash});

/// URL/Location 路径后缀判 HLS：.m3u8 → true；.flv/.ts/.mp4/.mpd/.ss →
/// false；其余 null。302/301 的 Location 优先于原 URL（跳转后才是真实
/// 形态，douyu 302→.flv 实锤）
bool? hlsBySuffix(String candidate) {
  final path = Uri.tryParse(candidate)?.path.toLowerCase() ?? '';
  if (path.endsWith('.m3u8')) return true;
  const nonHls = ['.flv', '.ts', '.mp4', '.mpd', '.ss'];
  for (final s in nonHls) {
    if (path.endsWith(s)) return false;
  }
  return null;
}

/// URL/Location 路径后缀判 DASH：.mpd → true；其余已知容器后缀 →
/// false；无特征 null（交 Content-Type/首字节终裁）
bool? dashBySuffix(String candidate) {
  final path = Uri.tryParse(candidate)?.path.toLowerCase() ?? '';
  if (path.endsWith('.mpd')) return true;
  const nonDash = ['.m3u8', '.flv', '.ts', '.mp4', '.ss'];
  for (final s in nonDash) {
    if (path.endsWith(s)) return false;
  }
  return null;
}

/// 响应首段文本的容器签名（纯函数，契约测试覆盖）：#EXTM3U → HLS；
/// XML 声明/注释后出现 <MPD → DASH。两者皆无返回双 null（判不出）。
({bool? isHls, bool? isDash}) sniffHeadKind(String head) {
  final t = head.trim();
  if (t.startsWith('#EXTM3U')) return (isHls: true, isDash: false);
  if (t.contains('<MPD')) return (isHls: false, isDash: true);
  return (isHls: null, isDash: null);
}

/// 直链探测（电视选址/内核格式自查共用）：HEAD 先行（快、零流量）；中转
/// 服务普遍拒绝 HEAD（douyu 代理 HEAD=404、GET=301→FLV 实锤）时回退 GET
/// 复核。可用性 = 首跳状态 <400（3xx 有 Location 即上游活着）；isHls 判定
/// 优先级（PLAYBACK-COMPAT-DESIGN §五）：① GET 首字节 #EXTM3U（Content-Type
/// 乱标兜底）② Location/URL 后缀 ③ Content-Type mpegurl ④ null 交内核
/// 既有推断 + 对立格式重试兜底。MPV/IJK 为 ffmpeg 自嗅探，提示对其无意义
Future<StreamProbe> probeStream(String url) async {
  // 短连接超时：探测跑在调用侧总闸（电视 5s）内，HEAD+GET 两跳要留余量
  const connTimeout = Duration(seconds: 3);

  Future<StreamProbe> getProbe() async {
    HttpClient? client;
    try {
      client = AppHttpClient.create(connectionTimeout: connTimeout);
      final req = await client.openUrl('GET', Uri.parse(url));
      // 探测只看首跳：默认跟随重定向会把 301/302 跟到目标域再判
      // （目标不可达即炸），而「有 30x 」本身就代表上游服务活着
      req.followRedirects = false;
      final resp = await req.close();
      final playable = resp.statusCode < 400;
      final loc = resp.headers.value('location') ?? url;
      var isHls = hlsBySuffix(loc);
      var isDash = dashBySuffix(loc);
      final ct = (resp.headers.value('content-type') ?? '').toLowerCase();
      if (isHls == null && ct.contains('mpegurl')) isHls = true;
      if (isDash == null && ct.contains('dash+xml')) isDash = true;
      // 首字节签名终裁（Content-Type/后缀都判不出时）：读首个 chunk 即断
      // （HLS 文本与 FLV 头均在首 chunk，电视无界流安全）
      if (playable && isHls == null && isDash == null) {
        final sniff = await _firstChunkSniff(resp);
        isHls = sniff.isHls;
        isDash = sniff.isDash;
      }
      return (playable: playable, isHls: isHls, isDash: isDash);
    } catch (_) {
      return (playable: false, isHls: null, isDash: null);
    } finally {
      client?.close(force: true);
    }
  }

  try {
    final client = AppHttpClient.create(connectionTimeout: connTimeout);
    final req = await client.openUrl('HEAD', Uri.parse(url));
    req.followRedirects = false;
    final resp = await req.close();
    // HEAD 响应不 drain（无 body 可收，等它反而挂）；force close 断连
    client.close(force: true);
    if (resp.statusCode < 400) {
      final loc = resp.headers.value('location') ?? url;
      var isHls = hlsBySuffix(loc);
      var isDash = dashBySuffix(loc);
      final ct = (resp.headers.value('content-type') ?? '').toLowerCase();
      if (isHls == null && ct.contains('mpegurl')) isHls = true;
      if (isDash == null && ct.contains('dash+xml')) isDash = true;
      // HEAD 无 body 读不到首字节——头/后缀能判的当场返回；判不出（乱标
      // 无后缀，恰是最需要内容判定的形态）落 GET 复核做首字节终裁
      if (isHls != null || isDash != null) {
        return (playable: true, isHls: isHls, isDash: isDash);
      }
    }
  } catch (_) {
    // 落到 GET 复核前不判死：连接层异常（非拒绝 HEAD）场景 GET 可能仍通
  }
  return getProbe();
}

/// 响应首 chunk 的容器签名（#EXTM3U / <MPD）：2s 无数据/读失败 =
/// 判不出（不影响可用性）
Future<({bool? isHls, bool? isDash})> _firstChunkSniff(
    HttpClientResponse resp) async {
  try {
    final head = await resp.first
        .then<List<int>?>((chunk) => chunk)
        .timeout(const Duration(seconds: 2), onTimeout: () => null);
    if (head == null) return (isHls: null, isDash: null);
    return sniffHeadKind(String.fromCharCodes(head));
  } catch (_) {
    return (isHls: null, isDash: null);
  }
}
