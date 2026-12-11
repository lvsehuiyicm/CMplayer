import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter/widgets.dart' show GlobalKey, NavigatorState;

/// 嗅探纯逻辑层（docs/t4/SNIFFER-DESIGN.md）：
/// 候选治理：优先级 m3u8 > 直链格式 > 模糊特征；首命中后 1.5s 收集窗取最高优先级
/// （同级取最后出现）；自定义站点规则优先于内置特征；超时自动重试 1 次后转手动。
/// WebView UI 编排（嗅探页/Windows headless）见 pages/sniff/sniff_runner.dart。
abstract final class SnifferService {
  /// 全局导航 key（嗅探页弹出用），main.dart 挂到 GetMaterialApp.navigatorKey
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  // ============ URL 特征 ============

  /// 媒体后缀集（pup-sniffer 默认正则的扩展：+rm/wmv/mpg/m4a/mp3 升格
  /// 直链档，2026-10-11 嗅探强化二轮；+mpd(DASH)/aac 三轮）
  static final RegExp _extRe = RegExp(
      r'\.(m3u8|mp4|flv|mkv|avi|rm|wmv|mpg|m4a|mp3|mpd|aac)([?#]|$)',
      caseSensitive: false);

  /// m3u8 强特征（2026-10-12 U酷实锤回归修复）：`m3u8-parser.min.js` 这类
  /// 含 m3u8 字样的脚本文件被裸 contains 误抬最高档，慢站校验超时
  /// fail-open 后假地址直取——必须是「.m3u8 或 /m3u8 后跟边界（?&#/.
  /// 或结尾）」才算流特征；`type=m3u8&` 无点/斜前缀保持档 1 弱特征
  static final RegExp _m3u8Strong =
      RegExp(r'(?:\.|/)m3u8([?&#/.]|$)', caseSensitive: false);

  /// 候选优先级：3=m3u8/抖音系 tos 流 > 2=直链格式 > 1=模糊特征；0=非媒体
  static int priorityOf(String url) {
    final lower = url.toLowerCase().split('#').first;
    // 分片永不作候选（2026-12-10 拔刺实锤 trace_174/177）：播放器
    // 的 .ts/.m4s 分片请求被当弱命中收进候选，同级「取最后」把
    // 先到的清单挤掉，播出来只有几十秒。分片不是流，清单才是。
    final path = lower.split('?').first;
    if (path.endsWith('.ts') || path.endsWith('.m4s')) return 0;
    // 图片永不作候选（2026-12-11 trace_22 定罪）：byteimg 图片对象
    // 路径含 obj/tos 被旧 tos 规则误判 p=3，3 张图占满候选池，
    // 真流（bytetos tos-cn-v 无后缀）落 rawPool 且探测被候选非空
    // 挡住，解析竞速 15s 先死、嗅探 35s 才探到真流。
    if (path.endsWith('.gif') ||
        path.endsWith('.jpg') ||
        path.endsWith('.jpeg') ||
        path.endsWith('.png') ||
        path.endsWith('.webp') ||
        path.endsWith('.svg') ||
        path.endsWith('.ico')) {
      return 0;
    }
    if (_m3u8Strong.hasMatch(lower) ||
        // 抖音系 CDN 无后缀流路径特征：只认视频对象标记
        // （tos-cn-v / video/tos），obj/tos 含图片对象（tos-cn-i）
        // 不可单独作流特征（trace_22 同上定罪）
        lower.contains('video/tos') ||
        lower.contains('tos-cn-v')) {
      return 3;
    }
    if (_extRe.hasMatch(lower) || lower.startsWith('rtmp://')) return 2;
    if (lower.contains('type=m3u8') ||
        lower.contains('url=m3u8') ||
        lower.contains('.mp3') ||
        lower.contains('.aac')) {
      return 1;
    }
    return 0;
  }

  /// 噪音过滤：广告/前插/过短链接 + 壳页/网页误配守卫
  /// （pup-sniffer 同款：`url=http`/`v=http` 参数嵌套=中转壳页、
  /// .css/.html/.js=样式/网页/脚本资源，命中媒体正则也要排除——
  /// 原生拦截收全部子资源后 .js 必拦，2026-10-12 U酷实锤）
  static bool isNoise(String url) {
    final lower = url.toLowerCase();
    return lower.contains('/ad/') ||
        lower.contains('preroll') ||
        lower.contains('url=http') ||
        lower.contains('v=http') ||
        lower.contains('.css') ||
        lower.contains('.html') ||
        lower.contains('.js') ||
        url.length < 30;
  }

  /// 旧特征匹配（兼容保留）
  static bool isMediaUrl(String url) => priorityOf(url) > 0;

  /// 静态资源后缀（2026-10-12 二道防线）：探测超时 fail-open 前判定
  /// ——js/css/网页/图片/字体超时也大概率是资源而非流（U酷实锤：
  /// m3u8-parser.min.js 慢站 500ms 超时被当直链直取）
  static final RegExp _assetRe = RegExp(
      r'\.(js|css|html?|png|jpe?g|gif|svg|ico|woff2?|map)([?#]|$)',
      caseSensitive: false);

  static bool looksLikeAsset(String url) =>
      _assetRe.hasMatch(url.toLowerCase().split('#').first);

  // ============ 壳解析页剥壳 ============

  /// 解析站壳页参数名（值形态 `?url=<目标>`）：命中且参数值是 http(s) URL
  /// 时，目标往往是真正的播放页/直链——壳页自身常把它当媒体源喂给
  /// hls.js（目标是 HTML 播放页时 hls.js 解析失败，真实流请求永不发出，
  /// 采王2026 subojiexi 壳实锤：15s×2 轮 candidates=0）。
  static const _shellParamNames = {
    'url', 'v', 'vid', 'video', 'source', 'jx', 'play', 'link',
  };

  /// 剥壳：从嗅探页 URL 的 query 中取出「http 开头的参数目标」。
  /// 返回去重列表（保持参数顺序）；无合适参数返回空表——调用方按
  /// 「剥壳目标（探测后排序）优先、原壳页垫底」组织加载队列。
  static List<String> unwrapShellTargets(String pageUrl) {
    final Uri uri;
    try {
      uri = Uri.parse(pageUrl);
    } catch (_) {
      return const [];
    }
    final results = <String>[];
    void tryAdd(String? raw) {
      final v = raw?.trim() ?? '';
      // 只收完整 http(s) URL；短 id（vid=azpBpzYd 形态）不是可加载目标
      if (!v.startsWith('http')) return;
      // 值内嵌的转义（?url=https://a/b?url2=… 被 query 解析截断的形态）
      // Uri.queryParameters 已按 & 切分——无需再处理
      if (v == pageUrl) return;
      if (!results.contains(v)) results.add(v);
    }

    uri.queryParameters.forEach((k, v) {
      if (_shellParamNames.contains(k.toLowerCase())) tryAdd(v);
    });
    return results;
  }

  // ============ 站点自定义规则（GStorage.site 'sniffRules'） ============

  static Map<String, List<String>>? _rulesCache;

  static Map<String, List<String>> _loadRules() {
    _rulesCache ??= _readRules();
    return _rulesCache!;
  }

  static Map<String, List<String>> _readRules() {
    final raw = GStorage.site.get(SiteBoxKey.sniffRules);
    final map = <String, List<String>>{};
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v is List) {
          map[k.toString()] = v.whereType<String>().toList();
        }
      });
    }
    return map;
  }

  static List<String> rulesFor(String? siteKey) {
    if (siteKey == null) return const [];
    return _loadRules()[siteKey] ?? const [];
  }

  static Map<String, List<String>> allRules() =>
      Map<String, List<String>>.from(_loadRules());

  static void setRules(String siteKey, List<String> rules) {
    final map = _loadRules();
    if (rules.isEmpty) {
      map.remove(siteKey);
    } else {
      map[siteKey] = rules;
    }
    _rulesCache = map;
    GStorage.site.put(SiteBoxKey.sniffRules, map);
  }

  // ============ 全局嗅探规则（按域名匹配） ============

  /// 全局规则（2026-10-19 溯源核定为本仓实现；规则**字段结构**与 TVBox
  /// 生态的全局规则格式互通——用户可直接粘贴该生态现成规则，仅字段
  /// 名为互操作契约）：不绑源，按「当前页域名 + 剥壳参数域名」两层匹配
  /// ——壳页 url= 参数的域名才是真播放站；include 命中直收、exclude
  /// 命中即弃、script 随页注入（模拟点击/翻页类站点的自定义动作）。
  static List<Map<String, dynamic>>? _globalRulesCache;

  static List<Map<String, dynamic>> _loadGlobalRules() {
    _globalRulesCache ??= _readGlobalRules();
    return _globalRulesCache!;
  }

  static List<Map<String, dynamic>> _readGlobalRules() {
    final raw = GStorage.site.get(SiteBoxKey.sniffGlobalRules);
    if (raw is List) {
      return raw
          .whereType<Map>()
          .map(Map<String, dynamic>.from)
          .toList();
    }
    return [];
  }

  static List<Map<String, dynamic>> allGlobalRules() =>
      List<Map<String, dynamic>>.from(_loadGlobalRules());

  /// 全局规则存写（整表替换，UI 侧维护）
  static void setGlobalRules(List<Map<String, dynamic>> rules) {
    _globalRulesCache = rules;
    GStorage.site.put(SiteBoxKey.sniffGlobalRules, rules);
  }

  /// 规则模式匹配：先字面包含（快路径），未中再按大小写不敏感正则试
  /// （非法正则忽略）——hosts/include/exclude 统一走它
  static bool containsOrRegex(String text, String pattern) {
    if (pattern.isEmpty) return false;
    if (text.contains(pattern)) return true;
    try {
      return RegExp(pattern, caseSensitive: false).hasMatch(text);
    } catch (_) {
      return false;
    }
  }

  /// 取页面命中的全局规则集：规则 hosts 对「当前页 host + 剥壳参数
  /// （url=/v=/vid= 等的 http 目标）host」两层匹配——壳页自身域名
  /// 通常不命中，藏在参数里的播放站域名才命中
  static List<Map<String, dynamic>> globalRulesFor(String pageUrl) {
    final rules = _loadGlobalRules();
    if (rules.isEmpty) return const [];
    final pageHosts = <String>{};
    String? hostOf(String u) {
      try {
        final h = Uri.parse(u).host;
        return h.isEmpty ? null : h;
      } catch (_) {
        return null;
      }
    }

    final main = hostOf(pageUrl);
    if (main != null) pageHosts.add(main);
    for (final t in unwrapShellTargets(pageUrl)) {
      final h = hostOf(t);
      if (h != null) pageHosts.add(h);
    }
    if (pageHosts.isEmpty) return const [];
    return rules.where((r) {
      final hs = (r['hosts'] as List?)?.whereType<String>() ?? const [];
      return hs.any((h) => pageHosts.any((page) => containsOrRegex(page, h)));
    }).toList();
  }

  /// 命中规则的合并三件套（collector 消费 include/exclude，runner 消费 script）
  static ({List<String> includes, List<String> excludes, List<String> scripts})
      mergedGlobalRules(String pageUrl) {
    final includes = <String>[];
    final excludes = <String>[];
    final scripts = <String>[];
    for (final r in globalRulesFor(pageUrl)) {
      includes.addAll((r['include'] as List?)?.whereType<String>() ?? const []);
      excludes.addAll((r['exclude'] as List?)?.whereType<String>() ?? const []);
      final s = r['script'];
      if (s is String && s.trim().isNotEmpty) scripts.add(s);
    }
    return (includes: includes, excludes: excludes, scripts: scripts);
  }
}
