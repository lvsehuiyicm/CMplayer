import 'dart:collection' show LinkedHashMap, ListQueue;
import 'dart:io' show Platform;

import 'package:ds_player/common/constants.dart';
import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:ds_player/services/diag/device_env.dart';
import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart'
    show kDebugMode, visibleForTesting;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;

/// 播放诊断埋点（docs/player/HARMONY-DIAG-DESIGN.md §4）：独立于 LogBus 的结构化
/// 诊断缓冲（数据面独立，仅共享 redact 脱敏），常驻不依赖悬浮日志开关。
/// 一个会话 = 一次 setDataSource → 结束/错误/切换；容量 20 会话 × 64 事件
/// 环形淘汰，写路径纯内存 List.add 无 IO——不影响帧预算（§4.1）。
///
/// 与 Audit.log 的边界（勿合并）：Audit 是操作审计轨走 LogBus；本类是
/// 技术诊断轨，独立缓冲 + 独立导出段落。
class DiagEvent {
  DiagEvent(this.at, this.type, [this.data = '']);

  final DateTime at;
  final String type;
  final String data;
}

/// 一次播放会话（setDataSource 粒度）
class PlayDiagSession {
  PlayDiagSession(this.id, this.kernel, this.sourceSig,
      {required this.isLive, required List<String> headerKeys})
      : start = DateTime.now();

  final int id;
  final String kernel;

  /// 源特征（脱敏后 URL：scheme+host+path+打码 query），会话标识
  final String sourceSig;
  final bool isLive;
  final DateTime start;
  final ListQueue<DiagEvent> events = ListQueue();
  bool get isClosed => result != 'open';

  /// open | ended | error | switched | timeout（timeout 为 P3 watchdog 预留）
  String result = 'open';
}

abstract final class PlayDiag {
  static const _sessionCap = 20;
  static const _eventCap = 64;
  static const _memoCap = 16;
  static const _presetCap = 8;

  static final ListQueue<PlayDiagSession> _sessions = ListQueue();
  static PlayDiagSession? _current;
  static int _idSeq = 0;

  /// 会话前事件（kernel.load 等发生在 session.start 之前）：暂存并于下次
  /// sessionStart 冲入，时间戳保留原值（报告中 t 可为负=先于会话起点）
  static final ListQueue<DiagEvent> _presets = ListQueue();

  /// 降级记忆（§5.2-2）：源特征 → 须软解('soft')/须换内核('mpv')，
  /// LRU 16 条，不持久化（不同网络环境结论可能不同）
  static final LinkedHashMap<String, String> _memo = LinkedHashMap();

  static bool _lifecycleHooked = false;

  static Iterable<PlayDiagSession> get sessions => _sessions;

  static PlayDiagSession? get current => _current;

  static DateTime? get currentStart => _current?.start;

  // ============ 写入（内核/宿主调用） ============

  /// 会话前事件（如 KernelFactory 的 kernel.load）
  static void preset(String type, [String data = '']) {
    _presets.add(DiagEvent(DateTime.now(), type, data));
    while (_presets.length > _presetCap) {
      _presets.removeFirst();
    }
  }

  /// 开启新会话：自动以 switched 结束上一开启会话（切换=新 setDataSource）
  static void sessionStart(
    String url, {
    required String kernel,
    bool isLive = false,
    Map<String, String> headers = const {},
  }) {
    final sig = sanitizeUrl(url);
    final keys = headers.keys.map((k) => k.toLowerCase()).toSet().toList()
      ..sort();
    // UA 状态（absent/empty/lenN）：只记键名看不出空 UA（空 UA 是
    // 播放头决策的既定形态、个别 CDN 拒空 UA），取证要能分清
    final uaEntry = headers.entries
        .where((e) => e.key.toLowerCase() == 'user-agent')
        .firstOrNull;
    final uaState = uaEntry == null
        ? 'absent'
        : uaEntry.value.isEmpty
            ? 'empty'
            : 'len${uaEntry.value.length}';
    _closeCurrent('switched');
    final s = PlayDiagSession(++_idSeq, kernel, sig,
        isLive: isLive, headerKeys: keys);
    _sessions.add(s);
    while (_sessions.length > _sessionCap) {
      _sessions.removeFirst();
    }
    _current = s;
    // 会话前事件先入（时间早于会话起点，报告中 t 为负），再写 session.start
    if (_presets.isNotEmpty) {
      s.events.addAll(_presets);
      _presets.clear();
    }
    s.events.add(DiagEvent(
        DateTime.now(),
        'session.start',
        'kernel=$kernel live=$isLive ua=$uaState '
            'headers=${keys.isEmpty ? '[]' : keys}'));
    DetailTrace.line('play-diag',
        'session.start kernel=$kernel live=$isLive ua=$uaState headers=${keys.isEmpty ? '[]' : keys} url=$sig');
    _hookLifecycle();
  }

  /// 记录事件到当前会话；无开启会话时静默丢弃（埋点绝不反向炸调用点）。
  /// 数据一律过 redact（内核错误串可能内嵌带鉴权 query 的 URL，§4.4
  /// 隐私红线）并截断
  static void event(String type, [String data = '']) {
    final s = _current;
    if (s == null || s.isClosed) return;
    final scrubbed = LogBus.redact(data);
    s.events.add(DiagEvent(DateTime.now(), type,
        scrubbed.length > 200 ? '${scrubbed.substring(0, 200)}…' : scrubbed));
    while (s.events.length > _eventCap) {
      s.events.removeFirst();
    }
    // 镜像落追踪文件（2.2.60 取证）：播放错误此前只在内存诊断缓冲，
    // last-detail-trace 里看不到 Exo 为什么失败（XBPQ 播放失败
    // trace_152 只有 play-url、无错误行实锤）。数据已过 redact。
    DetailTrace.line('play-diag',
        '$type ${scrubbed.length > 200 ? '${scrubbed.substring(0, 200)}…' : scrubbed}');
  }

  /// 结束当前会话（ended/error/timeout）；已闭合则幂等
  static void sessionEnd(String result) {
    final s = _current;
    if (s == null || s.isClosed) return;
    s.result = result;
    s.events.add(DiagEvent(
        DateTime.now(),
        'session.end',
        'result=$result '
            '总耗时=${DateTime.now().difference(s.start).inMilliseconds}ms'));
    _current = null;
  }

  static void _closeCurrent(String result) {
    final s = _current;
    if (s == null || s.isClosed) return;
    s.result = result;
    s.events
        .add(DiagEvent(DateTime.now(), 'session.end', 'result=$result'));
    _current = null;
  }

  // ============ 降级记忆（P3 状态机消费） ============

  static String? memoFor(String sourceSig) {
    final v = _memo.remove(sourceSig);
    if (v != null) _memo[sourceSig] = v; // 命中刷新 recency
    return v;
  }

  static void memoPut(String sourceSig, String kind) {
    _memo.remove(sourceSig);
    _memo[sourceSig] = kind;
    while (_memo.length > _memoCap) {
      _memo.remove(_memo.keys.first);
    }
  }

  // ============ 设备级降级记忆（HARMONY-EXO-COMPAT-DESIGN §5，会话级） ============
  //
  // 源级 memo 的盲区：短剧类同病相怜——每换一源都重踩一遍「失败→即时降级」
  // 完整链路（切内核黑帧 + toast）。设备级记忆按 distinct 源计数，≥2 个不同
  // 源证实 Exo 解码失败后，后续 Exo 起播前直接快路径换 MPV（宿主消费）。

  /// 成功完成 D1/D2 降级的去重源特征（sig 集合天然去重：同源重复降级只计
  /// 一次）。进程生命期记忆，不入持久层，冷启动自然清零
  static final Set<String> _deviceMemoSigs = <String>{};

  /// ≥2 个不同源证实 Exo 解码失败 → 后续 Exo 起播前快路径
  static bool get deviceMemoHot => _deviceMemoSigs.length >= 2;

  /// 一次 D1/D2 降级成功收口时登记（distinct 计数）
  static void deviceMemoPut(String sourceSig) => _deviceMemoSigs.add(sourceSig);

  /// 用户手动切内核即清零——防单一坏源把整台设备的 Exo 永久打入冷宫
  /// （§10 风险清单边界；用户显式选择优先于自动推断）
  static void deviceMemoReset() => _deviceMemoSigs.clear();

  // ============ 环境快照（§4.2，缓存一次） ============

  static Map<String, String>? _env;

  /// 导出前调用；埋点路径不 await（有缓存即够）
  static Future<Map<String, String>> ensureEnv() async {
    final cached = _env;
    if (cached != null) return cached;
    final device = await DeviceEnv.fetch();
    String net = 'unknown';
    try {
      final c = await Connectivity().checkConnectivity();
      net = c.contains(ConnectivityResult.wifi)
          ? 'wifi'
          : c.contains(ConnectivityResult.mobile)
              ? '蜂窝'
              : c.contains(ConnectivityResult.none)
                  ? '无网络'
                  : '其它';
    } catch (_) {}
    return _env = {
      'appVersion': Constants.appVersion,
      'buildType': kDebugMode ? 'debug' : 'release',
      'osVersion': device['release'] == 'unknown'
          ? _plainOsVersion()
          : 'Android ${device['release']} (API ${device['sdkInt']})',
      'manufacturer': device['manufacturer']!,
      'model': device['model']!,
      'display': device['display']!,
      'abi': device['abi']!,
      'harmonyHint': DeviceEnv.harmonyHint(device),
      'kernel': Pref.playerKernel.name,
      'hwRender': Pref.hwRender ? 'on' : 'off',
      'hwdec': Pref.hardwareDecoding,
      'mpvPlugin': KernelPluginManager.mpvLoaded ? 'loaded' : 'not-loaded',
      'netType': net,
    };
  }

  /// 诊断报告用缓存快照（未取过则 null，导出方先 ensureEnv）
  static Map<String, String>? get cachedEnv => _env;

  static String _plainOsVersion() {
    try {
      return Platform.operatingSystemVersion;
    } catch (_) {
      return 'unknown';
    }
  }

  // ============ 诊断报告段落（LogExporter 消费） ============

  /// 播放诊断文本段落：最近 ≤20 会话的时间线
  static String buildReport() {
    if (_sessions.isEmpty) return '--- 播放诊断（无会话记录） ---';
    final b = StringBuffer()
      ..writeln('--- 播放诊断（最近 ${_sessions.length} 会话） ---');
    for (final s in _sessions) {
      b.writeln('== 会话 #${s.id} [${s.kernel}] ${s.result} '
          '起 ${s.start.toIso8601String()} src=${s.sourceSig}');
      for (final e in s.events) {
        final t = e.at.difference(s.start).inMilliseconds;
        b.writeln(
            '  [+${t}ms] ${e.type}${e.data.isEmpty ? '' : ' ${e.data}'}');
      }
    }
    return b.toString();
  }

  // ============ 工具 ============

  /// URL 脱敏（§4.4 隐私红线）：host 保留、path 保留、query 值全部打码
  ///（键保留，鉴权参数形态可见）；非标准 URL 过 LogBus.redact；总长截断
  static String sanitizeUrl(String url) {
    final u = Uri.tryParse(url);
    String out;
    if (u == null || u.host.isEmpty) {
      out = LogBus.redact(url);
    } else {
      final buf = StringBuffer('${u.scheme}://${u.host}${u.path}');
      if (u.queryParameters.isNotEmpty) {
        buf
          ..write('?')
          ..write(u.queryParameters.entries
              .map((e) => '${e.key}=***')
              .join('&'));
      }
      out = buf.toString();
    }
    return out.length > 200 ? '${out.substring(0, 200)}…' : out;
  }

  /// lifecycle 事件挂当前会话（§4.3，H7 定位：与 race.abort 时间关联）。
  /// 全局唯一观察者，惰性注册；无 binding（纯单测）静默跳过
  static void _hookLifecycle() {
    if (_lifecycleHooked) return;
    _lifecycleHooked = true;
    try {
      WidgetsBinding.instance.addObserver(_DiagLifecycleObserver());
    } catch (_) {
      _lifecycleHooked = false;
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _sessions.clear();
    _presets.clear();
    _memo.clear();
    _deviceMemoSigs.clear();
    _current = null;
    _env = null;
  }
}

/// 会话存续期生命周期采样：任何状态变化都记一条（不止 paused/resumed，
/// hidden/detached 与 race.abort 的时间关联正是 H7 要的证据）
class _DiagLifecycleObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    PlayDiag.event('lifecycle', state.name);
  }
}
