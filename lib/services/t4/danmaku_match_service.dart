import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/services/t4/danmaku_service.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/vod_name_text.dart';
import 'dart:convert' show utf8;
import 'dart:io' show ContentType;

import 'package:flutter/foundation.dart' show debugPrint;

/// 弹幕接口自动匹配（todo4#11 起；2026-09-21 按 danmu_api 接入文档补齐：
/// 超时/标题清洗/回退链/端点自适应/去重/URL 归一化）。
///
/// 源未给 `danmaku` 字段时，按片名走外部弹幕服务（弹弹play 协议家族）取弹幕，
/// 免去每个源自写弹幕。参见 docs/player/DANMAKU-API-INTEGRATION.md。
///
/// **两条端点形态（自动适应）**：
/// - **`/danmaku` 一步式**：`POST {base}/danmaku`（表单 `name`+`episode`）→
///   `[{name,url}]`，服务端自己做匹配 + 跨平台聚合 + 缓存。
/// - **弹弹play 两跳式**：`GET {base}/api/v2/search/episodes?anime=<标题>` →
///   选 episodeId → `GET {base}/api/v2/comment/{id}?format=xml` → XML。
///
/// 路由（2.1.25 起）：两跳优先。一步式形态的地址（裸 host / 单段 token /
/// `/danmaku` 尾段）先试两跳，有结果直接用，空了再回退一步式——danmu_api
/// 的一步式在服务端挂住（实测 25 秒超时 0 字节），同一后端的两跳实测全通；
/// 占位符模板（`{name}`/`{episode}`）是用户显式指定的一步式 GET，不试两跳。
/// 其余地址直接走两跳。两者失败都静默无弹幕（与 DanmakuService 同口径，
/// 不留错误横幅、不阻塞播放）。
abstract final class DanmakuMatchService {
  /// 请求超时。**必须给足**：danmu_api 首次搜索要跨源聚合，文档实测冷启动
  /// 可到 20 秒（缓存热后 0.02s）。早期设 6s 会让首次匹配必然超时被误判成
  /// 「无弹幕」—— 这是文档 §6-9 点名的坑，也是命中率之外最大的可用性杀手。
  static const timeout = Duration(seconds: 25);

  /// 地址是否属 `/danmaku` 一步式形态。
  ///
  /// 判定（对齐文档 §4.3 规则1/2）：
  /// - 含 `{name}` / `{episode}` 占位符 → 一步式（GET 替换占位符）；
  /// - path 末段是 `danmaku` → 一步式；
  /// - path 只有一段（如 `http://host:9321/938944`，token 形态）→ **自动补
  ///   `/danmaku`** 后一步式（danmu_api 的常用填法）。
  /// 其余（含 `api/v2/...`）走两跳式。
  static bool isOneShot(String base) {
    if (base.contains('{name}') || base.contains('{episode}')) return true;
    final uri = Uri.tryParse(base);
    if (uri == null) return false;
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.isEmpty) return true; // 裸 host → 补 /danmaku
    if (segs.last.toLowerCase() == 'danmaku') return true;
    return segs.length == 1; // 只有 token 一段 → 补 /danmaku
  }

  /// 把 `{name}`/`{episode}` 占位符替换掉；无占位符时补 `/danmaku` 尾段。
  static String oneShotUrl(String base, String name, String episode) {
    if (base.contains('{name}') || base.contains('{episode}')) {
      return base
          .replaceAll('{name}', Uri.encodeQueryComponent(name))
          .replaceAll('{episode}', Uri.encodeQueryComponent(episode));
    }
    final uri = Uri.tryParse(base);
    if (uri == null) return base;
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.isNotEmpty && segs.last.toLowerCase() == 'danmaku') return base;
    return uri.replace(path: '${uri.path}/danmaku').toString();
  }

  /// 一步式搜索：`POST /danmaku`（或占位符 GET）→ 候选列表。
  static Future<List<DanmakuCandidate>> _searchOneShot(
    String base,
    String title,
    String episode,
  ) async {
    final url = oneShotUrl(base, title, episode);
    final body = base.contains('{name}')
        ? await _get(url)
        : await _postForm(url, {'name': title, 'episode': episode});
    if (body.isEmpty) return const [];
    final items = parseCandidates(body, base);
    return [
      for (final it in items)
        DanmakuCandidate(
          episodeId: -1, // 一步式无 episodeId，改用 directUrl 取弹幕
          animeTitle: it.$1,
          episodeTitle: '',
          typeDesc: '接口直出',
          directUrl: it.$2,
        ),
    ];
  }

  /// 弹幕候选（(展示名, 弹幕 url)）的**宽松解析**（文档 §4.4）。
  ///
  /// 不写死响应形状：服务端换版本/换实现可能变。递归收集所有像弹幕 URL 的
  /// 位置，兼容 `[{name,url}]` / `{data:[...]}` / `{list:[...]}` / 纯字符串数组；
  /// 相对路径按 base 归一成绝对（**手动拼，勿用 urljoin**—— 自定义反代前缀里
  /// 的 `//` 会被塌缩，文档 §4.3 实锤）。
  static List<(String, String)> parseCandidates(String body, String base) {
    final out = <(String, String)>[];
    dynamic root;
    try {
      root = JsonUtils.parse(body.trim());
    } catch (_) {
      root = null;
    }
    if (root != null) {
      _collectCandidates(root, out, base);
    } else {
      // 纯文本：一行一个 URL
      for (final line in body.split('\n')) {
        final t = line.trim();
        if (t.startsWith('http')) out.add(('', t));
      }
    }
    return out;
  }

  static void _collectCandidates(
    dynamic node,
    List<(String, String)> out,
    String base,
  ) {
    if (node == null) return;
    if (node is List) {
      for (final e in node) {
        _collectCandidates(e, out, base);
      }
      return;
    }
    if (node is String) {
      final s = node.trim();
      // 嵌套 JSON 字符串
      if (s.startsWith('{') || s.startsWith('[')) {
        try {
          _collectCandidates(JsonUtils.parse(s), out, base);
        } catch (_) {}
      } else if (s.startsWith('http')) {
        out.add(('', s));
      }
      return;
    }
    if (node is! Map) return;
    // 包一层：常见包裹键（文档 §4.4）
    for (final k in const [
      'data', 'list', 'result', 'results', 'items', 'danmakus', 'danmaku',
      'danmu',
    ]) {
      if (node.containsKey(k)) {
        final before = out.length;
        _collectCandidates(node[k], out, base);
        if (out.length > before) return;
      }
    }
    // 叶子对象：找 url 字段
    final url = _firstString(node, const ['url', 'danmaku', 'path', 'link']);
    if (url.isNotEmpty) {
      final name = _firstString(node, const ['name', 'title', 'text', 'animeTitle']);
      out.add((name, absolutize(base, url)));
    }
  }

  static String _firstString(Map node, List<String> keys) {
    for (final k in keys) {
      final v = node[k]?.toString().trim() ?? '';
      if (v.isNotEmpty) return v;
    }
    return '';
  }

  /// 相对路径 → 绝对。
  ///
  /// **不能**用 `Uri.resolve`/`urljoin`：自定义反代前缀（如
  /// `https://gh-proxy.org/https://xxx`）里的 `//` 会被塌缩成 `/` 导致 404
  /// （文档 §4.3 实锤），必须手动拼。
  ///
  /// **基准的选取分两种**（文档 §4.3 的 `fix()` 只覆盖了后者）：
  /// - base 以**文件**结尾（有扩展名，如 `.../market.json`）→ 砍文件名，
  ///   用它所在目录当基准；
  /// - base 是**目录/端点**（danmu_api 常见：`http://host:9321/938944` 或
  ///   `.../938944/danmaku`）→ 相对路径基于**服务根**拼，即
  ///   `http://host:9321/938944/ + api/v2/...`。
  ///
  /// 无脑砍最后一段会让 token 段（`938944`）丢失 → 服务端 404。故这里按
  /// 「末段是否像文件名」判定，而不是照抄 fix()。
  static String absolutize(String base, String url) {
    if (url.isEmpty) return '';
    if (url.startsWith('http://') || url.startsWith('https://')) return url;
    final root = _serviceRoot(base);
    return '$root/${url.startsWith('/') ? url.substring(1) : url}';
  }

  /// 求「服务根」：用于拼接服务端返回的相对路径。
  ///
  /// danmu_api 的路由形态是 `{root}/{token}/{endpoint}`，其中 root 是
  /// `http://host:port`。若 base 带了端点段（`danmaku`）或已是 token 段
  /// （单段路径），相对路径都该从**含 token 的位置**拼——即去掉端点段、
  /// 保留 token 段。
  ///
  /// 实现：剥掉末段仅当它是**端点名**（danmaku）或**像文件名**（含 `.`）；
  /// 纯 token 段（如 `938944`）保留。
  static String _serviceRoot(String base) {
    final uri = Uri.tryParse(base);
    if (uri == null) return base;
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.isEmpty) return base;
    final last = segs.last.toLowerCase();
    final isEndpoint = last == 'danmaku';
    final looksLikeFile = last.contains('.');
    if (!isEndpoint && !looksLikeFile) {
      // base 已是 token/目录形态 → 整段保留
      return base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    }
    final i = base.lastIndexOf('/');
    return i > 0 ? base.substring(0, i) : base;
  }

  /// 按标题搜索剧集候选（两跳式优先；同名不同类型会返回多条 anime，UI 可切换）。
  ///
  /// [episodeHint] 传给一步式端点（**服务端匹配必传集名**，文档 §6-1：不传
  /// 返回 `[]`）；两跳式由本地 `pickEpisode` 用。
  ///
  /// 路由（2.1.25）：一步式形态的地址先试两跳（[_searchTwoHop]），有结果直接
  /// 用，空了回退一步式；占位符模板不试两跳（用户显式指定的一步式 GET）。
  static Future<List<DanmakuCandidate>> search(
    String title, {
    String episodeHint = '',
  }) async {
    final base = Pref.danmakuApiBase.trim();
    if (base.isEmpty || title.trim().isEmpty) return const [];

    if (isOneShot(base)) {
      if (!base.contains('{name}') && !base.contains('{episode}')) {
        final twoHop = await _searchTwoHop(base, title.trim());
        if (twoHop.isNotEmpty) return twoHop;
      }
      try {
        return await _searchOneShot(base, title.trim(), episodeHint.trim());
      } catch (e) {
        debugPrint('[DanmakuMatch] one-shot search failed: $e');
        return const [];
      }
    }

    // 两跳式：弹弹play 协议
    return _searchTwoHop(base, title.trim());
  }

  /// 两跳式搜索：`GET {root}/api/v2/search/episodes?anime=<标题>` → 候选列表。
  ///
  /// 端点拼在服务根上（[_serviceRoot]）：base 可能是裸 host / token 段 /
  /// `/danmaku` 尾段，直接拼在 base 后面会把 `/danmaku` 段带进路径导致 404。
  static Future<List<DanmakuCandidate>> _searchTwoHop(
    String base,
    String title,
  ) async {
    try {
      final body = await _get(
        '${_serviceRoot(base)}/api/v2/search/episodes?anime=${Uri.encodeQueryComponent(title)}',
      );
      final json = JsonUtils.parse(body);
      if (json is! Map || json['animes'] is! List) return const [];
      final out = <DanmakuCandidate>[];
      for (final a in json['animes'] as List) {
        if (a is! Map) continue;
        final eps = a['episodes'];
        if (eps is! List) continue;
        for (final e in eps) {
          if (e is! Map) continue;
          final id = e['episodeId'];
          if (id is! int) continue;
          out.add(DanmakuCandidate(
            episodeId: id,
            animeTitle: a['animeTitle']?.toString() ?? '',
            episodeTitle: e['episodeTitle']?.toString() ?? '',
            typeDesc: e['typeDescription']?.toString() ??
                a['typeDescription']?.toString() ??
                '',
          ));
        }
      }
      return out;
    } catch (e) {
      debugPrint('[DanmakuMatch] search failed: $e');
      return const [];
    }
  }

  /// 多标题回退链搜索（文档 §4.2）：清洗标题 → 原始标题逐个试，谁先有结果用谁。
  ///
  /// 命中率的关键一环：源侧标题常带【更新至xx集】这类后缀，直接搜必空。
  static Future<List<DanmakuCandidate>> searchWithFallback(
    String rawTitle, {
    String episodeHint = '',
  }) async {
    for (final t in titleFallbackChain(rawTitle)) {
      final r = await search(t, episodeHint: episodeHint);
      if (r.isNotEmpty) {
        debugPrint('[DanmakuMatch] hit with title「$t」→ ${r.length} 候选');
        return r;
      }
    }
    return const [];
  }

  /// 择优（纯函数，供单测）： animeTitle 与片名精确相等 > 归一化后相等 >
  /// 前缀/包含 > 其他；同级保持接口顺序。集数匹配不进择优（集名形态太杂，
  /// 按序回退由调用方 indexWhere/first 处理）。
  ///
  /// 比较前走 [cleanTitleForMatch] 归一 —— 服务端返回的 animeTitle 常带年份
  /// 与平台后缀（如 `凡人修仙传(2020)【动漫】`），不归一化会把精确匹配误判成
  /// 「其他」，让 pickBest 选错候选。
  static DanmakuCandidate? pickBest(
      List<DanmakuCandidate> candidates, String title) {
    if (candidates.isEmpty) return null;
    final norm = _norm(cleanTitleForMatch(title));
    int score(DanmakuCandidate c) {
      final t = _norm(cleanTitleForMatch(c.animeTitle));
      if (t.isEmpty) return 3;
      if (t == norm) return 0;
      if (t.startsWith(norm) || norm.startsWith(t)) return 1;
      if (t.contains(norm) || norm.contains(t)) return 2;
      return 3;
    }

    int best = 0;
    for (var i = 1; i < candidates.length; i++) {
      if (score(candidates[i]) < score(candidates[best])) best = i;
    }
    return candidates[best];
  }

  /// 集候选：按集名提示（「第 3 集」「03」等）找最像的一条，找不到取 best
  static DanmakuCandidate? pickEpisode(
    List<DanmakuCandidate> candidates,
    String title,
    String episodeHint,
  ) {
    final best = pickBest(candidates, title);
    if (candidates.isEmpty) return null;
    final hint = _norm(episodeHint);
    if (hint.isEmpty) return best;
    // 同一 anime 下优先选集名含提示数字/文本的候选
    final sameAnime = candidates
        .where((c) => best != null && c.animeTitle == best.animeTitle)
        .toList();
    for (final c in sameAnime) {
      if (_norm(c.episodeTitle).contains(hint)) return c;
    }
    return best;
  }

  /// 拉取一集弹幕（两跳式：dandanplay comment JSON → DanmakuItem）。
  ///
  /// `format=xml` 优先：danmu_api 与多数镜像对 XML 支持最稳、体积最小
  /// （JSON 带 withRelated 时含大量冗余字段）。拿不到再回退 JSON。
  static Future<List<DanmakuItem>> loadByEpisodeId(int episodeId) async {
    final base = Pref.danmakuApiBase.trim();
    if (base.isEmpty || episodeId < 0) return const [];

    // 先试 XML 形态
    try {
      // 端点拼在服务根上（与 _searchTwoHop 同口径）：候选可能来自一步式形态
      // 的地址（2.1.25 起先试两跳），直接拼 base 会把 `/danmaku` 段带进路径。
      final xml = await _get(
          '${_serviceRoot(base)}/api/v2/comment/$episodeId?format=xml');
      if (xml.trimLeft().startsWith('<?xml') ||
          xml.contains('<i>') ||
          xml.contains('<d ')) {
        final items = DanmakuService.parse(xml);
        if (items.isNotEmpty) {
          debugPrint('[DanmakuMatch] episode $episodeId → ${items.length} (xml)');
          return dedup(items);
        }
      }
    } catch (e) {
      debugPrint('[DanmakuMatch] xml load failed: $e');
    }

    // 回退 JSON
    try {
      final body = await _get(
        '${_serviceRoot(base)}/api/v2/comment/$episodeId?withRelated=true&chConvert=1',
      );
      final json = JsonUtils.parse(body);
      if (json is! Map || json['comments'] is! List) return const [];
      final out = <DanmakuItem>[];
      for (final c in json['comments'] as List) {
        if (c is! Map) continue;
        final item = _fromComment(c);
        if (item != null) out.add(item);
      }
      out.sort((a, b) => a.time.compareTo(b.time));
      debugPrint('[DanmakuMatch] episode $episodeId → ${out.length} (json)');
      return dedup(out);
    } catch (e) {
      debugPrint('[DanmakuMatch] load failed: $e');
      return const [];
    }
  }

  /// 拉取一步式返回的 XML URL（danmu_api 的 `/danmaku` 候选直接给地址）。
  static Future<List<DanmakuItem>> loadByUrl(String url) async {
    if (url.trim().isEmpty) return const [];
    try {
      final raw = await _get(url.trim());
      final items = DanmakuService.parse(raw);
      debugPrint('[DanmakuMatch] url → ${items.length} items');
      return dedup(items);
    } catch (e) {
      debugPrint('[DanmakuMatch] load by url failed: $e');
      return const [];
    }
  }

  /// 按候选取弹幕：一步式候选走 [DanmakuCandidate.directUrl]，两跳式走 episodeId。
  static Future<List<DanmakuItem>> loadByCandidate(DanmakuCandidate c) =>
      c.directUrl.isNotEmpty
          ? loadByUrl(c.directUrl)
          : loadByEpisodeId(c.episodeId);

  /// 去重（文档 §6-14）：同一弹幕在聚合多源后可能重复投放。
  ///
  /// key = `时间(0.1s 精度) + 文本`。不用 dmid：danmu_api 聚合多平台时 dmid
  /// 会重编号，反而漏判；时间+文本是跨源稳定特征（同一条弹幕从不同平台抓来
  /// 时间与文本一致）。保留首现，其余丢弃。
  static List<DanmakuItem> dedup(List<DanmakuItem> items) {
    if (items.length < 2) return items;
    final seen = <String>{};
    final out = <DanmakuItem>[];
    for (final it in items) {
      final key = '${it.time.toStringAsFixed(1)}|${it.text}';
      if (seen.add(key)) out.add(it);
    }
    if (out.length != items.length) {
      debugPrint('[DanmakuMatch] dedup ${items.length} → ${out.length}');
    }
    return out;
  }

  /// 自动匹配时长门槛（纯函数供单测）：[durationSec] 未知（0）不通过；
  /// [minMinutes] ≤0 视为不限（未知时长也放行）。用于挡短剧/纯音频流等
  /// 短内容的无谓匹配请求。
  static bool passDurationGate(int durationSec, int minMinutes) =>
      minMinutes <= 0 || (durationSec > 0 && durationSec >= minMinutes * 60);

  /// p="time,mode,color,[pool],id" + m 文本 → DanmakuItem
  static DanmakuItem? _fromComment(Map c) {
    final p = c['p']?.toString() ?? '';
    final text = (c['m'] ?? c['text'])?.toString() ?? '';
    if (text.trim().isEmpty) return null;
    final parts = p.split(',');
    final time = parts.isEmpty ? null : double.tryParse(parts.first);
    if (time == null) return null;
    final mode = parts.length > 1 ? int.tryParse(parts[1]) ?? 1 : 1;
    if (mode == 8 || mode == 9) return null;
    final color = parts.length > 2
        ? (int.tryParse(parts[2]) ?? 0xFFFFFF) & 0xFFFFFF
        : 0xFFFFFF;
    return DanmakuItem(time: time, text: text.trim(), mode: mode, color: color);
  }

  /// 标题归一：去空白/常见分隔符与大小写
  static String _norm(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[\s:：（）()·【\[\]「」\-–—_/\\]'), '');

  /// 统一请求（状态码 + 文本体）。[formBody] 非空走表单 POST，否则 GET。
  /// 单独返回状态码是给 [probe] 用的：搜索链一律吞异常/忽略状态码，
  /// 诊断场景必须能看清 HTTP 结果。
  static Future<(int, String)> _fetch(Uri uri, {String? formBody}) async {
    final client = AppHttpClient.create();
    try {
      final req = formBody == null
          ? await client.getUrl(uri)
          : await client.postUrl(uri);
      req.headers.set('user-agent', 'CMplayer/2.0');
      if (formBody != null) {
        req.headers.contentType = ContentType('application',
            'x-www-form-urlencoded', charset: 'utf-8');
        req.write(formBody);
      }
      final resp = await req.close().timeout(timeout);
      final builder = BytesBuilder();
      await for (final chunk in resp) {
        builder.add(chunk);
      }
      return (resp.statusCode,
          utf8.decode(builder.takeBytes(), allowMalformed: true));
    } finally {
      client.close();
    }
  }

  static Future<String> _get(String url) async =>
      (await _fetch(Uri.parse(url))).$2;

  /// 表单 POST（一步式 `/danmaku` 用；服务端只认 name/episode 两个字段）。
  static Future<String> _postForm(
    String url,
    Map<String, String> fields,
  ) async =>
      (await _fetch(
        Uri.parse(url),
        formBody: fields.entries
            .map((e) =>
                '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&'),
      ))
          .$2;

  /// 连通性测试（设置-弹幕接口管理「测试」按钮）。
  ///
  /// 测试对象是**传入的 base**（可能是列表里尚未启用的条目，故不读
  /// [Pref.danmakuApiBase]）。用固定片名真发一次搜索请求，返回可直接 toast
  /// 的结论文案：地址无效 / 连接失败 / HTTP 错误 / 可达但无候选 / 正常搜到。
  /// 搜索链 [search] 为播放链路静默降级设计（一律吞异常返空表），无法用于
  /// 诊断，故此处单独实现探测。
  static Future<String> probe(String base) async {
    final b = base.trim();
    if (b.isEmpty) return '地址为空，无法测试';
    final uri = Uri.tryParse(b);
    if (uri == null || uri.host.isEmpty || !uri.hasScheme) {
      return '地址格式无效（需含 http:// 或 https://）';
    }
    final sw = Stopwatch()..start();
    try {
      // 2026-12-05（2.1.25）：App 实际路由是「先两跳、空了回退一步式」（与
      // search() 同口径），测试按钮测同一条路，免得配置明明能用却报失败。
      // 两跳无结果/失败时静默回退到下行的一步式探活，不直接下结论。
      if (isOneShot(b) &&
          !b.contains('{name}') &&
          !b.contains('{episode}')) {
        final r = await _fetch(Uri.parse(
            '${_serviceRoot(b)}/api/v2/search/episodes?anime=${Uri.encodeQueryComponent(_probeTitle)}'));
        final twoHopHits = r.$1 < 400 ? _countTwoHopHits(r.$2) : 0;
        if (twoHopHits > 0) {
          sw.stop();
          return '两跳式接口正常 · 搜到 $twoHopHits 个候选（${sw.elapsedMilliseconds}ms）';
        }
      }
      final int status;
      final String body;
      if (isOneShot(b)) {
        final url = oneShotUrl(b, _probeTitle, _probeEpisode);
        final r = b.contains('{name}')
            ? await _fetch(Uri.parse(url))
            : await _fetch(
                Uri.parse(url),
                formBody: 'name=${Uri.encodeQueryComponent(_probeTitle)}'
                    '&episode=${Uri.encodeQueryComponent(_probeEpisode)}',
              );
        status = r.$1;
        body = r.$2;
      } else {
        final r = await _fetch(Uri.parse('$b/api/v2/search/episodes'
            '?anime=${Uri.encodeQueryComponent(_probeTitle)}'));
        status = r.$1;
        body = r.$2;
      }
      sw.stop();
      final ms = sw.elapsedMilliseconds;
      if (status >= 400) return '接口返回 HTTP $status（${ms}ms）';
      final hits = _countHits(body, b);
      final kind = isOneShot(b) ? '一步式' : '两跳式';
      return hits > 0
          ? '$kind接口正常 · 搜到 $hits 个候选（${ms}ms）'
          : '$kind接口可达，但搜索「$_probeTitle」无结果（${ms}ms）';
    } catch (e) {
      sw.stop();
      return '连接失败（${sw.elapsedMilliseconds}ms）：$e';
    }
  }

  /// 测试用固定片名（弹幕聚合服务基本都收录）
  static const _probeTitle = '名侦探柯南';
  static const _probeEpisode = '第1集';

  /// 探测响应的候选条数（形态自适应，与搜索链同口径：一步式走宽松解析，
  /// 两跳式数 animes/episodes）
  static int _countHits(String body, String base) {
    if (isOneShot(base)) return parseCandidates(body, base).length;
    return _countTwoHopHits(body);
  }

  /// 两跳式搜索响应的候选条数（animes 下所有 episodes 之和）
  static int _countTwoHopHits(String body) {
    final json = JsonUtils.parse(body);
    if (json is! Map || json['animes'] is! List) return 0;
    var n = 0;
    for (final a in json['animes'] as List) {
      if (a is Map && a['episodes'] is List) {
        n += (a['episodes'] as List).length;
      }
    }
    return n;
  }
}

/// 搜索结果里的一条「剧集弹幕」候选（同名不同类型 = 多个 anime 各带其集）
class DanmakuCandidate {
  /// 两跳式的 episodeId；一步式候选为 -1（改走 [directUrl]）
  final int episodeId;
  final String animeTitle;
  final String episodeTitle;
  final String typeDesc; // 「电视剧」「电影」「番剧」等

  /// 一步式端点直接给的弹幕地址（非空时优先于 episodeId）
  final String directUrl;

  const DanmakuCandidate({
    required this.episodeId,
    required this.animeTitle,
    required this.episodeTitle,
    this.typeDesc = '',
    this.directUrl = '',
  });

  String get label {
    final head = typeDesc.isEmpty ? animeTitle : '[$typeDesc] $animeTitle';
    return episodeTitle.isEmpty ? head : '$head · $episodeTitle';
  }

  /// 手动匹配记忆的持久化（danmu-search）：候选整体 JSON 化存 setting box
  Map<String, dynamic> toJson() => {
        'episodeId': episodeId,
        'animeTitle': animeTitle,
        'episodeTitle': episodeTitle,
        'typeDesc': typeDesc,
        'directUrl': directUrl,
      };

  static DanmakuCandidate? fromJsonOrNull(String raw) {
    try {
      final v = JsonUtils.parse(raw);
      if (v is! Map) return null;
      return DanmakuCandidate(
        episodeId: (v['episodeId'] as num?)?.toInt() ?? -1,
        animeTitle: v['animeTitle']?.toString() ?? '',
        episodeTitle: v['episodeTitle']?.toString() ?? '',
        typeDesc: v['typeDesc']?.toString() ?? '',
        directUrl: v['directUrl']?.toString() ?? '',
      );
    } catch (_) {
      return null;
    }
  }
}
