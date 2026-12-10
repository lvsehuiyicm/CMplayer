import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:archive/archive.dart' show GZipDecoder;
import 'package:collection/collection.dart' show IterableExtension;
import 'package:crypto/crypto.dart' show md5;
import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:ds_player/services/t4/live_service.dart'
    show LiveChannel, LiveGroup, LiveSource, EpgChannel, EpgProgram;
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:xml/xml.dart';

/// XMLTV 解析结果 + 频道匹配（照抄 FongMi/TV EpgParser 的匹配策略：
/// XMLTV channel id 直查 → display-name 别名 → 与本地频道 tvg-id/tvg-name/
/// 频道名三级对表；匹配不上的频道不显示节目）
class EpgGuide {
  /// xmltv channel id → 节目表
  final Map<String, List<EpgProgram>> byId;

  /// 归一化别名（display-name 与 id 自身都入表）→ xmltv channel id
  final Map<String, String> aliasToId;

  /// 紧凑别名（去空白/连字符/括号等）→ xmltv channel id（前缀模糊表；
  /// 有序登记，先到先得——歧义场景取先出现者）
  final Map<String, String> compactToId;

  const EpgGuide(this.byId, this.aliasToId, this.compactToId);

  static String _norm(String s) =>
      s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');

  /// 紧凑归一：去空白/连字符/点号/下划线/冒号/中英文括号与书名号——
  /// "CCTV-1综合" 与 "CCTV1" 的公共形态（前缀模糊的对照基础，
  /// 2026-10-16 EPG-SERVICE 批次）
  static String _compact(String s) => s
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\-·_.,:：;；()（）\[\]【】]+'), '');

  /// 解析 XMLTV 文本；无有效节目返回 null
  static EpgGuide? parse(String xmlText) {
    XmlDocument doc;
    try {
      doc = XmlDocument.parse(xmlText);
    } catch (e) {
      debugPrint('[epg] xml parse failed: $e');
      return null;
    }
    final byId = <String, List<EpgProgram>>{};
    final aliasToId = <String, String>{};
    final compactToId = <String, String>{};

    // <channel id=..><display-name>..</display-name><icon src=../></channel>
    final idSet = <String>{};
    for (final ch in doc.findAllElements('channel')) {
      final id = ch.getAttribute('id')?.trim() ?? '';
      if (id.isEmpty) continue;
      idSet.add(id);
      aliasToId.putIfAbsent(_norm(id), () => id);
      compactToId.putIfAbsent(_compact(id), () => id);
      for (final dn in ch.findElements('display-name')) {
        final name = dn.innerText.trim();
        if (name.isEmpty) continue;
        aliasToId.putIfAbsent(_norm(name), () => id);
        compactToId.putIfAbsent(_compact(name), () => id);
      }
    }

    for (final pr in doc.findAllElements('programme')) {
      final id = pr.getAttribute('channel')?.trim() ?? '';
      if (id.isEmpty) continue;
      final start = _parseTime(pr.getAttribute('start') ?? '');
      final stop = _parseTime(pr.getAttribute('stop') ?? '');
      if (start == null || stop == null || !stop.isAfter(start)) continue;
      final title = pr.findElements('title').firstOrNull?.innerText.trim() ??
          pr.findElements('desc').firstOrNull?.innerText.trim() ??
          '';
      if (title.isEmpty) continue;
      byId.putIfAbsent(id, () => []).add(
            EpgProgram(title: title, start: start, end: stop),
          );
      // programme 里出现但 channel 段缺失的 id 也接受直查
      if (!idSet.contains(id)) {
        aliasToId.putIfAbsent(_norm(id), () => id);
        compactToId.putIfAbsent(_compact(id), () => id);
      }
    }
    if (byId.isEmpty) return null;
    for (final list in byId.values) {
      list.sort((a, b) => a.start.compareTo(b.start));
    }
    return EpgGuide(byId, aliasToId, compactToId);
  }

  /// XMLTV 时间：`yyyyMMddHHmmss [±HHMM]`（无偏移按本机时区；有偏移换算）
  static DateTime? _parseTime(String raw) {
    final m = RegExp(r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})?'
            r'(?:\s*([+-])(\d{2}):?(\d{2})?)?')
        .firstMatch(raw.trim());
    if (m == null) return null;
    final y = int.parse(m.group(1)!),
        mo = int.parse(m.group(2)!),
        d = int.parse(m.group(3)!),
        h = int.parse(m.group(4)!),
        mi = int.parse(m.group(5)!),
        se = int.tryParse(m.group(6) ?? '') ?? 0;
    final sign = m.group(7);
    if (sign == null) return DateTime(y, mo, d, h, mi, se); // 无偏移=本机时区
    final off = Duration(
      hours: int.parse(m.group(8)!),
      minutes: int.tryParse(m.group(9) ?? '') ?? 0,
    );
    final utc = DateTime.utc(y, mo, d, h, mi, se);
    return (sign == '+' ? utc.subtract(off) : utc.add(off)).toLocal();
  }

  /// 按频道对表（2026-10-16 EPG-SERVICE 批次升级为四级）：
  /// ①精确（tvgId → tvgName → 频道名直查/归一别名）→ ②紧凑前缀模糊
  /// （频道名带后缀对上干净名表："CCTV10科教"→表 "CCTV10"；**最长前缀
  /// 优先**——同时候选 CCTV1/CCTV10 时取更长的，防 "CCTV10" 吃错表；
  /// 表名 ≥2 字符防单字误配）。仅单向（频道名以表名开头）：反向
  /// "CCTV1" 打头吃 "CCTV10" 的路径不放行
  EpgChannel? match(LiveChannel ch) {
    final keys = [ch.tvgId, ch.tvgName, ch.name].where((k) => k.isNotEmpty);
    for (final key in keys) {
      final id = byId.containsKey(key) ? key : aliasToId[_norm(key)];
      if (id == null) continue;
      final list = byId[id];
      if (list != null && list.isNotEmpty) return EpgChannel(list);
    }
    for (final key in keys) {
      final compactKey = _compact(key);
      if (compactKey.length < 2) continue;
      String? best;
      var bestLen = 0;
      for (final e in compactToId.entries) {
        if (e.key.length < 2 || e.key.length <= bestLen) continue;
        if (!byId.containsKey(e.value)) continue;
        if (compactKey.startsWith(e.key)) {
          best = e.value;
          bestLen = e.key.length;
        }
      }
      if (best != null) {
        final list = byId[best];
        if (list != null && list.isNotEmpty) return EpgChannel(list);
      }
    }
    return null;
  }

  /// 把节目表附到全部频道（reload 后调用；匹配不上保持 null）
  void attach(List<LiveGroup> groups) {
    for (final g in groups) {
      for (final ch in g.channels) {
        ch.epg = match(ch);
      }
    }
  }
}

/// EPG 拉取与缓存（照抄 FongMi/TV EpgParser 的缓存策略：落盘 + 当日有效 +
/// 6 小时过期重拉 + 失效回退旧缓存；gzip 自动识别解压）。
///
/// **候选链（2026-10-16 EPG-SERVICE 批次，「稳定 EPG 服务」语义）**：
/// 整表 = 源 `epg` 字段 > m3u 头 `url-tvg` > 全局兜底（Pref.epgGlobalUrl）；
/// 逐频道模板 = 源 `epg` 字段 > 全局兜底。逐级尝试、先成功者胜——源作者
/// 配的坏了自动落到全局公共源。[Pref.epgFollowInterface] 关 = 跳过源字段
/// （仅用全局兜底，用户显式选择）。
///
/// **熔断（降级保障，同批次追加）**：某 EPG 地址连续网络失败达阈值 →
/// 临时冷却期内**不再发起网络**（陈旧缓存仍兜底服务），防「接口 EPG 挂了
/// 之后每个频道都等一轮超时」。成功即复位。冷却按模板键控（逐频道的
/// 各名字变体共享一个键——否则失败计数被打散，熔断永不触发）。
abstract final class EpgService {
  static const _refreshAfter = Duration(hours: 6);
  static const _retention = Duration(days: 7);

  /// 整表拉取超时（含大文件全量 XMLTV）
  static const _guideTimeout = Duration(seconds: 20);

  /// 逐频道拉取超时（DIYP 小响应；要短——挂死的接口 EPG 不能拖着每个
  /// 频道等 20s。FongMi TIMEOUT_EPG=5s 同向，这里给 8s 留弱网余量）
  static const _channelTimeout = Duration(seconds: 8);

  static const _breakerThreshold = 2; // 连续失败数
  static const _breakerCooldown = Duration(minutes: 30); // 冷却期

  // ============ 熔断状态（内存态；重启后首频道重新探测一轮即可自愈）====
  static final Map<String, ({int fails, DateTime? cooldownUntil})> _breaker = {};

  /// 该地址（或模板键）是否处于熔断冷却中
  static bool isCoolingUrl(String key) {
    final e = _breaker[key];
    if (e == null || e.cooldownUntil == null) return false;
    // 等于或已过冷却截止 = 放行（边界含等于：冷却期满即恢复探测）
    if (!DateTime.now().isBefore(e.cooldownUntil!)) {
      _breaker.remove(key); // 冷却期满自动放行（重新探测）
      return false;
    }
    return true;
  }

  static void _recordFailure(String key) {
    final prev = _breaker[key]?.fails ?? 0;
    final fails = prev + 1;
    _breaker[key] = (
      fails: fails,
      cooldownUntil: fails >= _breakerThreshold
          ? DateTime.now().add(_breakerCooldown)
          : null,
    );
    if (fails >= _breakerThreshold) {
      debugPrint('[epg] breaker OPEN for $key ($fails consecutive fails, '
          'cooldown ${_breakerCooldown.inMinutes}min)');
    }
  }

  static void _recordSuccess(String key) => _breaker.remove(key);

  // ===== 测试注入口（生产不调用；@visibleForTesting 语义，保持公开避免
  // 测试再开库层口子）=====
  static void resetBreakerForTest() => _breaker.clear();
  static void recordFailureForTest(String key) => _recordFailure(key);
  static void recordSuccessForTest(String key) => _recordSuccess(key);
  static void forceExpireCooldownForTest(String key) {
    final e = _breaker[key];
    if (e != null) {
      _breaker[key] = (fails: e.fails, cooldownUntil: DateTime.now());
    }
  }

  static Future<Directory> _cacheDir() async =>
      Directory('$appSupportDirPath/epg_cache')..createSync(recursive: true);

  /// 清空 EPG 磁盘缓存（清理缓存用；缓存可重建，下次拉 EPG 时重下）。
  static Future<void> clearDisk() async {
    try {
      final dir = Directory('$appSupportDirPath/epg_cache');
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  static String cacheNameOf(String url) =>
      '${md5.convert(utf8.encode(url))}.xml';

  static bool isTemplate(String url) =>
      url.contains('{name}') || url.contains('{id}') || url.contains('{ch}');

  /// 整表候选链（纯函数可测）：跟随模式 = 源字段 > m3u url-tvg > 全局兜底；
  /// 非跟随 = 仅全局兜底。模板形态（逐频道专用）不进整表链
  static List<String> guideCandidates({
    required String sourceEpg,
    required String m3uEpgUrl,
    required String globalUrl,
    required bool followSource,
  }) =>
      [
        if (followSource && sourceEpg.isNotEmpty && !isTemplate(sourceEpg))
          sourceEpg,
        if (followSource && m3uEpgUrl.isNotEmpty && !isTemplate(m3uEpgUrl))
          m3uEpgUrl,
        if (globalUrl.isNotEmpty && !isTemplate(globalUrl)) globalUrl,
      ];

  /// 逐频道模板候选链（纯函数可测）：跟随 = 源模板 > 全局模板；
  /// 非跟随 = 仅全局模板
  static List<String> templateCandidates({
    required String sourceEpg,
    required String globalUrl,
    required bool followSource,
  }) =>
      [
        if (followSource && isTemplate(sourceEpg)) sourceEpg,
        if (isTemplate(globalUrl)) globalUrl,
      ];

  /// 拉取（带缓存）并解析整表 XMLTV。候选链逐级尝试（源配置 > m3u url-tvg
  /// > 全局兜底），全失败返回 null
  static Future<EpgGuide?> load(LiveSource src, {String? m3uEpgUrl}) async {
    final candidates = guideCandidates(
      sourceEpg: src.epg,
      m3uEpgUrl: m3uEpgUrl ?? '',
      globalUrl: Pref.epgGlobalUrl,
      followSource: Pref.epgFollowInterface,
    );
    for (final raw in candidates) {
      var url = raw;
      // 日模板：电视级 EPG 只取今天（当日节目单足够「正在播/下一档」）
      if (url.contains('{date}')) {
        url = url.replaceAll('{date}', _todayDash());
      }
      final text = await _fetchWithCache(url);
      if (text == null) continue;
      final guide = EpgGuide.parse(text);
      if (guide != null) return guide;
    }
    return null;
  }

  static String _todayDash() {
    final now = DateTime.now();
    return '${now.year}-${now.month.toString().padLeft(2, '0')}'
        '-${now.day.toString().padLeft(2, '0')}';
  }

  /// 按频道的日接口形态懒拉（play 路径调用）。候选链 = 源 `epg` 模板 >
  /// 全局兜底模板（[Pref.epgFollowInterface] 关则跳过源模板）；命中判定
  /// 同时挡「未提供」占位响应（51zmt 未匹配返回 channel_name=未提供 +
  /// 占位档）。占位符照 FongMi Channel 级 epg 语义：`{id}` → tvgId、
  /// `{name}`/`{ch}` → tvgName（空则频道名）、`{date}` → yyyy-MM-dd；
  /// **名容错**：干净名（清后缀）作为次选再试一轮；
  /// **熔断按模板键控**（各名字变体共享失败计数）
  static Future<EpgChannel?> loadForChannel(LiveSource src, LiveChannel ch) async {
    final templates = templateCandidates(
      sourceEpg: src.epg,
      globalUrl: Pref.epgGlobalUrl,
      followSource: Pref.epgFollowInterface,
    );
    if (templates.isEmpty) return null;
    final date = _todayDash();
    for (final tmpl in templates) {
      // 名变体（2026-10-17 实测扩容）：每个基名（tvgName/频道名）按
      // 「原名 → 干净名候选」就近尝试——51zmt 接口只认紧凑标准名
      // （`CCTV-1 综合`/`CCTV1综合`/`CCTV1高清`/`湖南卫视高清` 直传一律
      // 「未提供」占位；`CCTV1`/`CCTV5+`/`湖南卫视` 才命中共 7 形态实测），
      // 112114 容忍带后缀原名（原名优先即零额外请求）
      final variants = <String>[];
      void push(String v) {
        final s = v.trim();
        if (s.isNotEmpty && !variants.contains(s)) variants.add(s);
      }

      for (final base in [ch.tvgName, ch.name]) {
        push(base);
        for (final v in epgNameVariants(base)) {
          push(v);
        }
      }
      for (final variant in variants) {
        final url = tmpl
            .replaceAll('{date}', date)
            .replaceAll('{id}', Uri.encodeComponent(ch.tvgId))
            .replaceAll('{name}', Uri.encodeComponent(variant))
            .replaceAll('{ch}', Uri.encodeComponent(variant));
        final epg = _parseChannelJson(
          await _fetchWithCache(url,
              breakerKey: tmpl, timeout: _channelTimeout),
          date,
        );
        if (epg != null) return epg;
      }
    }
    return null;
  }

  /// 频道名 → EPG 接口名变体（干净名候选，纯函数可测）：51zmt 等接口只认
  /// 紧凑标准名，源侧异形名直传必「未提供」（2026-10-17 实测 7 形态）。
  /// 按序生成（更接近标准名者先试）：
  /// ①字母台标+频道号紧凑名：`CCTV-1 综合`→`CCTV1`、
  ///   `CCTV-5+ 体育赛事`→`CCTV5+`、`CCTV13新闻`→`CCTV13`；
  /// ②画质后缀剥离：`湖南卫视高清`→`湖南卫视`、`CCTV-1 综合高清`→`CCTV-1 综合`
  /// 无变化返回空（原名不入结果——调用方先试原名，重复无意义）
  static List<String> epgNameVariants(String name) {
    final t = name.trim();
    if (t.isEmpty) return const [];
    final out = <String>[];
    void add(String v) {
      final s = v.trim();
      if (s.isNotEmpty && s != t && !out.contains(s)) out.add(s);
    }

    // ① 紧凑标准名（连字符/空格可选，末尾 +/K 保留）
    final m = RegExp(r'^([A-Za-z]+)\s*-?\s*(\d+)\s*([+K]?)',
            caseSensitive: false)
        .firstMatch(t);
    if (m != null) add('${m.group(1)!}${m.group(2)!}${m.group(3)!}');

    // ② 画质后缀剥离
    add(t.replaceAll(
        RegExp(r'\s*(高清|标清|超清|蓝光|4K|HD)$', caseSensitive: false), ''));
    return out;
  }

  /// DIYP 形态响应解析：`{channel_name, date, epg_data:[{start,end,title}]}`。
  /// 挡占位：channel_name=未提供 / 全档标题含「暂未提供」→ 视为未命中；
  /// 标题尾部广告后缀（`--免费使用`）剥除
  static EpgChannel? _parseChannelJson(String? text, String date) {
    if (text == null) return null;
    final json = JsonUtils.parseMap(text);
    if (json == null) {
      // 非 JSON：可能是 XMLTV 单频道文件，走通用解析后附首频道
      final guide = EpgGuide.parse(text);
      final first = guide?.byId.values.firstOrNull;
      return first == null ? null : EpgChannel(first);
    }
    final channelName = json['channel_name']?.toString() ?? '';
    if (channelName.contains('未提供')) return null; // 占位响应 = 未命中
    final list = (json['epg_data'] ?? json['data'] ?? json['list']) as List?;
    if (list == null) return null;
    final programs = <EpgProgram>[];
    var placeholderCount = 0;
    for (final e in list) {
      if (e is! Map) continue;
      final start = _parseDayTime(date, e['start']?.toString() ?? '');
      final end = _parseDayTime(date, e['end']?.toString() ?? '')
          // 跨零点档（end < start）按次日
          ?? start;
      var title = (e['title'] ?? e['name'] ?? '').toString().trim();
      // 51zmt 广告后缀剥除
      title = title.replaceAll(RegExp(r'\s*--免费使用\s*$'), '');
      if (title.contains('暂未提供节目预告')) placeholderCount++;
      if (start == null || title.isEmpty) continue;
      var stop = end ?? start.add(const Duration(hours: 1));
      if (!stop.isAfter(start)) stop = stop.add(const Duration(days: 1));
      programs.add(EpgProgram(title: title, start: start, end: stop));
    }
    if (programs.isEmpty) return null;
    if (placeholderCount == programs.length) return null; // 全占位 = 未命中
    programs.sort((a, b) => a.start.compareTo(b.start));
    return EpgChannel(List.unmodifiable(programs));
  }

  /// `HH:mm[:ss]` → 当日 DateTime
  static DateTime? _parseDayTime(String date, String hm) {
    final m = RegExp(r'^(\d{1,2}):(\d{2})').firstMatch(hm.trim());
    if (m == null) return null;
    final d = DateTime.tryParse(date);
    if (d == null) return null;
    return DateTime(d.year, d.month, d.day, int.parse(m.group(1)!),
        int.parse(m.group(2)!));
  }

  // ============ 缓存 ============

  /// 带缓存取文本。[breakerKey] = 熔断键（逐频道传模板——各名字变体共享
  /// 失败计数）；[timeout] = 本次网络超时。
  /// 熔断中：**不发网络**（陈旧缓存仍可兜底服务）；失败计数在成功时复位。
  static Future<String?> _fetchWithCache(
    String url, {
    String? breakerKey,
    Duration timeout = _guideTimeout,
  }) async {
    final key = breakerKey ?? url;
    File? cache;
    try {
      final dir = await _cacheDir();
      cache = File('${dir.path}/${cacheNameOf(url)}');
      final fresh = cache.existsSync() && _isFresh(cache);
      if (fresh) return cache.readAsStringSync(); // 新鲜缓存零网络
      // 熔断冷却中：跳过网络（死源不再拖每个频道等超时），陈旧缓存兜底
      if (isCoolingUrl(key)) {
        return cache.existsSync() ? cache.readAsStringSync() : null;
      }
      try {
        final bytes = await _download(url, timeout: timeout);
        final text = _decodeBody(bytes);
        cache.writeAsStringSync(text, flush: true);
        _pruneCache(dir);
        _recordSuccess(key);
        return text;
      } catch (e) {
        debugPrint('[epg] download failed ($key): $e');
        _recordFailure(key);
        if (cache.existsSync()) return cache.readAsStringSync();
        return null;
      }
    } catch (e) {
      debugPrint('[epg] cache read failed: $e');
      return null;
    }
  }

  /// 当日有效 + 未超 6 小时（FongMi 同口径）
  static bool _isFresh(File f) {
    final now = DateTime.now();
    final t = f.lastModifiedSync();
    final today = DateTime(now.year, now.month, now.day);
    if (t.isBefore(today)) return false;
    return now.difference(t) < _refreshAfter;
  }

  static Future<List<int>> _download(String url,
      {Duration timeout = _guideTimeout}) async {
    final client = AppHttpClient.create();
    try {
      final auth = withBasicAuthUrl(url);
      final req = await client.getUrl(Uri.parse(auth.url));
      auth.headers?.forEach(req.headers.set);
      req.headers.set(HttpHeaders.userAgentHeader, 'DsPlayer/0.1');
      final res = await req.close().timeout(timeout);
      if (res.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${res.statusCode}', uri: Uri.parse(url));
      }
      final b = BytesBuilder(copy: false);
      await for (final chunk in res) {
        b.add(chunk);
      }
      return b.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  /// gzip（0x8B1F magic）自动解压；否则按 UTF-8（XMLTV 常见 gz 分发）
  static String _decodeBody(List<int> bytes) {
    var data = bytes;
    if (bytes.length > 2 && bytes[0] == 0x1F && bytes[1] == 0x8B) {
      try {
        data = const GZipDecoder().decodeBytes(bytes);
      } catch (e) {
        debugPrint('[epg] gzip decode failed, use raw: $e');
      }
    }
    return utf8.decode(data, allowMalformed: true);
  }

  /// 清超 7 天缓存（每次成功刷新时顺带，防无限累积）
  static void _pruneCache(Directory dir) {
    try {
      final now = DateTime.now();
      for (final f in dir.listSync().whereType<File>()) {
        if (!f.path.endsWith('.xml')) continue;
        if (now.difference(f.lastModifiedSync()) > _retention) {
          f.deleteSync();
        }
      }
    } catch (_) {}
  }
}
