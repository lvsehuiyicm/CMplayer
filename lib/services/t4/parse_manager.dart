import 'package:ds_player/utils/json_utils.dart';
import 'dart:async' show Completer, TimeoutException, Timer, unawaited;
import 'dart:convert' show JsonEncoder, utf8;
import 'dart:io' show HttpClient, HttpHeaders;

import 'package:collection/collection.dart';
import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:ds_player/http/browser_ua.dart';
import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:ds_player/services/t4/parser_service.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:get/get.dart';

/// jx 解析器管理（docs/t4/PARSE-MANAGE-DESIGN.md）：
/// T4Parser 模型（TVBox parses 形态）+ 官源平台判定表 + ParseManager 常驻服务
/// + 解析轮询编排纯函数。
/// 本文件禁止 import pages/（services → pages 反向依赖）：嗅探能力以函数类型
/// 注入，宿主层（detail_controller）把 SniffRunner.webSniff 适配后传入。

/// 单解析器超时硬顶（D5 裁决）：json 型请求 / 嗅探型嗅探均 15s，超时 = 该
/// 解析器失败；竞速下总时长最坏 1×15s（2.1.20 之前顺序轮询是 N×15s）
const Duration kParserTimeout = Duration(seconds: 15);

/// json 型解析请求默认 UA（DrPlayer/TVBox 同款，被 p.header 逐键覆盖；
/// 值上移 BrowserUa.winChrome 单一来源——R4）
const String kDesktopChromeUa = BrowserUa.winChrome;

/// 探活测试目标页：仅用于拼接解析地址探测可达性（不真解析出片）
const String kProbeTarget =
    'https://v.qq.com/x/cover/mzc00200azkttu2/p0039i722ws.html';

/// jx 解析器（TVBox 生态 parses 条目同构：{name,url,type,ext:{flag},header}）
class T4Parser {
  T4Parser({
    required this.id,
    required this.name,
    required this.url,
    this.type = 0,
    List<String> flags = const [],
    Map<String, String> header = const {},
    this.enabled = true,
    this.fromProfile = false,
  })  : flags = List.unmodifiable(flags),
        header = Map.unmodifiable(header);

  factory T4Parser.newId({
    required String name,
    required String url,
    int type = 0,
    List<String> flags = const [],
    Map<String, String> header = const {},
    bool enabled = true,
    bool fromProfile = false,
  }) =>
      T4Parser(
        id: genId(),
        name: name,
        url: url,
        type: type,
        flags: flags,
        header: header,
        enabled: enabled,
        fromProfile: fromProfile,
      );

  /// `p_<microsecondsSinceEpoch>`；同微秒单调递增（批量导入防碰撞）
  static int _lastIdUs = 0;
  static String genId() {
    var us = DateTime.now().microsecondsSinceEpoch;
    if (us <= _lastIdUs) us = _lastIdUs + 1;
    _lastIdUs = us;
    return 'p_$us';
  }

  /// `p_<microsecondsSinceEpoch>`；导入冲突时重新生成
  final String id;
  final String name;

  /// 解析接口前缀；支持 {url} 占位（无占位 = 尾拼 enc(target)）
  final String url;

  /// 0=嗅探型（拼好后交 WebView 嗅探）1=json 型（GET 取直链）；
  /// TVBox parses 原生形态数字/字符串都有
  final int type;

  /// 支持的平台标识，空 = 未声明（官源场景不参与）
  final List<String> flags;

  /// 请求头（json 型 HTTP 注入；嗅探型本期不注入）
  final Map<String, String> header;
  bool enabled;

  /// true = 来自源配置 parses（只读项，不落用户列表）
  final bool fromProfile;

  bool get isJson => type == 1;

  /// 完整解析地址：{url} 占位替换；否则尾拼 encodeURIComponent(target)
  String buildTargetUrl(String target) {
    final enc = Uri.encodeComponent(target);
    return url.contains('{url}') ? url.replaceAll('{url}', enc) : url + enc;
  }

  /// TVBox 形态序列化（用户列表 parsers 键内层字段与导入导出共用）
  Map<String, dynamic> toDbMap() => {
        'id': id,
        'name': name,
        'url': url,
        'type': type,
        'ext': {'flag': flags.toList()},
        'header': header,
        'enabled': enabled,
      };

  /// TVBox parses 条目宽松解析：type 数字/字符串兼容、ext 为 Map 或 JSON 串、
  /// flag 数组或缺失、header 缺失，均不抛错
  factory T4Parser.fromTvboxMap(Map map, {bool fromProfile = false}) {
    final ext = _extOf(map['ext']);
    final flagRaw = ext['flag'];
    final typeRaw = map['type'];
    return T4Parser(
      id: map['id']?.toString() ?? '',
      name: map['name']?.toString() ?? '',
      url: map['url']?.toString() ?? '',
      type: typeRaw is num
          ? typeRaw.toInt()
          : int.tryParse(typeRaw?.toString() ?? '') ?? 0,
      flags: flagRaw is List
          ? flagRaw.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
          : const <String>[],
      header: _headerOf(map['header']),
      enabled: map['enabled'] != false,
      fromProfile: fromProfile,
    );
  }

  static Map<String, dynamic> _extOf(dynamic raw) {
    if (raw is Map) return Map<String, dynamic>.from(raw);
    if (raw is String && raw.startsWith('{')) {
      try {
        final decoded = JsonUtils.parse(raw);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return const {};
  }

  static Map<String, String> _headerOf(dynamic raw) {
    if (raw is! Map) return const {};
    return raw.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
  }

  T4Parser copyWith({
    String? id,
    String? name,
    String? url,
    int? type,
    List<String>? flags,
    Map<String, String>? header,
    bool? enabled,
  }) =>
      T4Parser(
        id: id ?? this.id,
        name: name ?? this.name,
        url: url ?? this.url,
        type: type ?? this.type,
        flags: flags ?? this.flags,
        header: header ?? this.header,
        enabled: enabled ?? this.enabled,
        fromProfile: fromProfile,
      );
}

/// json 直链解析结果：url + 播放请求头（TVBox 主流响应 {code,url,header}，
/// D7 裁决 header 透传到播放内核）
class ParserDirect {
  final String url;
  final Map<String, String> headers;
  const ParserDirect({required this.url, this.headers = const {}});
}

/// 官源平台判定（§2.3，2026-09-08 用户裁决优化，对齐 DrPlayer「是否正版」规则）：
/// jx=1 响应的 url（待解析页链接）**整串**命中平台域名即正版——目标页域名出现在
/// query 里（编码/未编码）同样命中。判定输入就是 jx url 本身，不看线路名。
abstract final class OfficialPlatforms {
  const OfficialPlatforms._();

  static const _table = [
    (flag: 'youku', label: '优酷', domains: ['youku.com']),
    (flag: 'qq', label: '腾讯', domains: ['qq.com']),
    (flag: 'iqiyi', label: '爱奇艺', domains: ['iqiyi.com']),
    (flag: 'mgtv', label: '芒果TV', domains: ['mgtv.com']),
    (flag: 'bilibili', label: '哔哩哔哩', domains: ['bilibili.com', 'b23.tv']),
    (flag: 'sohu', label: '搜狐', domains: ['sohu.com']),
    (flag: 'ixigua', label: '西瓜视频', domains: ['ixigua.com']),
    (flag: 'pptv', label: 'PPTV', domains: ['pptv.com']),
    (flag: 'migu', label: '咪咕视频', domains: ['miguvideo.com']),
    (flag: 'le', label: '乐视', domains: ['le.com']),
    (flag: '1905', label: '1905电影网', domains: ['1905.com']),
    (flag: 'fun', label: '风行', domains: ['fun.tv']),
  ];

  /// 域名 → 词边界正则（\b 前缀 + (?!\w) 后缀：example.com 不误命中 le.com，
  /// 而 v.qq.com 与 query 中编码形态的 qq.com 正常命中）
  static final List<({String flag, RegExp regex})> _matchers = [
    for (final e in _table)
      (
        flag: e.flag,
        regex: RegExp(
          [
            for (final d in e.domains)
              r'\b' + d.replaceAll('.', r'\.') + r'(?!\w)',
          ].join('|'),
          caseSensitive: false,
        ),
      ),
  ];

  /// 编辑 UI 可声明的平台 flag（官源专用池按此匹配）
  static const presetFlags = [
    'youku',
    'qq',
    'iqiyi',
    'mgtv',
    'bilibili',
    'sohu',
    'ixigua',
    'pptv',
    'migu',
    'le',
    '1905',
    'fun',
  ];

  /// 编辑 UI 的平台中文名
  static String? labelOf(String flag) =>
      _table.firstWhereOrNull((e) => e.flag == flag)?.label;

  /// 官源判定：url 整串命中任一平台域名（词边界，避免 example.com 误命中
  /// le.com 这类子串）即返回该平台 flag，否则 null。宽松度对齐 DrPlayer
  /// 「是否正版」正则：目标页域名出现在 query 里（编码/未编码）同样命中。
  static String? matchFlag(String url) {
    if (url.isEmpty) return null;
    for (final m in _matchers) {
      if (m.regex.hasMatch(url)) return m.flag;
    }
    return null;
  }
}

/// 嗅探能力注入（禁 pages/ 依赖）：命中返回直链，null = 未命中/失败。
/// [headers] 透传解析器 p.header（UA/Referer 注入嗅探页——部分解析站无
/// 正确头不出直链，2026-09-13 web 型解析适配）。
/// 宿主适配 SniffRunner.webSniff（SniffOutcome → String? 收口在此签名外）。
typedef ParseSniffer = Future<String?> Function(
  String url, {
  Duration? timeout,
  Map<String, String> headers,
});

/// 解析轮询编排结果（§3.2）
sealed class ParserPollResult {
  const ParserPollResult();
}

/// 命中：命中的解析器 + 直链 + 播放请求头（宿主合并源 headers 后
/// applyProxy 开播，并 toast 告知用户是哪个解析器成功）
class ParserPollHit extends ParserPollResult {
  final T4Parser parser;
  final ParserDirect direct;
  const ParserPollHit(this.parser, this.direct);
}

/// 官源且 flag 匹配池为空 → 提示配置解析，禁兜底（D2）
class ParserPollNeedConfig extends ParserPollResult {
  const ParserPollNeedConfig();
}

/// 官源池非空但全部失败 → 提示换线路/换解析，禁兜底（D2）
class ParserPollAllFailed extends ParserPollResult {
  const ParserPollAllFailed();
}

/// 非官源池空或全部失败 → 宿主走现状兜底（盲试已在 resolver 内做过，直接嗅探）
class ParserPollExhausted extends ParserPollResult {
  const ParserPollExhausted();
}

/// 轮询过期中断（PERF B1-3）：切集/换解析器后旧轮询在解析器边界主动
/// 停止——不再为无人消费的结果逐个开 WebView 空烧（单池 8 个 × 15s 上限）
class ParserPollStale extends ParserPollResult {
  const ParserPollStale();
}

/// 手选单跑失败（D6：明确指定语义，失败不轮询）
class ParserPollSingleFailed extends ParserPollResult {
  const ParserPollSingleFailed();
}

/// 解析轮询编排（§3.2 并行竞速逻辑，2.1.20）：池内解析器同时开试，先中
/// 先赢；全部失败才返回原有失败结果。顺序轮询最坏 N×15s（D5），竞速最坏
/// 1×15s。池由宿主用 [ParseManager.resolvePool] 取全量，flag 过滤与手选
/// 收敛在本函数内做（独立可测）。2.1.23 优雅窗：首中后多等 2 秒，收齐几路
/// 后按清单画质打分取最优（手选单跑跳过优雅窗）。
class ParserPoller {
  const ParserPoller._();

  /// 并行上限（2.2.62）：池子全开一轮跑完——原上限 5 使 6 个解析器
  /// 分两波、最坏约 30 秒（trace_159 奇奇 27 秒未出结果实锤）；池子
  /// 通常 ≤6，全开代价可控，且画质窗需要几路同时在跑才收得齐。
  static const _raceMaxConcurrent = 99;

  /// 画质窗（2.2.62，xu 裁决「竞速了又没有高清画质了」）：首中后最多
  /// 再等 8 秒收齐其余命中再按画质打分取最优——原 2 秒优雅窗太短，
  /// 高清那路常还没回来就定案；全部跑完则不等窗直接决断。
  static const _graceWindow = Duration(seconds: 8);

  /// 清单拉取单次上限（2.1.23）：命中即开拉，与优雅窗并行；须小于优雅窗，
  /// 窗关时拉取多半已出结果；超时/失败落到 URL 标记分。
  static const _scoreFetchTimeout = Duration(milliseconds: 1500);

  /// 决断时等评分的尾巴（2.1.23）：优雅窗提前收（全跑完）时仍在拉的清单
  /// 最多再等这么久，超时按 URL 标记分计，不拖起播。
  static const _scoreWaitAtDecision = Duration(milliseconds: 300);

  /// master 清单档位（2.1.23）：master 清单让 Exo 自适应爬升，档位高于
  /// 任何分档/标记；同档内按最高像素比、码率只作同像素 tiebreak。
  static const _masterScoreBase = 1000000000;

  /// 清单打分共享 HttpClient（2.1.23）：与解析器客户端同款构造
  /// （AppHttpClient.create），复用连接池。
  static final HttpClient _scoreClient = AppHttpClient.create(
    connectionTimeout: const Duration(seconds: 2),
    idleTimeout: const Duration(seconds: 10),
  );

  static Future<ParserPollResult> poll({
    required String parseUrl,
    required List<T4Parser> pool,
    String? platformFlag,
    String? manualId,
    ParseSniffer? sniff,
    Duration perParserTimeout = kParserTimeout,
    // 进度回调（2026-09-13 弹窗诊断需求）：每个解析器开试前回报该解析器
    // 与拼好的完整解析请求串——宿主据此在链接弹窗实时展示「正在尝试谁 +
    // 参与解析的链接」，用户可复制出来手动复测嗅探地址是否真的有问题。
    // 竞速下各解析器几乎同时开试，回调按候选顺序逐个触发；宿主进度文案
    // 按竞速口径显示「N 个解析接口同时尝试中」（2.1.21），命中后由
    // activeParse 接管显示胜出者。
    void Function(T4Parser parser, String requestUrl)? onTrying,
    // 过期守卫（PERF B1-3）：每个解析器开试前回调，true 即中断
    bool Function()? isStale,
  }) async {
    // 选择优先级（2026-09-08 官源识别优化）：手选明确指定 > 官源 flag 声明
    // 专用池 > 全池。官源专用池为空时回落全池——新平台（sohu/ixigua 等 7 个
    // 2026-09-08 新增识别）解析器普遍未声明 flag，严格过滤会让正版片直接报错；
    // 全池也为空才是 NeedConfig。官源始终禁嗅探兜底（AllFailed/NeedConfig）。
    var candidates = pool;
    if (manualId != null) {
      candidates = candidates.where((p) => p.id == manualId).toList();
    } else if (platformFlag != null) {
      final flagged =
          candidates.where((p) => p.flags.contains(platformFlag)).toList();
      if (flagged.isNotEmpty) candidates = flagged;
    }
    if (candidates.isEmpty) {
      if (manualId != null) return const ParserPollSingleFailed();
      return platformFlag != null
          ? const ParserPollNeedConfig()
          : const ParserPollExhausted();
    }
    // 并行竞速（2.1.20）+ 优雅窗（2.1.23）：同时开试，首中后多等 2 秒
    // 收齐几路再按画质打分取最优；手选只剩一个候选，本就单跑（D6 语义
    // 不变，跳过优雅窗）。输掉的路无法取消（webSniff 无取消入口）——
    // 沿用现状弃置行为，各自跑完后自行收尾、结果丢弃；不碰红名单
    // sniff_runner.dart。过期守卫：开试前查一次，收尾时再查一次（与
    // 顺序模式在下一轮边界查 isStale 的语义一致）。
    if (isStale?.call() ?? false) return const ParserPollStale();
    // 解析取证一次记全（2.2.62，xu 裁决）：开赛记池子构成、每路记
    // 命中/失败与耗时、决断记胜出者与分数——trace 里不再整段空白。
    DetailTrace.line(
      'parse-race',
      'pool=${candidates.map((p) => '${p.name}${p.isJson ? '(json)' : '(web)'}').join(',')} flag=${platformFlag ?? '-'}',
    );
    final raceSw = Stopwatch()..start();
    var started = 0;
    var finished = 0;
    final hits = <ParserPollHit>[];
    final scoreFutures = <Future<int>>[];
    Timer? graceTimer;
    // 决断点：全部跑完 / 优雅窗到时 / 过期——首中不再直接结算
    final race = Completer<void>();
    void finishRace() {
      graceTimer?.cancel();
      if (!race.isCompleted) race.complete();
    }

    void pump() {
      while (!race.isCompleted &&
          started < candidates.length &&
          started - finished < _raceMaxConcurrent &&
          !(isStale?.call() ?? false)) {
        final p = candidates[started];
        started++;
        onTrying?.call(p, p.buildTargetUrl(parseUrl));
        unawaited(_tryOne(p, parseUrl, sniff, perParserTimeout).then(
          (direct) {
            finished++;
            DetailTrace.line(
              direct != null ? 'parse-hit' : 'parse-fail',
              '${p.name} ms=${raceSw.elapsedMilliseconds}${direct != null ? ' url=${direct.url}' : ''}',
            );
            if (race.isCompleted) return;
            if (direct != null) {
              final hit = ParserPollHit(p, direct);
              hits.add(hit);
              // 命中即开评（与优雅窗并行跑，窗关时多半已出分）
              scoreFutures.add(_scoreHit(hit));
              if (candidates.length == 1) {
                // 手选单跑 / 池只剩 1 个：无可比，首中即播，不进优雅窗
                finishRace();
                return;
              }
              if (hits.length == 1) {
                // 首中：开优雅窗，再等 2 秒收其余命中
                graceTimer = Timer(_graceWindow, finishRace);
              }
              if (finished == started && started == candidates.length) {
                // 全跑完：不等窗，直接决断
                finishRace();
                return;
              }
              pump();
              return;
            }
            if (finished == started &&
                (started == candidates.length ||
                    (isStale?.call() ?? false))) {
              finishRace();
              return;
            }
            pump();
          },
        ));
      }
      if (!race.isCompleted &&
          finished == started &&
          (started == candidates.length || (isStale?.call() ?? false))) {
        finishRace();
      }
    }

    pump();
    await race.future;
    if (hits.isNotEmpty) {
      if (isStale?.call() ?? false) return const ParserPollStale();
      final scores = await _awaitScores(hits, scoreFutures);
      final best = _pickBest(hits, scores);
      DetailTrace.line(
        'parse-winner',
        '${best.parser.name} score=${scores[hits.indexOf(best)]} hits=${hits.length} waitedMs=${raceSw.elapsedMilliseconds}',
      );
      return best;
    }
    DetailTrace.line(
      'parse-none',
      'tried=${candidates.length} waitedMs=${raceSw.elapsedMilliseconds}',
    );
    if (isStale?.call() ?? false) return const ParserPollStale();
    if (manualId != null) return const ParserPollSingleFailed();
    return platformFlag != null
        ? const ParserPollAllFailed()
        : const ParserPollExhausted();
  }

  static Future<ParserDirect?> _tryOne(
    T4Parser p,
    String targetUrl,
    ParseSniffer? sniff,
    Duration timeout,
  ) async {
    try {
      if (p.isJson) {
        final direct = await ParserService.tryParseWith(p, targetUrl)
            .timeout(timeout);
        if (direct != null && !_isSegmentUrl(direct.url)) return direct;
        if (direct != null) {
          DetailTrace.line('parse-hit-rejected', '${p.name} segment');
        }
        // JSON 型回了非 JSON（多为网页型解析被配成 JSON 型，
        // trace_169 真帅/嗷呜实锤）：同轮回落嗅探，不让类型配错
        // 把活解析器误杀。嗅探自带一份超时预算。
        if (sniff == null) return null;
        DetailTrace.line('parse-sniff-fallback', p.name);
      }
      if (sniff == null) return null;
      // 嗅探预算独立于 json 预算（2026-12-11 trace_22 定罪）：77flv
      // 一类网页解析要走 WASM 加密→iframe 播放器页→取签名流地址，
      // 整链约 20s，15s 竞速预算在真流出现前先把这一路判死（嗅探
      // 35s 探到真流时竞速已结束）。嗅探相位给 30s，外层再加 5s
      // 给超时结算/探测收尾；json 相位仍 15s 不变。
      const sniffBudget = Duration(seconds: 30);
      final hit = await sniff(
        p.buildTargetUrl(targetUrl),
        timeout: sniffBudget,
        headers: p.header,
      ).timeout(sniffBudget + const Duration(seconds: 5));
      if (hit == null || hit.isEmpty) return null;
      // 分片命中不算命中（2026-12-10 拔刺实锤 trace_174）：嗅探抓到
      // 播放器的单个 .ts 分片当流返回，播出来只有几十秒。分片不是
      // 完整流，拒绝后竞速继续等别的解析器出真流。
      if (_isSegmentUrl(hit)) {
        DetailTrace.line('parse-hit-rejected', '${p.name} segment');
        return null;
      }
      return ParserDirect(url: hit);
    } on TimeoutException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 分片 URL 判定：路径以 .ts/.m4s 结尾的是 HLS/DASH 分片，
  /// 不是完整流（完整流是 m3u8/mpd 清单或 mp4 等整文件）。
  static bool _isSegmentUrl(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    return path.endsWith('.ts') || path.endsWith('.m4s');
  }

  /// 命中打分（2.1.23）：m3u8 命中拉清单头看 master 与否；拉不到/超时/
  /// 非 m3u8 落到 URL 画质标记。永不抛错（打分失败 = 低分，不炸编排）。
  static Future<int> _scoreHit(ParserPollHit hit) async {
    try {
      final url = hit.direct.url;
      if (url.toLowerCase().contains('.m3u8')) {
        final body = await _fetchPlaylistHead(url)
            .timeout(_scoreFetchTimeout, onTimeout: () => null);
        if (body != null) {
          final master = _parseMasterPlaylist(body);
          if (master != null) {
            // master 档位 + 最高像素（码率只作同像素 tiebreak）
            return _masterScoreBase +
                master.pixels * 1000 +
                (master.bandwidth ~/ 1000);
          }
        }
      }
    } catch (_) {
      // 拉取/解析异常 → 落到 URL 标记分
    }
    return _urlMarkerPixels(hit.direct.url);
  }

  /// 拉 m3u8 清单头（2.1.23）：只读前 8KB——master 清单的档位行都在文件
  /// 头部；状态码非 2xx / 异常返回 null。超时由调用方外层 timeout 截断。
  static Future<String?> _fetchPlaylistHead(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    try {
      final auth = withBasicAuthUrl(url);
      final req = await _scoreClient.getUrl(Uri.parse(auth.url));
      auth.headers?.forEach(req.headers.set);
      req.headers.set(HttpHeaders.userAgentHeader, kDesktopChromeUa);
      final resp = await req.close();
      if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
      final bytes = <int>[];
      await for (final chunk in resp) {
        bytes.addAll(chunk);
        if (bytes.length >= 8192) break;
      }
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  /// master 清单解析（2.1.23）：含 #EXT-X-STREAM-INF 即 master，取各档
  /// 最高像素（RESOLUTION=WxH）与最大码率；无该行 = 分档清单，返回 null。
  static ({int pixels, int bandwidth})? _parseMasterPlaylist(String body) {
    var found = false;
    var bestPixels = 0;
    var bestBandwidth = 0;
    for (final line in body.split('\n')) {
      final t = line.trim();
      if (!t.startsWith('#EXT-X-STREAM-INF:')) continue;
      found = true;
      final res = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(t);
      if (res != null) {
        final w = int.tryParse(res.group(1)!);
        final h = int.tryParse(res.group(2)!);
        if (w != null && h != null && w * h > bestPixels) {
          bestPixels = w * h;
        }
      }
      final bw = RegExp(r'BANDWIDTH=(\d+)').firstMatch(t);
      if (bw != null) {
        final b = int.tryParse(bw.group(1)!);
        if (b != null && b > bestBandwidth) bestBandwidth = b;
      }
    }
    if (!found) return null;
    return (pixels: bestPixels, bandwidth: bestBandwidth);
  }

  /// URL 画质标记打分（2.1.23）：分辨率数字/档位词 → 名义像素；无标记 = 0。
  /// 仅在清单拉不到时用；master 清单分高于任何标记。
  static int _urlMarkerPixels(String url) {
    final u = url.toLowerCase();
    if (u.contains('2160') || u.contains('4k') || u.contains('uhd')) {
      return 3840 * 2160;
    }
    if (u.contains('1440') || u.contains('2k') || u.contains('qhd')) {
      return 2560 * 1440;
    }
    if (u.contains('1080') || u.contains('fhd')) return 1920 * 1080;
    if (u.contains('720')) return 1280 * 720;
    if (u.contains('480')) return 854 * 480;
    if (u.contains('360')) return 640 * 360;
    if (u.contains('hd')) return 1920 * 1080;
    if (u.contains('sd')) return 854 * 480;
    if (u.contains('ld')) return 640 * 360;
    // 码率标记：分隔符 + 3–5 位数字 + k（如 _5000k.m3u8）
    final bitrate = RegExp(r'[._\-/](\d{3,5})k(?:[._\-/?#]|$)').firstMatch(u);
    if (bitrate != null) {
      final kbps = int.tryParse(bitrate.group(1)!) ?? 0;
      if (kbps >= 8000) return 1920 * 1080;
      if (kbps >= 4000) return 1280 * 720;
      if (kbps >= 2000) return 854 * 480;
      if (kbps > 0) return 640 * 360;
    }
    return 0;
  }

  /// 决断时等评分（2.1.23）：优雅窗提前收（全跑完）时仍在拉的清单最多再等
  /// 这么久，超时按 URL 标记分计，不拖起播；并行等，耗时取最长一路。
  static Future<List<int>> _awaitScores(
    List<ParserPollHit> hits,
    List<Future<int>> scoreFutures,
  ) {
    return Future.wait([
      for (var i = 0; i < hits.length; i++)
        scoreFutures[i].timeout(
          _scoreWaitAtDecision,
          onTimeout: () => _urlMarkerPixels(hits[i].direct.url),
        ),
    ]);
  }

  /// 取最优命中（2.1.23）：分数高者胜；同分留先中者（严格大于才替换）。
  static ParserPollHit _pickBest(
    List<ParserPollHit> hits,
    List<int> scores,
  ) {
    var best = 0;
    for (var i = 1; i < hits.length; i++) {
      if (scores[i] > scores[best]) best = i;
    }
    return hits[best];
  }
}

/// 解析器常驻服务：用户本地列表（增删改查/启停/排序/导入导出）+ active
/// profile 的源配置解析器（只读）+ 上次手选记忆 + 解析池拼接
class ParseManager extends GetxService {
  static ParseManager get to => Get.find();

  /// 用户本地列表（数组顺序即轮询顺序）
  final parsers = <T4Parser>[].obs;

  /// active profile 的源配置解析器（只读，applyProfileParses 注入）
  final profileParses = <T4Parser>[].obs;

  /// 内置解析（2.2.63）：jx.77flv.cc 网页型，带全部官源平台 flag
  /// 才能进官源专用池；播种与契约测试共用此工厂，防两处口径漂移。
  static T4Parser builtin77flvParser() => T4Parser.newId(
        name: '内置解析·77flv',
        url: 'https://jx.77flv.cc/?url=',
        flags: OfficialPlatforms.presetFlags,
        header: const {'user-agent': kDesktopChromeUa},
      );

  @override
  void onInit() {
    super.onInit();
    final raw = GStorage.setting.get(SettingBoxKey.parsers);
    if (raw is List) {
      parsers.value = raw
          .whereType<Map>()
          .map((e) => T4Parser.fromTvboxMap(Map<String, dynamic>.from(e)))
          .toList();
    }
    // 内置解析播种（2.2.63，xu 裁决「解析可以内置」）：实测活着的
    // 网页型解析 jx.77flv.cc 作内置第二路，与源配置的 JSON 型互补；
    // 只在用户列表里没有同址解析器时播一次，播后即普通用户解析器
    // （可停用/删除，删了不再复活——以播种标记键为准）。
    // 必须带全平台 flag：官源场景 poll 只让 flag 声明匹配的解析器
    // 参与（flagged 非空即收窄），空 flag 的内置解析永远进不了池，
    // 等于没播（trace_169 的真帅/嗷呜都声明了 flag，正是此场景）。
    if (GStorage.setting.get(SettingBoxKey.builtinParsersSeeded) != true) {
      final has77 = parsers.any((p) => p.url.contains('77flv.cc'));
      if (!has77) {
        parsers.add(builtin77flvParser());
        _persist();
      }
      GStorage.setting.put(SettingBoxKey.builtinParsersSeeded, true);
    }
    // 启动播种 active profile 的源配置解析器（_rebuildSites 注入时机晚于
    // 本服务注册，SiteController 侧有 isRegistered 守卫不回灌）
    final activeId = GStorage.site.get('activeProfileId')?.toString() ?? '';
    if (activeId.isNotEmpty) applyProfileParses(activeId);
  }

  // ============ 上次手选 ============

  /// id 失效（被删/禁用）视为无记忆
  T4Parser? get lastSelected {
    final id = GStorage.setting.get(SettingBoxKey.parserLastSelected)
        ?.toString();
    if (id == null || id.isEmpty) return null;
    for (final p in parsers) {
      if (p.id == id && p.enabled) return p;
    }
    for (final p in profileParses) {
      if (p.id == id && p.enabled) return p;
    }
    return null;
  }

  void select(String id) =>
      GStorage.setting.put(SettingBoxKey.parserLastSelected, id);

  // ============ 解析池 ============

  /// 本机解析入口不可用（2026-12-03 run18）：这个壳子没有本机解析服务，
  /// 配置里带的 127.0.0.1/localhost 解析器（如 demo.json 的「测试解析」）
  /// 在本机解析不到；只排除出可用池，不删配置数据。
  /// 2.2.57 例外：本机 /proxy 解析入口是 jar 蜘蛛的 Proxy 解析
  /// （VOX 包「测试解析」do=voxjx），网关 /proxy 能路由——
  /// 改写到网关实际端口后可用，不再排除（见
  /// [rewriteLocalProxyParserUrl]）。
  static bool _isLocalParser(T4Parser p) {
    final host = Uri.tryParse(p.url)?.host.toLowerCase();
    return host == '127.0.0.1' || host == 'localhost';
  }

  /// 本机 /proxy 解析地址改写（纯函数，契约测试覆盖）：loopback
  /// 主机 + 路径 /proxy 的解析 URL 改写为网关实际端口
  /// （query 原样保留）；网关未起（gatewayPort 为 null/≤0）或
  /// 非本机 /proxy 形态返回 null（调用方据此排除或原样用）。
  static String? rewriteLocalProxyParserUrl(String url, int? gatewayPort) {
    if (gatewayPort == null || gatewayPort <= 0) return null;
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final host = uri.host.toLowerCase();
    if (host != '127.0.0.1' && host != 'localhost') return null;
    if (uri.path != '/proxy') return null;
    final query = uri.hasQuery ? '?${uri.query}' : '';
    return 'http://127.0.0.1:$gatewayPort/proxy$query';
  }

  /// 解析入口可用形态：本机 /proxy 改写到网关端口（改写不出
  /// 即不可用）；非本机原样。返回 null = 不进池。
  T4Parser? _usableParser(T4Parser p) {
    if (!_isLocalParser(p)) return p;
    final rewritten =
        rewriteLocalProxyParserUrl(p.url, LocalGatewayPort.value);
    return rewritten == null ? null : p.copyWith(url: rewritten);
  }

  /// 拼接顺序：上次手选（enabled 且平台匹配）→ 用户本地 enabled → 源配置 enabled；
  /// platformFlag 非空时整体过滤 flags.contains（官源场景）
  List<T4Parser> resolvePool({String? platformFlag}) {
    final last = lastSelected;
    T4Parser? ok(T4Parser p) {
      if (!p.enabled) return null;
      if (platformFlag != null && !p.flags.contains(platformFlag)) {
        return null;
      }
      return _usableParser(p);
    }

    final lastOk = last == null ? null : ok(last);
    return [
      ?lastOk,
      for (final p in parsers)
        if (p.id != last?.id) ok(p),
      for (final p in profileParses)
        if (p.id != last?.id) ok(p),
    ].whereType<T4Parser>().toList();
  }

  /// 停用中的解析器（用户列表 + 源配置，2026-09-12 防污染自愈）：
  /// 一键探活在弱网/DNS 分流设备上会把全部解析器误杀并永久落库，之后
  /// jx 源全部无法播放——此池供解析兜底轮使用，命中即 [revive] 自动复活。
  /// 本机解析入口同样滤掉（同 resolvePool，这个壳子没有本机解析服务）。
  List<T4Parser> disabledPool() => [
        ...parsers.where((p) => !p.enabled && !_isLocalParser(p)),
        ...profileParses.where((p) => !p.enabled && !_isLocalParser(p)),
      ];

  /// 停用解析器复活（启用 + 落库；手动/探活停用一视同仁，toast 告知用户）
  void revive(T4Parser p) {
    if (p.fromProfile) {
      final i = profileParses.indexWhere((x) => x.id == p.id);
      if (i >= 0) profileParses[i] = profileParses[i].copyWith(enabled: true);
      final ids = _loadProfileDisabled(_activeProfileId)..remove(p.id);
      if (_activeProfileId.isNotEmpty) {
        GStorage.site.put(_profileDisabledKey(_activeProfileId), ids.toList());
      }
    } else {
      final i = parsers.indexWhere((x) => x.id == p.id);
      if (i >= 0) {
        parsers[i] = parsers[i].copyWith(enabled: true);
        _persist();
      }
    }
  }

  // ============ 源配置解析器注入（SiteService 回调） ============

  /// `profileParses:<id>` 存 site box（与 `profileSites:<id>` 同构同生命周期）
  static String _profileKey(String id) => 'profileParses:$id';

  /// 源配置解析器本地停用记忆（2026-09-08 用户裁决：内容只读但坏解析可屏蔽；
  /// 键与 `profileParses:<id>` 同生命周期，profile 删除/换址一并清理）
  static String _profileDisabledKey(String profileId) =>
      'profileParsesDisabled:$profileId';

  static Set<String> _loadProfileDisabled(String profileId) {
    final raw = GStorage.site.get(_profileDisabledKey(profileId));
    if (raw is List) {
      return raw.map((e) => e.toString()).toSet();
    }
    return {};
  }

  /// active profile 变更/刷新后注入；无数据 = 空
  void applyProfileParses(String profileId) {
    _activeProfileId = profileId;
    final raw = GStorage.site.get(_profileKey(profileId));
    if (raw is List) {
      final disabled = _loadProfileDisabled(profileId);
      profileParses.value = raw.whereType<Map>().map((e) {
        final p = T4Parser.fromTvboxMap(
          Map<String, dynamic>.from(e),
          fromProfile: true,
        );
        // TVBox parses 常无 id：按 url 派生稳定 id——启停记忆/手选/池去重
        // 都以 id 为键，空 id 会让三者失效（url 变了视为新解析器，记忆失效合理）
        final id = p.id.isNotEmpty ? p.id : 'pc_${p.url}';
        return p.copyWith(id: id, enabled: p.enabled && !disabled.contains(id));
      }).toList();
    } else {
      profileParses.value = [];
    }
  }

  /// 源配置解析器本地启停（只读项的屏蔽开关；enabled 效果 = 配置声明 且 未被本地停用）
  void toggleProfileParser(String profileId, String parserId) {
    final ids = _loadProfileDisabled(profileId);
    if (ids.contains(parserId)) {
      ids.remove(parserId);
    } else {
      ids.add(parserId);
    }
    GStorage.site.put(_profileDisabledKey(profileId), ids.toList());
    applyProfileParses(profileId);
  }

  /// 当前 active profile id（applyProfileParses 时记录，探活停用落库用）
  String _activeProfileId = '';

  /// 向停用集合批量添加（只加不减，手动停用的不受探活影响）
  void _addProfileDisabled(String profileId, Iterable<String> ids) {
    if (profileId.isEmpty || ids.isEmpty) return;
    final set = _loadProfileDisabled(profileId)..addAll(ids);
    GStorage.site.put(_profileDisabledKey(profileId), set.toList());
    applyProfileParses(profileId);
  }

  /// 单条探活：失败直接停用并落库。返回是否存活。
  Future<bool> probeOne(T4Parser p, {required Duration timeout}) async {
    final ok = await ParserService.probe(p, timeout: timeout);
    if (!ok) {
      if (p.fromProfile) {
        _addProfileDisabled(_activeProfileId, [p.id]);
      } else {
        final i = parsers.indexWhere((x) => x.id == p.id);
        if (i >= 0) {
          parsers[i] = parsers[i].copyWith(enabled: false);
          _persist();
        }
      }
    }
    return ok;
  }

  /// 一键探活：并发探测全部解析器（用户列表 + 源配置），访问不通/非 2xx
  /// 的直接停用并落库（2026-09-08 用户裁决）。
  /// [onProgress] (已完成数, 总数) 供 UI 更新进度。
  /// 返回 (探测总数, 停用数)。
  Future<(int total, int disabled)> probeAll({
    required Duration timeout,
    void Function(int done, int total)? onProgress,
  }) async {
    final userTargets = parsers.toList();
    final profileTargets = profileParses.toList();
    final total = userTargets.length + profileTargets.length;
    if (total == 0) return (0, 0);
    var done = 0;
    Future<void> run(T4Parser p, List<String> deadSink) async {
      final ok = await ParserService.probe(p, timeout: timeout);
      done++;
      onProgress?.call(done, total);
      if (!ok) deadSink.add(p.id);
    }

    final deadUser = <String>[];
    final deadProfile = <String>[];
    await Future.wait([
      for (final p in userTargets) run(p, deadUser),
      for (final p in profileTargets) run(p, deadProfile),
    ]);
    // 统一落库（避免逐条重建列表）
    if (deadUser.isNotEmpty) {
      for (var i = 0; i < parsers.length; i++) {
        if (deadUser.contains(parsers[i].id)) {
          parsers[i] = parsers[i].copyWith(enabled: false);
        }
      }
      _persist();
    }
    if (deadProfile.isNotEmpty) {
      _addProfileDisabled(_activeProfileId, deadProfile);
    }
    return (total, deadUser.length + deadProfile.length);
  }

  /// profile 配置拉取后落库（TVBox parses 原始列表原样存 site box；
  /// null = 配置无 parses 字段，清旧键）
  static void storeProfileParses(String profileId, List<dynamic>? parses) {
    if (parses == null) {
      GStorage.site.delete(_profileKey(profileId));
      return;
    }
    GStorage.site.put(_profileKey(profileId), parses);
  }

  // ============ 用户列表变更（每次变更即落库） ============

  void _persist() => GStorage.setting.put(
        SettingBoxKey.parsers,
        parsers.map((p) => p.toDbMap()).toList(),
      );

  void add(T4Parser p) {
    parsers.add(p);
    _persist();
    Audit.log('parse.edit', target: p.name, after: {'op': 'add'});
  }

  void update(T4Parser p) {
    final i = parsers.indexWhere((x) => x.id == p.id);
    if (i >= 0) {
      parsers[i] = p;
      _persist();
      Audit.log('parse.edit', target: p.name, after: {'op': 'update'});
    }
  }

  void remove(String id) {
    final target = parsers.firstWhereOrNull((p) => p.id == id);
    parsers.removeWhere((p) => p.id == id);
    _persist();
    Audit.log('parse.edit',
        target: target?.name ?? id, after: {'op': 'remove'});
  }

  void toggle(String id) {
    final i = parsers.indexWhere((p) => p.id == id);
    if (i >= 0) {
      parsers[i] = parsers[i].copyWith(enabled: !parsers[i].enabled);
      _persist();
      Audit.log('parse.edit',
          target: parsers[i].name,
          after: {'op': 'toggle', 'enabled': '${parsers[i].enabled}'});
    }
  }

  /// 全部启用/停用：用户列表 + 源配置（只读）一起生效（2026-09-08 用户裁决）。
  /// 源配置走本地停用记忆：全部停用 = 现有项全部加入停用集；全部启用 = 清空停用集
  /// （配置 JSON 自身声明 enabled:false 的条目不受「全部启用」影响，按声明保持停用）
  void setAllEnabled(bool enabled) {
    parsers.value = [
      for (final p in parsers) p.copyWith(enabled: enabled),
    ];
    _persist();
    if (_activeProfileId.isNotEmpty) {
      if (enabled) {
        GStorage.site.put(_profileDisabledKey(_activeProfileId), <String>[]);
      } else {
        GStorage.site.put(
          _profileDisabledKey(_activeProfileId),
          profileParses.map((p) => p.id).toList(),
        );
      }
      applyProfileParses(_activeProfileId);
    }
  }

  /// 拖拽排序落库（onReorderItem 语义：newIndex 已按移除位预校正，直接插入）
  void reorder(int oldIndex, int newIndex) {
    final p = parsers.removeAt(oldIndex);
    parsers.insert(newIndex.clamp(0, parsers.length), p);
    _persist();
  }

  /// 上移/下移一格（TV 遥控菜单排序用，delta=-1 上移 / +1 下移）
  void move(String id, int delta) {
    final i = parsers.indexWhere((p) => p.id == id);
    if (i < 0) return;
    final j = (i + delta).clamp(0, parsers.length - 1);
    if (i == j) return;
    final p = parsers.removeAt(i);
    parsers.insert(j, p);
    _persist();
  }

  // ============ 导入 / 导出（剪贴板双向，§4.2） ============

  /// 导出为工具结构（内层字段与 TVBox/DrPlayer 完全一致，互导无损）
  String exportJson() => const JsonEncoder.withIndent('  ').convert({
        'parses': parsers.map((p) => p.toDbMap()).toList(),
        'exportTime': DateTime.now().millisecondsSinceEpoch,
        'version': '1.0',
      });

  /// 导入并追加合并：id 冲突重新生成、enabled 强制 true、type 数字/字符串
  /// 兼容、ext.flag 数组或缺失兼容。返回 (导入数, 跳过数)。
  ({int imported, int skipped}) importFromJson(String content) {
    dynamic json;
    try {
      json = JsonUtils.parse(content);
    } catch (_) {
      return (imported: 0, skipped: 0);
    }
    final List items = json is Map
        ? (json['parses'] is List ? json['parses'] as List : const [])
        : json is List
            ? json
            : const [];
    var imported = 0;
    var skipped = 0;
    for (final raw in items) {
      if (raw is! Map) {
        skipped++;
        continue;
      }
      final p = T4Parser.fromTvboxMap(Map<String, dynamic>.from(raw));
      if (p.name.isEmpty || p.url.isEmpty) {
        skipped++;
        continue;
      }
      imported++;
      parsers.add(T4Parser.newId(
        name: p.name,
        url: p.url,
        type: p.type,
        flags: p.flags,
        header: p.header,
        enabled: true,
      ));
    }
    if (imported > 0) _persist();
    return (imported: imported, skipped: skipped);
  }
}
