import 'dart:collection' show ListQueue;

import 'package:flutter/foundation.dart'
    show
        DebugPrintCallback,
        FlutterError,
        ValueListenable,
        ValueNotifier,
        VoidCallback,
        debugPrint;
import 'package:flutter/scheduler.dart' show SchedulerBinding;

import 'package:ds_player/services/log/file_error_sink.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/log/log_record.dart';
import 'package:ds_player/services/log/log_settings.dart';

/// 日志汇聚层单例（docs/infra/LOGGER-DESIGN.md §3.4）：环形缓冲 + 每帧合批广播 +
/// 脱敏管道 + 前缀归一。采集源：debugPrint 接管（零调用点改动）/ 显式
/// [log] / FlutterError。E 级恒落盘（FileErrorSink，§5.4）不受开关影响；
/// 内存缓冲的采集在开关关闭（LogSettings.enabled=false）或暂停时短路
/// （§5.1）。
class LogBus {
  LogBus._();

  static final LogBus instance = LogBus._();

  /// 缓冲容量档位（⋮ 菜单「缓冲档位」，默认 3000）
  static const capacityTiers = [500, 1000, 3000, 10000];

  final ListQueue<LogRecord> _buf = ListQueue();
  int _capacity = 3000;
  int _seq = 0;
  int _traceCounter = 0;

  /// 环形淘汰累计（清空时归零；状态栏「已丢弃 N 条」）
  int dropped = 0;

  /// 未读 warn/error 计数（悬浮按钮角标；开窗时 [clearUnread] 清零）
  int unreadWE = 0;

  /// 其中 error 条数（角标有 error 时用 danger 色）
  int unreadError = 0;

  /// 暂停采集（长按按钮菜单/⋮：true 时 ingest 短路，缓冲保留）
  bool collectPaused = false;

  /// 最近一次用户操作的归因 id（beginTrace 写入；日志/审计落库时快照）
  String? currentTrace;

  final _revision = _CountedNotifier<int>(0);

  /// 合批广播：每帧最多 +1；消费者（日志窗/角标）拉取快照自渲染
  ValueListenable<int> get revision => _revision;

  bool get _hasConsumers => _revision.listenerCount > 0;

  bool _dirty = false;
  bool _flushScheduled = false;

  static bool _installed = false;

  /// 是否已 install（main 里 GStorage.init 之前的早期 fatal 判断用：
  /// 未 install 时 _fatalLog 直接喂 FileErrorSink，防 sink 双写）
  static bool get installed => _installed;

  /// 是否在采集：开关开 且 未暂停。关闭时 ingest 短路（debugPrint 接管
  /// 仍在，转发原实现后即返回，§5.1 零成本）。
  bool get collecting => LogSettings.enabled.value && !collectPaused;

  // ============ 安装（main() 里 GStorage.init 之后调用一次） ============

  static void install() {
    if (_installed) return;
    _installed = true;
    // release 也接管 debugPrint（HARMONY-DIAG-DESIGN §3.1，消灭 S1 静默链）：
    // 开关关闭时 ingestPrint 只走归一+推断管道喂 E 级落盘（§5.4），缓冲
    // 采集短路；开关开启时 D 级行被 levelFloor（release 默认 INFO）挡掉，
    // 错误/异常关键词推断出的 W/E 照常入缓冲。先转发原实现保 logcat 行为不变。
    final DebugPrintCallback original = debugPrint;
    debugPrint = (String? msg, {int? wrapWidth}) {
      original(msg, wrapWidth: wrapWidth);
      try {
        instance.ingestPrint(msg);
      } catch (_) {
        // 日志管道绝不能反向炸调用点
      }
    };
    // FlutterError → E 级（release 也走：显式 API 路径，§5.3）；
    // 保留既有 handler（_fatalLog：早期 fatal 直喂 FileErrorSink + 审计）
    final prev = FlutterError.onError;
    FlutterError.onError = (details) {
      // 附 widget 侧上下文（informationCollector）：出事的 widget 链里常
      // 带坏字符串本身（2.1.22：以前这段只走 debugPrint，release 下悬浮
      // 日志导出里没有，坏串定位不到；现在并进本条记录的 detail）
      String? infoDetail;
      try {
        final info = details.informationCollector?.call();
        if (info != null && info.isNotEmpty) {
          infoDetail = info.map((n) => n.toString().trim()).join('\n');
        }
      } catch (_) {}
      final parts = <String>[
        if (details.stack != null) details.stack.toString(),
        if (infoDetail != null && infoDetail.isNotEmpty) infoDetail,
      ];
      instance.log(
        LogLevel.error,
        'flutter',
        details.exceptionAsString(),
        detail: parts.isEmpty ? null : parts.join('\n'),
      );
      prev?.call(details);
    };
  }

  // ============ 写入 ============

  /// debugPrint 接管入口：前缀归一 + 级别启发 + 脱敏。
  /// 超过 messageMax 的部分拆进 detail（message ≤16K + detail ≤48K，
  /// 单条共 64K 全量保留；2026-09-14 放宽——T4 响应体等长文本此前在
  /// 12K 处截断丢信息。UI 显示侧另有 6000 字符截断，复制/导出始终全文）。
  /// 此前整条塞 message 超 4096 直接截断丢弃，复制出来的就是缺尾的
  /// （2026-09-10 用户实测）。
  void ingestPrint(String? raw) {
    if (raw == null || raw.isEmpty) return;
    // 顺序优化（PERF B1-5）：先归一判级再脱敏截断——将被丢弃的 D 级行
    //（关窗态）不再付出全文正则脱敏 + 64K 截断拷贝
    final (tag, rawRest) = normalizePrefix(raw);
    final level = _inferLevel(rawRest);
    if (!collecting && level != LogLevel.error) return;
    final rest = redact(_trunc(rawRest, messageMax + detailMax));
    final message = rest.length > messageMax
        ? rest.substring(0, messageMax)
        : rest;
    final detail =
        rest.length > messageMax ? rest.substring(messageMax) : null;
    // E 级恒落盘（docs/infra/LOGGER-DESIGN.md §5.4）：不受悬浮日志开关
    // 影响——release 关窗场景事后取错误日志正是该通道的存在意义。代价是
    // 开关关闭时每条 debugPrint 仍走归一+推断的纯字符串管道（微秒级）。
    if (level == LogLevel.error) {
      FileErrorSink.write(LogRecord(
        seq: 0,
        time: DateTime.now(),
        level: level,
        tag: tag,
        message: message,
        detail: detail,
      ));
    }
    if (!collecting) return;
    _push(level, tag, message, detail: detail);
  }

  /// 显式分级 API（异常捕获/审计用）
  void log(LogLevel level, String tag, String message, {String? detail}) {
    if (level == LogLevel.error) {
      // crash 通道同步直写（2026-09-23 回归审查）：硬崩溃（native/OOM）
      // 前 200ms 合批窗口内的日志往往是唯一线索，异步写必丢
      final sink = tag == 'crash'
          ? FileErrorSink.writeSync
          : FileErrorSink.write;
      sink(LogRecord(
        seq: 0,
        time: DateTime.now(),
        level: level,
        tag: tag,
        message: message,
        detail: detail,
      ));
    }
    _push(level, tag, message, detail: detail);
  }

  /// 开启一次操作归因链：生成 8 位短 id 写 currentTrace，返回给审计方
  /// 关联（§3.3：毫秒时间戳 base36 尾 5 位 + 自增计数 base36 3 位）
  String beginTrace(String op) {
    final ts = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    final tail = ts.length <= 5 ? ts : ts.substring(ts.length - 5);
    final id = '$tail${(_traceCounter++).toRadixString(36).padLeft(3, '0')}';
    currentTrace = id;
    return id;
  }

  void _push(LogLevel level, String tag, String message,
      {String? detail, bool countUnread = true}) {
    if (!collecting) return;
    if (level.index < _levelFloor) return;
    if (_buf.length >= _capacity) {
      _buf.removeFirst();
      dropped++;
    }
    _buf.add(LogRecord(
      seq: ++_seq,
      time: DateTime.now(),
      level: level,
      tag: tag,
      message: _trunc(message, messageMax),
      detail: detail == null || detail.isEmpty
          ? null
          : _trunc(detail, detailMax),
      traceId: currentTrace,
    ));
    if (countUnread && (level == LogLevel.warn || level == LogLevel.error)) {
      unreadWE++;
      if (level == LogLevel.error) unreadError++;
    }
    _dirty = true;
    _scheduleFlush();
  }

  // ============ 读取 ============

  /// 缓冲快照（旧 → 新；UI 侧自行倒序）
  List<LogRecord> snapshot() => List.of(_buf);

  int get totalCount => _buf.length;

  int get capacity => _capacity;

  /// tag → 出现次数（筛选下拉按频次排序用）
  Map<String, int> tagCounts() {
    final m = <String, int>{};
    for (final r in _buf) {
      m[r.tag] = (m[r.tag] ?? 0) + 1;
    }
    return m;
  }

  void clear() {
    _buf.clear();
    dropped = 0;
    unreadWE = 0;
    unreadError = 0;
    _dirty = true;
    _flushNow();
  }

  void clearUnread() {
    unreadWE = 0;
    unreadError = 0;
  }

  void setCapacity(int n) {
    _capacity = n;
    while (_buf.length > _capacity) {
      _buf.removeFirst();
      dropped++;
    }
    _dirty = true;
    _flushNow();
  }

  // ============ 合批广播（§5.1：每帧最多一次） ============

  void _scheduleFlush() {
    if (_flushScheduled) return;
    // 无消费者时只置脏：不为一个没人看的角标空转帧（§5.1 开关收起态）
    if (!_hasConsumers) return;
    _flushScheduled = true;
    try {
      SchedulerBinding.instance
        ..addPostFrameCallback((_) => _flushNow())
        // 网络日志不触发帧：主动补一帧让 post-frame 有机会执行
        ..ensureVisualUpdate();
    } catch (_) {
      // 无 Flutter binding（纯 Dart 单测）→ 立即广播
      _flushNow();
    }
  }

  void _flushNow() {
    _flushScheduled = false;
    if (_dirty) {
      _dirty = false;
      _revision.value++;
    }
  }

  // ============ 管道纯函数（单测覆盖） ============

  /// 单条上限（2026-09-14 放宽）：message 16K + detail 48K = 单条 64K。
  /// 仅为防巨型响应体撑爆内存的安全阀——正常长日志（T4 响应体等）
  /// 不应再被采集侧截断；UI 展开区另有 6000 字符显示截断
  static const messageMax = 16384;
  static const detailMax = 49152;

  /// 单条截断：超出上限截断并标记丢弃量（防巨型响应体撑爆缓冲）
  static String _trunc(String s, int max) => s.length <= max
      ? s
      : '${s.substring(0, max)}…[截断 ${s.length - max} 字符]';

  /// 已知前缀 → 规范 tag（§1.1 十种并存前缀收敛）；未知 [xxx] 取小写；
  /// 无前缀兜底 app。不改调用点，汇聚层归一。
  static const _prefixTags = {
    'DSDEBUG': 'dsdebug',
    'KBTN': 'kernel',
    'plugin': 'plugin',
    'sniffer': 'sniffer',
    'selftest': 'selftest',
    'action': 'action',
    'Danmaku': 'danmaku',
    'qjs': 'qjs',
    'qjs_local': 'qjs',
    'gateway': 'gateway',
    'PYTIME': 'pytime',
    'py_local': 'py',
    'site': 'site',
  };

  static final _prefixRe = RegExp(r'^\[([A-Za-z_0-9]+)\]\s?');

  static (String, String) normalizePrefix(String text) {
    final m = _prefixRe.firstMatch(text);
    if (m == null) return ('app', text);
    final raw = m.group(1)!;
    final body = text.substring(m.end);
    return (_prefixTags[raw] ?? raw.toLowerCase(), body);
  }

  /// debugPrint 行的级别启发（无级别信息）：错误/异常关键词 → E，
  /// 警告关键词 → W，其余 D。显式 API 不走此推断。
  /// 英文词用**前词边界**匹配：裸 contains 会把 GL_KHR_no_error 这类
  /// 标识符误判成 E 级（2026-09-26 日志实锤，污染错误计数且 release
  /// 下绕过采集短路）；`_` 与字母间不构成边界，no_error 恒不命中，
  /// 而 Warning/errors 等后缀变体仍命中（故不加尾边界）
  static final _errWordRe = RegExp(
    r'\b(?:error|exception|failed)',
    caseSensitive: false,
  );
  static final _warnWordRe = RegExp(r'\bwarn', caseSensitive: false);

  static LogLevel _inferLevel(String m) {
    if (_errWordRe.hasMatch(m) ||
        m.contains('失败') ||
        m.contains('异常')) {
      return LogLevel.error;
    }
    if (_warnWordRe.hasMatch(m) || m.contains('警告')) return LogLevel.warn;
    return LogLevel.debug;
  }

  /// 脱敏：URL query 里的敏感参数值打码（只遮值不遮键，§3.4；
  /// 项目调试源配置含明文口令的教训）
  static final _secretRe = RegExp(
    r"([?&;](?:pwd|password|passwd|token|key|authorization|auth)=)[^&;\s']+",
    caseSensitive: false,
  );

  static String redact(String s) =>
      s.replaceAllMapped(_secretRe, (m) => '${m.group(1)}***');

  /// 采集级别下限（关于页「日志级别」，index 越大越安静）
  static int get _levelFloor {
    try {
      return LogSettings.levelFloor;
    } catch (_) {
      return 0;
    }
  }
}

/// 带监听计数的 ValueNotifier（hasListeners 是保护成员，外部读取不合法）
class _CountedNotifier<T> extends ValueNotifier<T> {
  _CountedNotifier(super.value);

  int listenerCount = 0;

  @override
  void addListener(VoidCallback listener) {
    listenerCount++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listenerCount = listenerCount > 0 ? listenerCount - 1 : 0;
    super.removeListener(listener);
  }
}
