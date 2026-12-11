import 'dart:async' show Completer, Timer;
import 'dart:collection' show UnmodifiableListView;
import 'dart:convert' show LineSplitter, utf8;
import 'dart:typed_data' show Uint8List;

import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:ds_player/http/browser_ua.dart';
import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/t4/sniffer.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, kDebugMode, debugPrint;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

/// WebView 嗅探的 UI 编排层（docs/t4/SNIFFER-DESIGN.md）：
/// - Android/iOS : flutter_inappwebview 屏外嗅探视图（原生请求拦截 +
///   fetch/XHR 注入上报 + CF 挑战态展开；2026-10-12 换血前为
///   webview_flutter，全仓 WebView 引擎现唯一为 flutter_inappwebview）
/// - Windows     : flutter_inappwebview HeadlessInAppWebView（WebView2，不弹窗）
/// 纯逻辑（候选优先级/噪音/站点规则）在 [SnifferService]。
abstract final class SniffRunner {
  /// 前台（可交互）嗅探页使用的注入钩子（2026-10-17 实验室前台嗅探）：
  /// 与 [_SniffRunnerViewState._pageHooksJs] **同源但刻意不同**——
  ///
  /// - **不静音、不自动暂停媒体**：前台是真人看着页面，站长给播放器加了
  ///   加密/手势解锁的站需要用户自己判断「画面出来了没」，自动静音会让人
  ///   误以为没加载出来。
  /// - **不自动点击播放器**：前台的核心价值就是「手动点一次才触发资源
  ///   加载」（用户实锤场景），自动点会替用户做决定且常常点错元素。
  /// - 其余（fetch/XHR/setAttribute 上报、DOM 扫描、player_aaaa 解密、
  ///   DSINFO 诊断）与后台版一致；改动两份时需同步（后台版在同文件
  ///   `_SniffRunnerViewState._pageHooksJs`）。
  static const String foregroundHooksJs = r'''
(function(){
  var report=function(u){ if(u){ try{ console.log('DSSNIFFER '+String(u)); }catch(e){} } };
  var of=window.fetch;
  if(of){ window.fetch=function(){ try{ var a=arguments[0]; report(a && (a.url||a)); }catch(e){} return of.apply(this,arguments); }; }
  var ox=XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open=function(m,u){ try{ report(u); }catch(e){} return ox.apply(this,arguments); };
  var os=HTMLMediaElement.prototype.setAttribute;
  HTMLMediaElement.prototype.setAttribute=function(n,v){ try{ if((n==='src'||n==='data-src')&&v) report(v); }catch(e){} return os.apply(this,arguments); };
  // DOM/脚本媒体 URL 扫描（用户点过播放后再跑才有内容；定期重扫覆盖懒加载）
  function dsScan(){
    try{
      var info2=function(k){ try{ console.log('DSINFO '+k); }catch(e){} };
      var html=document.documentElement.innerHTML||'';
      info2('title='+document.title+' href='+location.href+' len='+html.length+
        ' iframes='+document.querySelectorAll('iframe').length+
        ' videos='+document.querySelectorAll('video').length+
        ' paaaa='+(/player_aaaa/.test(html)?'y':'n')+
        ' scripts='+document.querySelectorAll('script').length);
      var found={};
      var els=document.querySelectorAll('video,source,audio');
      for(var i=0;i<els.length;i++){
        var e=els[i];
        var u=e.currentSrc||e.src||e.getAttribute('data-src')||'';
        if(u&&/^https?:/.test(u)) found[u]=1;
      }
      var frs=document.querySelectorAll('iframe');
      for(var fi=0;fi<frs.length;fi++){
        var fs=frs[fi].src||frs[fi].getAttribute('src')||'';
        if(fs&&/^https?:/.test(fs)){ try{ console.log('DSFRAME '+fs); }catch(e){} }
      }
      var re=/(?:https?:)?\/\/[^\s"'<>()\\]+?\.(?:m3u8|mp4|flv|mkv)(?:\?[^\s"'<>()\\]*)?/gi;
      var m;
      while((m=re.exec(html))!==null) found[m[0]]=1;
      for(var k in found) report(k);
    }catch(e){}
  }
  setTimeout(dsScan,800);
  setTimeout(dsScan,3000);
  setInterval(dsScan,4000);
  // 苹果 CMS player_aaaa 解密直取（与后台版同构）
  function dsBoost(){
    try{
      var html=document.documentElement.innerHTML||'';
      var m=html.match(/player_aaaa\s*=\s*(\{[\s\S]{5,800}?\})\s*[,;<]/);
      if(m){
        try{
          var cfg=JSON.parse(m[1].replace(/,\s*}/g,'}'));
          var u=String(cfg.url||'');
          var enc=cfg.encrypt;
          if(u){
            if(enc===1){ try{ u=unescape(u); }catch(e){} }
            else if(enc===2){
              try{ u=decodeURIComponent(atob(u)); }catch(e){ try{ u=atob(u); }catch(e2){} }
            }
            if(u.indexOf('.m3u8')>=0||u.indexOf('.mp4')>=0||/^https?:\/\//.test(u)){
              if(u.indexOf('//')===0) u='https:'+u;
              else if(u.indexOf('/')===0) u=location.origin+u;
              if(/^https?:\/\//.test(u)) report(u);
            }
          }
        }catch(e){}
      }
    }catch(e){}
  }
  dsBoost();
  setTimeout(dsBoost,1200);
  setTimeout(dsBoost,4000);
})();
''';

  /// WebView 嗅探入口。null = 用户取消/平台不支持。
  /// [headers] 附加到首载请求（解析站 Referer 等）；其中 User-Agent 提取为
  /// WebView 全局 UA（jx web 型解析适配：部分解析站无正确 UA/Referer 不出直链）
  static Future<SniffOutcome?> webSniff(
    String pageUrl, {
    int timeoutMs = 15000,
    String? siteKey,
    List<String>? customRules,
    Map<String, String> headers = const {},

    /// 超时后自动重试一轮（播放链韧性设计，弱网偶发故障自愈——U酷
    /// CONNECTION_RESET 实锤靠它救回）。false = 超时即停（嗅探测试等
    /// 主动诊断场景：总时长 = 超时值，不翻倍）
    bool autoRetry = true,
  }) async {
    if (pageUrl.isEmpty) return null;
    // 站内标识（如 song_xxx$歌手$封面 的复合串）不可嗅探：没有可加载的网页，
    // 直接 loadRequest 会在 Uri.parse 抛 Missing scheme 且发生在 initState
    // （mount 阶段），整页红屏——曾致音乐源点歌即白屏
    if (!pageUrl.startsWith('http')) return null;
    // 部分 parse=1 的 url 本身就是直链——但带壳参数（?url=<http…>）的即使
    // 路径长得像媒体（api.ukubf.com/m3u8/?url=… 实锤：/m3u8/ 路径命中
    // m3u8 特征，实际返回 text/html 转换器壳页）也不能短路当流，必须走
    // 剥壳链探测
    if (SnifferService.unwrapShellTargets(pageUrl).isEmpty &&
        SnifferService.isMediaUrl(pageUrl)) {
      return SniffOutcome.hit(pageUrl);
    }
    // 壳解析页剥壳（?url=<目标> 形态）：探测目标类型排出加载队列——
    // HTML 播放页优先（壳页常把播放页当 m3u8 喂 hls.js 必失败，真实流
    // 请求永不发出）、原壳页垫底兜底；探测即媒体则直接命中
    final plan = await _planTargets(pageUrl);
    if (plan.directHit != null) return SniffOutcome.hit(plan.directHit!);
    if (kIsWeb ||
        !(defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS)) {
      // Windows：HeadlessInAppWebView（WebView2）；无遮罩页，直接后台跑
      if (defaultTargetPlatform == TargetPlatform.windows) {
        return _windowsSniff(pageUrl, timeoutMs, customRules, headers,
            targets: plan.loadQueue);
      }
      if (kDebugMode) {
        debugPrint('[sniffer] platform without webview: $pageUrl');
      }
      return null;
    }

    final context = SnifferService.navigatorKey.currentContext;
    if (context == null || !context.mounted) return null;

    // 无感嗅探（docs/t4/SNIFFER-DESIGN.md）：WebView 挂在屏外 Overlay，
    // 页面照常加载/拦截请求，用户只看到播放器区域的解析 loading；
    // 屏外平移与挑战态展开由 _SniffRunnerView 内部自管（CF 五秒盾时
    // 展开成可见全屏让用户过盾）
    final overlay = Overlay.of(context, rootOverlay: true);
    final completer = Completer<SniffOutcome?>();
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => Positioned.fill(
        child: _SniffRunnerView(
          targets: plan.loadQueue,
          timeoutMs: timeoutMs,
          customRules: customRules ?? SnifferService.rulesFor(siteKey),
          headers: headers,
          autoRetry: autoRetry,
          onDone: (outcome) {
            if (!completer.isCompleted) completer.complete(outcome);
          },
        ),
      ),
    );
    overlay.insert(entry);
    try {
      final outcome = await completer.future;
      if (kDebugMode) {
        debugPrint('[sniffer] $outcome: $pageUrl');
      }
      return outcome;
    } finally {
      entry.remove();
    }
  }

  /// 剥壳探测结果：[loadQueue] 依次加载的页面队列；[directHit] 探测即
  /// 媒体类型（Content-Type mpegurl/video/*）时直接命中，免 WebView。
  static const _sniffPlanTimeout = Duration(milliseconds: 2500);

  static Future<({List<String> loadQueue, String? directHit})> _planTargets(
    String pageUrl,
  ) async {
    final unwrapped = SnifferService.unwrapShellTargets(pageUrl);
    if (unwrapped.isEmpty) return (loadQueue: [pageUrl], directHit: null);
    // 逐目标短超时探测（fail-open：探测失败不阻塞嗅探，目标垫底）
    final pages = <String>[];
    for (final target in unwrapped) {
      final kind = await _probeKind(target);
      switch (kind) {
        case _TargetKind.media:
          return (loadQueue: [pageUrl], directHit: target);
        case _TargetKind.player:
          pages.add(target);
        case _TargetKind.unknown:
          break; // 未知不进队列：探测不出类型的剥壳目标加载意义不明
      }
    }
    // 播放页优先 + 原壳页垫底（保持去重）
    final queue = [...pages, pageUrl];
    return (
      loadQueue: queue.whereType<String>().toSet().toList(),
      directHit: null
    );
  }

  static Future<_TargetKind> _probeKind(String url) async {
    try {
      final client = AppHttpClient.create(connectionTimeout: _sniffPlanTimeout);
      final auth = withBasicAuthUrl(url);
      final req = await client
          .openUrl('GET', Uri.parse(auth.url))
          .timeout(_sniffPlanTimeout);
      auth.headers?.forEach(req.headers.set);
      req.followRedirects = true;
      final resp = await req.close().timeout(_sniffPlanTimeout);
      final ct = (resp.headers.value('content-type') ?? '').toLowerCase();
      final disposition =
          (resp.headers.value('content-disposition') ?? '').toLowerCase();
      client.close();
      if (ct.contains('mpegurl') || ct.startsWith('video/')) {
        return _TargetKind.media;
      }
      // pup-sniffer 同款：无后缀下载流 + disposition 提示媒体名 = 真流
      if (ct.contains('octet-stream') &&
          (disposition.contains('.m3u8') || disposition.contains('.mp4'))) {
        return _TargetKind.media;
      }
      if (ct.contains('html')) return _TargetKind.player;
      return _TargetKind.unknown;
    } catch (_) {
      return _TargetKind.unknown;
    }
  }

  /// raw 池无后缀 URL 的 Content-Type 探测兜底（pup-sniffer HEAD 校验的
  /// GET 移动版——大量 CDN 拒 HEAD，memory：电视 HEAD 误杀案）：候选为空
  /// 时对上报过的无特征 URL 逐个探测，命中返回该 URL。
  static Future<String?> probeRawPool(
    List<String> rawPool, {
    int max = 12,
    Map<String, String> headers = const {},
  }) async {
    // 探测面放宽（2026-12-10 trace_180 定罪：奇奇/优酷嗅探全空——
    // 清单 URL 无 m3u8 字样落 rawPool，原只探前 3 条且只认
    // Content-Type，清单被漏掉）：跳过资源类 URL、探到 12 条，
    // Content-Type 认媒体或正文首行 #EXTM3U 任一命中即算清单。
    var probed = 0;
    for (final url in rawPool) {
      if (probed >= max) break;
      if (SnifferService.looksLikeAsset(url)) continue;
      // 分片永不作命中（与 priorityOf 同策）：分片 Content-Type 是
      // video/mp2t，_probeKind 会判 media——探到分片就返回等于把
      // 「30 秒错播」从候选路搬到探测路，必须先跳过
      final path = url.toLowerCase().split('#').first.split('?').first;
      if (path.endsWith('.ts') || path.endsWith('.m4s')) continue;
      probed++;
      final kind = await _probeKind(url);
      if (kind == _TargetKind.media) {
        DetailTrace.line('sniff-probe', 'hit kind=media $url');
        return url;
      }
      if (await validateM3u8(url) == true) {
        DetailTrace.line('sniff-probe', 'hit kind=m3u8 $url');
        return url;
      }
      // 裸验败再带页面 referer 复验（真防盗链清单裸验 403，
      // 与 settleBest 同策；反 referer 流裸验已过不会走到这）
      if (headers.isNotEmpty &&
          await validateM3u8(url, headers: headers) == true) {
        DetailTrace.line('sniff-probe', 'hit kind=m3u8-ref $url');
        return url;
      }
      DetailTrace.line('sniff-probe', 'miss kind=$kind $url');
    }
    DetailTrace.line(
        'sniff-probe', 'none probed=$probed raw=${rawPool.length}');
    return null;
  }

  /// 候选结算共享（Android/Windows 同语义）：按优先级逐个验证取首个
  /// 可播——m3u8 走 #EXTM3U 首行校验；其余直链做轻量 Content-Type 探测，
  /// 明确 text/html 判假丢弃（dsScan 文本提取的示例链接/服务器回退页）。
  ///
  /// referer 验证式注入（2026-10-11 xhscdn 分片实锤矩阵：裸 200 /
  /// UA 200 / **referer 403**——部分 CDN 反向防盗链拒外站 referer，
  /// 默认注入反而必挂）：裸验可播**不注 referer**；裸验被拒（403/401）
  /// 才带 [refererOf] 复验，过则注入——真防盗链流与反 referer 流两全。
  /// 探测超时/错误 fail-open 不阻断（网络抖动不误杀真候选）。
  static Future<({String url, Map<String, String> headers})?> settleBest(
    CandidateCollector collector, {
    Future<Map<String, String>> Function()? refererOf,
  }) async {
    for (final candidate in collector.bestFirst()) {
      final lower = candidate.toLowerCase();
      if (SnifferService.looksLikeAsset(candidate)) {
        continue; // 资源后缀（js/css/图片等）永不命中——U酷实锤回归防线
      }
      if (lower.contains('.m3u8')) {
        final bare = await validateM3u8(candidate);
        if (bare == true) {
          return (url: candidate, headers: const <String, String>{});
        }
        if (bare == false) {
          // 清单级校验失败二义：非 m3u8 内容（假地址弃）或 403（真防盗链
          // ——带 referer 复验）
          final refHeaders =
              refererOf != null ? await refererOf() : const <String, String>{};
          if (refHeaders.isNotEmpty &&
              await validateM3u8(candidate, headers: refHeaders) == true) {
            return (url: candidate, headers: refHeaders);
          }
          continue; // 假地址或复验仍败 → 下一候选
        }
        // null（超时）→ fail-open 命中，不注 referer
        return (url: candidate, headers: const <String, String>{});
      }
      final probe = await _probeContentType(candidate);
      switch (probe) {
        case _ProbeCt.html:
          continue; // 假地址弃
        case _ProbeCt.media:
        case _ProbeCt.other:
          return (url: candidate, headers: const <String, String>{});
        case _ProbeCt.refused:
          final refHeaders = refererOf != null
              ? await refererOf()
              : const <String, String>{};
          if (refHeaders.isNotEmpty &&
              await _probeContentType(candidate, headers: refHeaders) ==
                  _ProbeCt.media) {
            return (url: candidate, headers: refHeaders);
          }
          continue;
        case null:
          return (
            url: candidate,
            headers: const <String, String>{},
          ); // 超时 fail-open
      }
    }
    return null;
  }

  /// 轻量 Content-Type 探测（只读响应头；null=超时/网络错误 fail-open；
  /// refused=403/401 等明确拒绝——防盗链信号，触发带 referer 复验）
  static Future<_ProbeCt?> _probeContentType(String url,
      {Map<String, String> headers = const {}}) async {
    const t = Duration(milliseconds: 800);
    try {
      final client = AppHttpClient.create(connectionTimeout: t);
      final auth = withBasicAuthUrl(url);
      final req = await client.openUrl('GET', Uri.parse(auth.url)).timeout(t);
      req.followRedirects = true;
      auth.headers?.forEach(req.headers.set);
      headers.forEach(req.headers.set);
      final resp = await req.close().timeout(t);
      final status = resp.statusCode;
      final ct = (resp.headers.value('content-type') ?? '').toLowerCase();
      client.close();
      if (status == 403 || status == 401) return _ProbeCt.refused;
      return ct.contains('html')
          ? _ProbeCt.html
          : ct.startsWith('video/') || ct.contains('mpegurl')
              ? _ProbeCt.media
              : _ProbeCt.other;
    } catch (_) {
      return null;
    }
  }

  /// WebView 当前页 URL 作 referer（pup-sniffer 同款语义：候选流的
  /// Referer 就是发起请求的播放页自身——防盗链流命中后直接可播）。
  /// 公开供前台嗅探页（lab_sniff_page）复用。
  static Future<Map<String, String>> refererOf(
      Future<dynamic> Function() eval) async {
    try {
      final r = await eval().timeout(const Duration(milliseconds: 600));
      var href = r?.toString() ?? '';
      // Android 返回带引号字符串形态，Windows 可能返回裸值
      if (href.startsWith('"') && href.endsWith('"')) {
        href = href.substring(1, href.length - 1);
      }
      if (href.startsWith('http')) return {'referer': href};
    } catch (_) {}
    return const {};
  }

  /// Windows headless 嗅探（WebView2 运行时缺失 → snackbar 提示 + null）
  static Future<SniffOutcome?> _windowsSniff(
    String pageUrl,
    int timeoutMs,
    List<String>? customRules,
    Map<String, String> headers, {
    List<String> targets = const [],
  }) async {
    final ua = SniffRunner.headerValueOf(headers, 'user-agent');
    final rest = <String, String>{
      for (final e in headers.entries)
        if (e.key.toLowerCase() != 'user-agent') e.key: e.value,
    };
    final collector = CandidateCollector(customRules: customRules ?? const []);
    // 全局规则（host 匹配的 include/exclude + script）Windows 同样生效
    final entryUrl = targets.isNotEmpty ? targets.first : pageUrl;
    collector.setPage(entryUrl);
    final globalScripts = SnifferService.mergedGlobalRules(entryUrl).scripts;
    iaw.HeadlessInAppWebView? headless;
    try {
      headless = iaw.HeadlessInAppWebView(
        initialSettings: iaw.InAppWebViewSettings(
          userAgent: ua ?? BrowserUa.winChrome,
          transparentBackground: true,
          // 嗅探页禁自动播放（headless 无用户手势，自动播视频会出声骚扰）
          mediaPlaybackRequiresUserGesture: true,
          // 混合内容放行（2026-10-11）：https 播放页里的 http 流不被
          // WebView2 默认策略拦截；第三方 cookie iaw 默认已开
          //（thirdPartyCookiesEnabled=true）
          mixedContentMode:
              iaw.MixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,
        ),
        shouldOverrideUrlLoading: (controller, action) {
          _check(collector, action.request.url?.toString() ?? '');
          return Future.value(iaw.NavigationActionPolicy.ALLOW);
        },
        onLoadResource: (controller, resource) {
          _check(collector, resource.url?.toString() ?? '');
        },
        onConsoleMessage: (controller, msg) {
          if (msg.message.startsWith('DSSNIFFER ')) {
            _check(collector, msg.message.substring(10));
          }
        },
        onLoadStop: (controller, _) {
          controller.evaluateJavascript(source: _jsHooks);
          for (final js in globalScripts) {
            controller.evaluateJavascript(source: js);
          }
        },
      );
      await headless.run();
      await headless.webViewController?.loadData(
        data: '<html><body></body></html>',
        mimeType: 'text/html',
      );
      await headless.webViewController
          ?.loadUrl(urlRequest: iaw.URLRequest(
              url: iaw.WebUri(targets.isNotEmpty ? targets.first : pageUrl),
              headers: rest));

      // 收集循环：窗口期取最优
      final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
      while (DateTime.now().isBefore(deadline)) {
        await Future.delayed(const Duration(milliseconds: 150));
        final hit = await _settle(collector);
        if (hit != null) {
          // 不注 referer（反 referer CDN 实锤，与 Android customHit 同策）
          return SniffOutcome.hit(hit);
        }
      }
      // 预算耗尽仍有候选 → 直接取最优（与 Android 路径同语义：
      // 此前超时即弃，超时值 ≤ 收集窗时到手候选被白白作废）
      final last = await _settle(collector, force: true);
      if (last != null) {
        return SniffOutcome.hit(last);
      }
      // raw 池兜底（无后缀流 Content-Type 探测，与 Android 同款）
      if (collector.rawPool.isNotEmpty) {
        final probed = await probeRawPool(collector.rawPool);
        if (probed != null) return SniffOutcome.hit(probed);
      }
      return null;
    } catch (e) {
      if (kDebugMode) debugPrint('[sniffer] windows sniff failed: $e');
      SmartDialog.showToast('嗅探不可用：需要 WebView2 运行时，或该链接无法解析');
      return null;
    } finally {
      try {
        await headless?.dispose();
      } catch (_) {}
    }
  }

  /// 自定义规则即时命中 → m3u8 首选；否则需等 1.5s 收集窗。
  /// [force] 跳过收集窗等待（超时预算耗尽时用）
  static Future<String?> _settle(
    CandidateCollector collector, {
    bool force = false,
  }) async {
    final custom = collector.customHit;
    if (custom != null) return custom;
    if (!force && !collector.windowElapsed) return null;
    // 与 Android 同语义：m3u8 #EXTM3U + 直链假地址过滤 + referer 验证式
    // 注入（settleBest）；Windows headless 无页面 referer 可取，仅裸验
    final best = await settleBest(collector);
    return best?.url;
  }

  static void _check(CandidateCollector collector, String url) {
    if (url.isEmpty) return;
    collector.add(url);
  }

  /// 大小写不敏感取 header 值（解析器 p.header 的 UA 键写法不统一）
  static String? headerValueOf(Map<String, String> headers, String name) {
    for (final e in headers.entries) {
      if (e.key.toLowerCase() == name) return e.value;
    }
    return null;
  }

  /// fetch/XHR/media setAttribute 注入钩子（headless 用 console 上报）
  static const String _jsHooks = '''
(function(){
  var report=function(u){ if(u) DSSNIFFER_PROXY && console.log('DSSNIFFER ' + String(u)); };
  var of=window.fetch;
  if(of){ window.fetch=function(){ try{ var a=arguments[0]; report(a && (a.url||a)); }catch(e){} return of.apply(this,arguments); }; }
  var ox=XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open=function(m,u){ try{ report(u); }catch(e){} return ox.apply(this,arguments); };
  var os=HTMLMediaElement.prototype.setAttribute;
  HTMLMediaElement.prototype.setAttribute=function(n,v){ try{ if((n==='src'||n==='data-src')&&v) report(v); }catch(e){} return os.apply(this,arguments); };
  // DOM/脚本媒体 URL 扫描兜底（与 Android _injectHooks 的 dsScan 同构）
  function dsScan(){
    try{
      var found={};
      var els=document.querySelectorAll('video,source,audio');
      for(var i=0;i<els.length;i++){
        var e=els[i];
        var u=e.currentSrc||e.src||e.getAttribute('data-src')||'';
        if(u&&/^https?:/.test(u)) found[u]=1;
      }
      // iframe src 单独走 DSFRAME 通道（候选池不收 html 页——超时零候选
      // 时由 runner 提升为主文档加载，注入钩子才覆盖得到）
      var frs=document.querySelectorAll('iframe');
      for(var fi=0;fi<frs.length;fi++){
        var fs=frs[fi].src||frs[fi].getAttribute('src')||'';
        if(fs&&/^https?:/.test(fs)){ try{ console.log('DSFRAME '+fs); }catch(e){} }
      }
      var html=document.documentElement.innerHTML||'';
      var re=/https?:\\/\\/[^\\s"'<>()\\\\]+?\\.(?:m3u8|mp4|flv|mkv)(?:\\?[^\\s"'<>()\\\\]*)?/gi;
      var m;
      while((m=re.exec(html))!==null) found[m[0]]=1;
      for(var k in found) report(k);
    }catch(e){}
  }
  setTimeout(dsScan,800);
  setTimeout(dsScan,3000);
  setInterval(dsScan,4000);
  // 苹果 CMS player_aaaa 解密 + 懒播放触发（与 Android _injectHooks 的
  // dsBoost 同构，改动需双端同步；本处在 dart 三引号字符串内，正则
  // 反斜杠双写）
  function dsBoost(){
    try{
      var html=document.documentElement.innerHTML||'';
      var m=html.match(/player_aaaa\\s*=\\s*(\\{[\\s\\S]{5,800}?\\})\\s*[,;<]/);
      if(m){
        try{
          var cfg=JSON.parse(m[1].replace(/,\\s*}/g,'}'));
          var u=String(cfg.url||'');
          var enc=cfg.encrypt;
          if(u){
            if(enc===1){ try{ u=unescape(u); }catch(e){} }
            else if(enc===2){
              try{ u=decodeURIComponent(atob(u)); }catch(e){ try{ u=atob(u); }catch(e2){} }
            }
            if(u.indexOf('.m3u8')>=0||u.indexOf('.mp4')>=0||/^https?:\\/\\//.test(u)){
              if(u.indexOf('//')===0) u='https:'+u;
              else if(u.indexOf('/')===0) u=location.origin+u;
              if(/^https?:\\/\\//.test(u)) report(u);
            }
          }
        }catch(e){}
      }
    }catch(e){}
    try{
      var b=document.querySelector('.dplayer-play-icon,#dplayer,.vjs-big-play-button,#video,.MacPlayer,[class*="play-btn"],button.play,#play');
      if(b){ try{ b.click(); }catch(e){} }
      var vs=document.querySelectorAll('video');
      for(var i=0;i<vs.length;i++){
        try{ vs[i].muted=true; var p=vs[i].play(); if(p&&p.catch) p.catch(function(){}); }catch(e){}
      }
    }catch(e){}
  }
  dsBoost();
  setTimeout(dsBoost,1200);
})();
''';
}

/// 剥壳目标的探测类型
enum _TargetKind { media, player, unknown }

/// 直链候选 Content-Type 探测结果（refused=403/401 防盗链信号）
enum _ProbeCt { html, media, other, refused }

/// 嗅探页结果：命中 / 用户取消 / 换线路。
/// [headers] 命中时携带播放防盗链头（referer=嗅探时 WebView 所在页面，
/// pup-sniffer 同款语义：候选流的 Referer 就是播放页自身）。
class SniffOutcome {
  final String? url;
  final bool switchLine;
  final Map<String, String> headers;

  const SniffOutcome._(this.url, this.switchLine, this.headers);

  factory SniffOutcome.hit(String url, {Map<String, String> headers = const {}}) =>
      SniffOutcome._(url, false, headers);
  static const cancelled = SniffOutcome._(null, false, {});
  static const lineSwitch = SniffOutcome._(null, true, {});

  bool get isHit => url != null;

  @override
  String toString() => isHit
      ? 'hit(${url!.substring(0, url!.length.clamp(0, 60))})'
      : switchLine
          ? 'switchLine'
          : 'cancelled';
}

/// 候选收集器：自定义规则即时命中；内置特征走首命中后 1.5s 收集窗，
/// 取优先级最高（同级取最后出现，正片通常后到）。
/// rawPool：上报过但不匹配内置特征的 URL（无后缀流线索）——候选为空
/// 时由调用方做 Content-Type 探测兜底（pup-sniffer HEAD 校验同款语义）。
class CandidateCollector {
  CandidateCollector({this.customRules = const [], this.windowMs = 1500});

  final List<String> customRules;
  final int windowMs;

  final List<String> candidates = [];
  final List<String> rawPool = [];
  Timer? _window;
  String? _customHit;

  /// 站点自定义规则命中（任一命中即取）
  String? get customHit => _customHit;

  /// 收集窗是否已结束
  bool get windowElapsed => _window == null;

  // 全局规则（host 匹配）：换页时刷新（setPage）
  String _pageUrl = '';
  List<String> _globalIncludes = const [];
  List<String> _globalExcludes = const [];

  /// 声明当前加载页（多目标队列换页/帧提升时调用）——刷新按域名
  /// 命中的全局规则三件套（script 由 runner 自取）
  void setPage(String pageUrl) {
    if (pageUrl == _pageUrl) return;
    _pageUrl = pageUrl;
    final g = SnifferService.mergedGlobalRules(pageUrl);
    _globalIncludes = g.includes;
    _globalExcludes = g.excludes;
  }

  void add(String url) {
    if (url.isEmpty) return;
    // 自定义规则优先（任一命中即取；对齐 pup-sniffer mi 标志=不区分大小写）
    if (_customHit == null) {
      for (final pattern in customRules) {
        try {
          if (RegExp(pattern, caseSensitive: false).hasMatch(url)) {
            _customHit = url;
            return;
          }
        } catch (_) {
          // 非法正则跳过（设置页有即时校验）
        }
      }
    }
    // 全局规则链：exclude 命中即弃 → include 命中直收
    //（对齐 customHit 语义：立即结算，不走收集窗）
    if (_globalExcludes.any((p) => SnifferService.containsOrRegex(url, p))) {
      return;
    }
    if (_customHit == null &&
        _globalIncludes.any((p) => SnifferService.containsOrRegex(url, p))) {
      _customHit = url;
      return;
    }
    if (candidates.contains(url)) return;
    if (SnifferService.isNoise(url)) return;
    final priority = SnifferService.priorityOf(url);
    if (priority > 0) {
      candidates.add(url);
      // 首个命中开收集窗
      _window ??= Timer(Duration(milliseconds: windowMs), () {
        _window = null;
      });
    } else if (url.startsWith('http') &&
        rawPool.length < 30 &&
        !rawPool.contains(url)) {
      rawPool.add(url);
    }
  }

  /// 取最优候选；m3u8 交给调用方做可选校验。
  /// 排序键：优先级高者胜，同级取最后出现（正片通常后到）——
  /// 显式带下标比较，不靠 sort 稳定性（Dart sort 不稳定，
  /// 同级次序无保证，2026-12-10 拔刺定罪顺手修）。
  List<String> _ranked() {
    final indexed = candidates.indexed.toList()
      ..sort((a, b) {
        final pa = SnifferService.priorityOf(a.$2);
        final pb = SnifferService.priorityOf(b.$2);
        if (pa != pb) return pb.compareTo(pa);
        return b.$1.compareTo(a.$1);
      });
    return [for (final e in indexed) e.$2];
  }

  String? best() {
    if (candidates.isEmpty) return null;
    return _ranked().first;
  }

  /// 最优候选序列（校验失败时逐个回退）
  List<String> bestFirst() => _ranked();

  void dispose() {
    _window?.cancel();
    _window = null;
  }
}

/// m3u8 首行校验（#EXTM3U）：true=合法 false=非 m3u8 null=超时（放弃校验直接用）
Future<bool?> validateM3u8(
  String url, {
  Duration timeout = const Duration(milliseconds: 500),
  Map<String, String> headers = const {},
}) async {
  try {
    final client = AppHttpClient.create(connectionTimeout: timeout);
    final auth = withBasicAuthUrl(url);
    final req = await client
        .openUrl('GET', Uri.parse(auth.url))
        .timeout(timeout);
    req.followRedirects = true;
    auth.headers?.forEach(req.headers.set);
    headers.forEach(req.headers.set);
    final resp = await req.close().timeout(timeout);
    final firstLine = await utf8.decoder
        .bind(resp)
        .transform(const LineSplitter())
        .first
        .timeout(timeout);
    client.close();
    return firstLine.trim().startsWith('#EXTM3U');
  } catch (_) {
    return null;
  }
}

/// 嗅探页：WebView 在下层，用户看到的是沉浸遮罩
/// （「正在解析播放地址…」+ 候选计数 + 取消）；超时自动重试 1 次后转手动。
/// 屏外嗅探视图：仅承载 WebView 与收集/结算逻辑，无任何可见 UI；
/// 完成（命中/超时/取消）通过 onDone 回调上抛。
class _SniffRunnerView extends StatefulWidget {
  const _SniffRunnerView({
    required this.targets,
    required this.timeoutMs,
    required this.customRules,
    required this.onDone,
    this.headers = const {},
    this.autoRetry = true,
  });

  /// 加载队列（剥壳探测排序：播放页在前、原壳页垫底），依次加载直至命中
  final List<String> targets;
  final int timeoutMs;
  final List<String> customRules;
  final void Function(SniffOutcome?) onDone;

  /// 首载附加头（jx web 型解析：解析站 Referer 等）；User-Agent 键提取为
  /// WebView 全局 UA，其余透传 loadRequest headers
  final Map<String, String> headers;

  /// 超时自动重试（播放链韧性；嗅探测试等主动诊断场景传 false 即停）
  final bool autoRetry;

  @override
  State<_SniffRunnerView> createState() => _SniffRunnerViewState();
}

class _SniffRunnerViewState extends State<_SniffRunnerView> {
  iaw.InAppWebViewController? _controller;
  late final iaw.InAppWebViewSettings _settings;
  CandidateCollector _collector = CandidateCollector();
  Timer? _timer;
  Timer? _poll;
  bool _settling = false;
  bool _retried = false;
  bool _completed = false;
  int _qi = 0;
  String? _overrideUrl;
  final List<String> _frameTargets = [];
  bool _inFrameTarget = false;

  // CF/防护挑战态（2026-10-12）：屏外视图展开成可见全屏 + 暂停嗅探超时，
  // 用户过盾后自动收回继续嗅探
  bool _challengeVisible = false;
  Timer? _challengeTimer;

  /// 全局规则 script（按当前页 host 命中，_loadCurrent 刷新）
  List<String> _globalScripts = const [];

  String get _current =>
      _overrideUrl ?? widget.targets[_qi.clamp(0, widget.targets.length - 1)];

  @override
  void initState() {
    super.initState();
    LogBus.instance.log(LogLevel.info, 'sniff',
        'runner init(${widget.targets.length} targets): '
        '${LogBus.redact(_current)}');
    _collector = CandidateCollector(customRules: widget.customRules);
    final ua = SniffRunner.headerValueOf(widget.headers, 'user-agent');
    // 引擎统一 flutter_inappwebview（2026-10-12 换血，全仓唯一 WebView 组件）：
    // useHybridComposition / thirdPartyCookiesEnabled iaw 默认已对
    _settings = iaw.InAppWebViewSettings(
      userAgent: ua ?? BrowserUa.android13Mobile,
      // 嗅探要起播拉流：允许无手势自动播（dMute 全局静音兜底）
      mediaPlaybackRequiresUserGesture: false,
      // 混合内容放行：Android WebView 默认 NEVER_ALLOW 会静默 block
      // https 播放页里的 http 流（嗅探零候选假象）
      mixedContentMode: iaw.MixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,
      // 原生全请求拦截显式开启（自动推断实测不可靠——U酷壳页 XHR 流
      // 零候选实锤，2026-10-12）
      useShouldInterceptRequest: true,
    );
  }

  /// WebView 就绪：发起首载（iaw 的 controller 异步创建，与官方
  /// webview_flutter 的同步构造不同；候选上报统一走 console 通道）
  void _onWebViewCreated(iaw.InAppWebViewController c) {
    _controller = c;
    _load();
  }

  /// 原生层全请求拦截（iaw useShouldInterceptRequest 的核心收益）：
  /// 主 frame / iframe / 子资源全部可见——XHR hook 覆盖不了
  /// 的 iframe 拉流、无后缀流请求在此尽收；顺手拦纯广告特征省流量
  int _interceptLogged = 0;

  Future<iaw.WebResourceResponse?> _interceptRequest(
      iaw.InAppWebViewController c, iaw.WebResourceRequest req) async {
    final url = req.url.toString();
    if (url.startsWith('http')) {
      // 通道健康度观测（每会话限 60 条防刷屏）——intercept 是否真生效
      // 一眼可辨（U酷零候选排查实锤：不显式开 useShouldInterceptRequest
      // 时本回调静默不调）
      if (_interceptLogged < 60) {
        _interceptLogged++;
        LogBus.instance.log(LogLevel.info, 'sniff',
            'intercept[${req.isForMainFrame == true ? 'main' : 'sub'}]: '
            '${LogBus.redact(url)}');
      }
      _collector.add(url);
      for (final t in SnifferService.unwrapShellTargets(url)) {
        _collector.add(t);
      }
      // 纯广告特征空响应（仅子资源；主文档放行——拦错页面直接白屏）
      final lower = url.toLowerCase();
      if (req.isForMainFrame != true &&
          (lower.contains('/ad/') || lower.contains('preroll'))) {
        return iaw.WebResourceResponse(
            contentType: 'text/plain', data: Uint8List(0));
      }
    }
    return null; // null = 正常放行
  }

  void _load() {
    _overrideUrl = null;
    _loadCurrent();
  }

  /// iframe 播放器页提升加载（4kcz 实锤：videos=0 paaaa=n iframes=1——
  /// 流在 iframe 内拉，XHR hook 只覆盖主 frame）——限深一层，其内的
  /// iframe 上报被 _inFrameTarget 守卫忽略
  void _loadFrameTarget(String url) {
    _overrideUrl = url;
    _inFrameTarget = true;
    LogBus.instance.log(LogLevel.info, 'sniff', 'frame target: ${LogBus.redact(url)}');
    _loadCurrent();
  }

  void _loadCurrent() {
    _collector.dispose();
    _collector = CandidateCollector(customRules: widget.customRules);
    _collector.setPage(_current);
    _globalScripts = SnifferService.mergedGlobalRules(_current).scripts;
    // UA 走 WebView 全局设置（initState），其余头附加到首载请求
    // 首载头过滤：仅 UA 走全局设置；Referer/Origin/XHR 头打到 GET 主文档
    // 是 WAF 反常信号（wbbb1 挑战站首载挂起实锤，nav 零触发）——嗅探
    // 场景一律不带，页面内子资源自然带同源头
    const sniffStrip = {'referer', 'origin', 'x-requested-with', 'cookie'};
    final restHeaders = <String, String>{
      for (final e in widget.headers.entries)
        if (e.key.toLowerCase() != 'user-agent' &&
            !sniffStrip.contains(e.key.toLowerCase()))
          e.key: e.value,
    };
    try {
      _controller?.loadUrl(
          urlRequest: iaw.URLRequest(
              url: iaw.WebUri(_current), headers: restHeaders));
      LogBus.instance.log(LogLevel.info, 'sniff', 'loadUrl sent');
    } catch (e) {
      // 双保险：非法 url 不允许在 initState 抛出（mount 异常 = 整页红屏）
      LogBus.instance.log(LogLevel.warn, 'sniff', 'loadUrl failed: $e');
      debugPrint('[sniffer] loadUrl failed: $e');
      _done(SniffOutcome.cancelled);
      return;
    }
    _timer?.cancel();
    _timer = Timer(Duration(milliseconds: widget.timeoutMs), _onTimeout);
    // 收集窗结束后的周期结算
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 200), _settleOnce);
  }

  /// 页面主钩子 JS（fetch/XHR/setAttribute hook + 全局静音 + DOM 扫描 +
  /// player_aaaa 解密 + 挑战检测）：经 initialUserScripts 在**文档开始时**
  /// 注入——早于页面自身任何 JS，页面加载早期发出的流请求也能捕获；
  /// 旧实现挂 onLoadStop 注入太晚（且 share 页有持续请求时 onLoadStop
  /// 永不触发，hooks 死锁不注入，2026-10-12 U酷实锤）
  static const String _pageHooksJs = r'''
(function(){
  // 上报通道走 console（与 DSINFO/DSFRAME 同路，onConsoleMessage 统一
  // 消费）——不用 callHandler：JS 桥在个别页面早于就绪态静默吞上报
  var report=function(u){ if(u){ try{ console.log('DSSNIFFER '+String(u)); }catch(e){} } };
  var of=window.fetch;
  if(of){ window.fetch=function(){ try{ var a=arguments[0]; report(a && (a.url||a)); }catch(e){} return of.apply(this,arguments); }; }
  var ox=XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open=function(m,u){ try{ report(u); }catch(e){} return ox.apply(this,arguments); };
  var os=HTMLMediaElement.prototype.setAttribute;
  HTMLMediaElement.prototype.setAttribute=function(n,v){ try{ if((n==='src'||n==='data-src')&&v) report(v); }catch(e){} return os.apply(this,arguments); };
  // 嗅探页全局静音：注入即执行一次（消灭「注入→首轮轮询」300ms 窗口）
  // + 300ms 轮询兜底；递归静音同源 iframe 内媒体（跨域 iframe 抛异常
  // 跳过）——防页面自动播放出声与正式播放重叠
  function dMute(){
    try{
      var muteAll=function(doc){
        var ms=doc.querySelectorAll('video,audio');
        for(var i=0;i<ms.length;i++){
          var m=ms[i];
          try{
            if(!m.muted) m.muted=true;
            m.volume=0;
            if(!m.paused) m.pause();
          }catch(e){}
        }
        var fs=doc.querySelectorAll('iframe');
        for(var j=0;j<fs.length;j++){
          try{ muteAll(fs[j].contentDocument); }catch(e){}
        }
      };
      muteAll(document);
    }catch(e){}
  }
  dMute();
  setInterval(dMute,300);
  // DOM/脚本媒体 URL 扫描兜底：页面 JS 把流藏在变量/配置里（不经
  // video.src 赋值、XHR 前置解码失败永不发请求）时，直接从 DOM 与
  // 页面源码文本里抓裸 m3u8/mp4 链接
  function dsScan(){
    try{
      var info2=function(k){ try{ console.log('DSINFO '+k); }catch(e){} };
      var html=document.documentElement.innerHTML||'';
      info2('title='+document.title+' href='+location.href+' len='+html.length+
        ' iframes='+document.querySelectorAll('iframe').length+
        ' videos='+document.querySelectorAll('video').length+
        ' paaaa='+(/player_aaaa/.test(html)?'y':'n')+
        ' scripts='+document.querySelectorAll('script').length);
      var found={};
      var els=document.querySelectorAll('video,source,audio');
      for(var i=0;i<els.length;i++){
        var e=els[i];
        var u=e.currentSrc||e.src||e.getAttribute('data-src')||'';
        if(u&&/^https?:/.test(u)) found[u]=1;
      }
      // iframe src 单独走 DSFRAME 通道（候选池不收 html 页——超时零候选
      // 时由 runner 提升为主文档加载，注入钩子才覆盖得到）
      var frs=document.querySelectorAll('iframe');
      for(var fi=0;fi<frs.length;fi++){
        var fs=frs[fi].src||frs[fi].getAttribute('src')||'';
        if(fs&&/^https?:/.test(fs)){ try{ console.log('DSFRAME '+fs); }catch(e){} }
      }
      var html=document.documentElement.innerHTML||'';
      var re=/(?:https?:)?\/\/[^\s"'<>()\\]+?\.(?:m3u8|mp4|flv|mkv)(?:\?[^\s"'<>()\\]*)?/gi;
      var m;
      while((m=re.exec(html))!==null) found[m[0]]=1;
      for(var k in found) report(k);
    }catch(e){}
  }
  setTimeout(dsScan,800);
  setTimeout(dsScan,3000);
  setInterval(dsScan,4000);
  // 苹果 CMS player_aaaa 解密直取（与 Windows _jsHooks 的 dsBoost 同构，
  // 改动需双端同步——Windows 侧为三引号字符串内双反斜杠转义版）：流藏在页面
  // 脚本配置里、播放器按需初始化——嗅探期页面零流请求的站（4kcz 实锤：
  // WAF 挑战后真页懒加载）直接解出上报
  function dsBoost(){
    try{
      var html=document.documentElement.innerHTML||'';
      var m=html.match(/player_aaaa\s*=\s*(\{[\s\S]{5,800}?\})\s*[,;<]/);
      if(m){
        try{
          var cfg=JSON.parse(m[1].replace(/,\s*}/g,'}'));
          var u=String(cfg.url||'');
          var enc=cfg.encrypt;
          if(u){
            if(enc===1){ try{ u=unescape(u); }catch(e){} }
            else if(enc===2){
              try{ u=decodeURIComponent(atob(u)); }catch(e){ try{ u=atob(u); }catch(e2){} }
            }
            if(u.indexOf('.m3u8')>=0||u.indexOf('.mp4')>=0||/^https?:\/\//.test(u)){
              if(u.indexOf('//')===0) u='https:'+u;
              else if(u.indexOf('/')===0) u=location.origin+u;
              if(/^https?:\/\//.test(u)) report(u);
            }
          }
        }catch(e){}
      }
    }catch(e){}
    // 懒播放站自动触发：点常见播放按钮/调 video.play()（muted 状态下
    // 触发站方初始化→hls.js loadSource 即拉流被 XHR hook 捕获；静音
    // 轮询的 pause 不影响 manifest 请求已发出）
    try{
      var b=document.querySelector('.dplayer-play-icon,#dplayer,.vjs-big-play-button,#video,.MacPlayer,[class*="play-btn"],button.play,#play');
      if(b){ try{ b.click(); }catch(e){} }
      var vs=document.querySelectorAll('video');
      for(var i=0;i<vs.length;i++){
        try{ vs[i].muted=true; var p=vs[i].play(); if(p&&p.catch) p.catch(function(){}); }catch(e){}
      }
    }catch(e){}
  }
  dsBoost();
  setTimeout(dsBoost,1200);
  // CF/防护挑战检测（Cloudflare 等防护站的公开特征：challenge-platform
  // 脚本路径 / 挑战表单元素 / 等待类标题，2026-10-12）：
  // 状态翻转时上报 DSCHALLENGE on/off——runner 据此把屏外嗅探视图展开
  // 成可见全屏，让用户完成验证（屏外 headless 跑不过 5 秒盾）
  var _chal=null;
  function dsChal(){
    try{
      var s=document.querySelector('script[src*="cdn-cgi/challenge-platform"]')
        ||document.getElementById('challenge-form')
        ||document.getElementById('challenge-error-text');
      var t=document.title||'';
      var st=(s||/just a moment|checking your browser|验证|請稍候/i.test(t))?'on':'off';
      if(st!==_chal){ _chal=st; try{ console.log('DSCHALLENGE '+st); }catch(e){} }
    }catch(e){}
  }
  dsChal();
  setInterval(dsChal,1000);
})();
''';

  /// 页面加载完成后置动作：全局规则 script（host 命中的站点自定义
  /// 动作：模拟点击/翻页等）。主钩子已由 UserScript 文档开始时注入，
  /// 这里不再重复
  void _injectHooks() {
    for (final js in _globalScripts) {
      _controller?.evaluateJavascript(source: js).catchError((_) {});
    }
  }

  /// 结算：自定义规则即时 → 收集窗结束后取最优（m3u8 可选校验）。
  /// [force] 跳过收集窗等待（超时预算耗尽时用，见 _onTimeout）
  Future<void> _settleOnce([Timer? _]) => _settle();

  Future<void> _settle({bool force = false}) async {
    if (_settling) return;
    final custom = _collector.customHit;
    if (custom != null) {
      // 自定义规则命中：同样不注 referer（反 referer CDN 实锤——注入
      // 默认头弊大于利，需防盗链头的流由站点在源侧 headers 显式下发）
      _done(SniffOutcome.hit(custom));
      return;
    }
    if (!force && !_collector.windowElapsed) return;
    _settling = true;
    try {
      // m3u8 #EXTM3U + 直链假地址过滤 + referer 验证式注入（settleBest）
      final best = await SniffRunner.settleBest(
        _collector,
        refererOf: _pageReferer,
      );
      if (best != null) {
        _done(SniffOutcome.hit(best.url, headers: best.headers));
      }
    } finally {
      _settling = false;
    }
  }

  Future<Map<String, String>> _pageReferer() => SniffRunner.refererOf(
        () => _controller?.evaluateJavascript(source: 'location.href')
            ?? Future<dynamic>.value(),
      );

  Future<void> _onTimeout() async {
    LogBus.instance.log(LogLevel.info, 'sniff',
        'timeout(retried=$_retried) candidates=${_collector.candidates.length}'
        ' custom=${_collector.customHit != null} window=${_collector.windowElapsed}');
    // 嗅探取证落 DetailTrace（2026-12-10 trace_180：嗅探全空但记录
    // 里看不到抓到了什么，定罪无据）：候选与 raw 池样本记 host+path
    // （截断防爆行），下一版凭它定罪清单形态。
    String brief(String u) {
      final s = u.length > 140 ? '${u.substring(0, 140)}…' : u;
      return s;
    }

    DetailTrace.line('sniff-timeout',
        'cand=${_collector.candidates.length}'
        ' raw=${_collector.rawPool.length}'
        ' custom=${_collector.customHit != null}'
        ' frames=${_frameTargets.length}');
    for (final c in _collector.bestFirst().take(5)) {
      DetailTrace.line(
          'sniff-cand', 'p=${SnifferService.priorityOf(c)} ${brief(c)}');
    }
    for (final r in _collector.rawPool.take(12)) {
      DetailTrace.line('sniff-raw', brief(r));
    }
    // 预算耗尽：有候选在手就直接结算——收集窗的意义是「等更多候选」，
    // 没预算了就用现有的。此前超时直接作废重试，超时值 ≤ 收集窗
    // （1.5s，如荣耀真机用户配过 1500ms）时窗口竞争必然双轮全灭，
    // 候选明明已捕获（302 中转链 ~350ms 就到）却报「嗅探失败」
    if (_collector.candidates.isNotEmpty) {
      await _settle(force: true);
      if (_completed) return;
    }
    // raw 池有线索（无后缀流，pup-sniffer HEAD 校验同款兜底）：
    // Content-Type 探测判真——最后一个目标才做（多目标队列换目标优先）。
    // 候选非空但结算全败时同样要探（2026-12-11 trace_22 定罪：3 张
    // 图片候选结算失败后探测被「候选非空」挡住，真流在 raw 池里
    // 错过解析竞速预算）——此处走到即结算未完成，探测不设候选门。
    if (_qi >= widget.targets.length - 1 &&
        _collector.rawPool.isNotEmpty) {
      final probed = await SniffRunner.probeRawPool(
        _collector.rawPool,
        headers: await _pageReferer(),
      );
      if (probed != null) {
        LogBus.instance.log(LogLevel.info, 'sniff', 'rawPool probed hit');
        // rawPool 探测为裸验（可播）——不注 referer（反 referer CDN 实锤）
        _done(SniffOutcome.hit(probed));
        return;
      }
    }
    // 主 frame 零候选：iframe 播放器页提升为主文档加载（iframe 内拉流
    // 对主 frame XHR hook 不可见，提升后注入生效）——不消耗重试名额
    if (_collector.candidates.isEmpty && _frameTargets.isNotEmpty) {
      DetailTrace.line('sniff-frame', 'promote ${_frameTargets.first}');
      _loadFrameTarget(_frameTargets.removeAt(0));
      return;
    }
    // 加载队列还有下一个目标（壳页剥壳多目标）：0 候选时直接换目标，
    // 不消耗重试名额——上一目标已被证明无流
    if (_qi < widget.targets.length - 1) {
      _qi++;
      LogBus.instance.log(LogLevel.info, 'sniff',
          'advance target[${_qi + 1}/${widget.targets.length}]');
      _load();
      return;
    }
    // 首次超时自动重载一次；再超时按失败收场（无感模式无手动重试 UI，
    // 宿主页的解析 loading 期间用户可换集/换线路自然打断）。重试轮换回
    // 整个队列从头再来（2026-10-12 U酷实锤：share 页关键脚本被
    // CONNECTION_RESET 概率性掐断→播放器永不初始化，只重载最后一个
    // 目标救不回前置目标）
    if (!_retried && widget.autoRetry) {
      _retried = true;
      _qi = 0;
      _load();
      return;
    }
    _poll?.cancel();
    _done(SniffOutcome.cancelled);
  }

  void _done(SniffOutcome outcome) {
    _completed = true;
    _timer?.cancel();
    _poll?.cancel();
    _challengeTimer?.cancel();
    // 收尾切流：about:blank 截断壳页残余流量——命中到视图销毁之间页面
    // 还在下载视频流；JS 跳转顺带清掉页面内媒体元素
    _controller
        ?.evaluateJavascript(source: 'location.replace("about:blank")')
        .catchError((_) {});
    widget.onDone(outcome);
  }

  // ============ CF/防护挑战态 ============

  /// 挑战上限：防死等（挑战页面卡死/用户不操作），到点按失败收场
  static const _challengeDeadline = Duration(seconds: 30);

  /// 进入挑战态：屏外视图展开成可见全屏 + 暂停嗅探超时——屏外跑不过
  /// 5 秒盾，必须可见（部分盾还需用户点勾选，可见即可交互）
  void _enterChallenge() {
    if (_challengeVisible || _completed || !mounted) return;
    _challengeVisible = true;
    _timer?.cancel();
    _challengeTimer?.cancel();
    _challengeTimer = Timer(_challengeDeadline,
        () => _done(SniffOutcome.cancelled));
    setState(() {});
    LogBus.instance.log(LogLevel.info, 'sniff', 'challenge visible');
  }

  /// 挑战通过：收回屏外 + 恢复嗅探超时（全量重置——挑战后页面已换血，
  /// 之前的加载进度不可信）
  void _exitChallenge() {
    if (!_challengeVisible || _completed || !mounted) return;
    _challengeVisible = false;
    _challengeTimer?.cancel();
    _challengeTimer = null;
    _timer?.cancel();
    _timer = Timer(Duration(milliseconds: widget.timeoutMs), _onTimeout);
    setState(() {});
    LogBus.instance.log(LogLevel.info, 'sniff', 'challenge passed');
  }

  @override
  void dispose() {
    _timer?.cancel();
    _poll?.cancel();
    _challengeTimer?.cancel();
    _collector.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // Stack 恒定结构：挑战态切换只动 Transform offset（不 reparent——
    // 平台视图 reparent 会重建 WebView 丢页面状态/挑战进度）
    return Stack(
      children: [
        Positioned.fill(
          child: Transform.translate(
            // 屏外平移（无感嗅探常态）：平台视图照常渲染与加载，视觉
            // 完全不可见；挑战态归位可见——用户完成验证后 DSCHALLENGE
            // off 收回继续嗅探
            offset:
                _challengeVisible ? Offset.zero : const Offset(0, 100000),
            child: iaw.InAppWebView(
              initialSettings: _settings,
              // 主钩子文档开始时注入（iframe 也注入——iframe 内拉流同样
              // 被 hook 上报，console 跨 frame 汇聚到 onConsoleMessage）
              initialUserScripts: UnmodifiableListView([
                iaw.UserScript(
                  source: _pageHooksJs,
                  injectionTime:
                      iaw.UserScriptInjectionTime.AT_DOCUMENT_START,
                  forMainFrameOnly: false,
                ),
              ]),
              onWebViewCreated: _onWebViewCreated,
              onLoadStop: (_, _) {
                LogBus.instance.log(LogLevel.info, 'sniff', 'pageFinished');
                _injectHooks();
              },
              shouldOverrideUrlLoading: (controller, action) async {
                final url = action.request.url.toString();
                if (url.startsWith('http')) {
                  LogBus.instance.log(LogLevel.info, 'sniff',
                      'nav: ${LogBus.redact(url)}');
                  _collector.add(url);
                  for (final t in SnifferService.unwrapShellTargets(url)) {
                    _collector.add(t);
                  }
                }
                return iaw.NavigationActionPolicy.ALLOW;
              },
              shouldInterceptRequest: _interceptRequest,
              // 嗅探页常见自签/错配证书站——放行（PROCEED），否则页面
              // 加载直接中断
              onReceivedServerTrustAuthRequest: (controller, challenge) async =>
                  iaw.ServerTrustAuthResponse(
                      action: iaw.ServerTrustAuthResponseAction.PROCEED),
              onConsoleMessage: (_, msg) {
                final m = msg.message;
                if (m.startsWith('DSSNIFFER ')) {
                  _collector.add(m.substring(10));
                } else if (m.startsWith('DSFRAME ')) {
                  // iframe 播放器页上报（dsScan）——原生拦截已覆盖 iframe
                  // 内请求，此通道保留作帧目标收集（超时零候选时提升为
                  // 主文档加载，注入钩子才覆盖得到）
                  final u = m.substring(8);
                  if (u.startsWith('http')) {
                    for (final t in SnifferService.unwrapShellTargets(u)) {
                      _collector.add(t);
                    }
                  }
                  if (!_inFrameTarget &&
                      u.startsWith('http') &&
                      !_frameTargets.contains(u) &&
                      _frameTargets.length < 2) {
                    _frameTargets.add(u);
                  }
                } else if (m.startsWith('DSINFO ')) {
                  // 嗅探页实况诊断（title/href/iframe/video/player_aaaa）
                  LogBus.instance.log(
                      LogLevel.info, 'sniff', 'page: ${m.substring(7)}');
                } else if (m == 'DSCHALLENGE on') {
                  _enterChallenge();
                } else if (m == 'DSCHALLENGE off') {
                  _exitChallenge();
                }
              },
            ),
          ),
        ),
        if (_challengeVisible)
          Material(
            color: cs.surface,
            child: SafeArea(
              bottom: false,
              child: Row(
                children: [
                  const SizedBox(width: 12),
                  Icon(Icons.verified_user_outlined,
                      size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text('站点防护验证中…完成验证后将自动继续解析',
                        style: TextStyle(fontSize: 13)),
                  ),
                  TextButton(
                    onPressed: () => _done(SniffOutcome.cancelled),
                    child: const Text('取消'),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
