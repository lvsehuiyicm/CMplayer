import 'dart:async';
import 'dart:io';

import 'package:ds_player/utils/utf16_sanitize.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// 详情调用后路追踪（2.2.41 取证 v3、2.2.42 加心跳与弹框记录、
/// 2.2.44 取证一次记全）。
///
/// 背景：2.2.40 抓到的定罪句说，死在 detailContent("login") 回来后 5 秒内；
/// 2.2.41 追踪进一步证明：蜘蛛对 login/switch 返回空，Dart 侧走完
/// （「获取详情失败」）后约 2.7 秒内进程死。2.2.42 接回蜘蛛弹框通道
/// （原生侧 DialogTrace 把 dialog 请求记进同一追踪文件），本文件再加
/// 心跳：[start] 后每 250ms 写一行 heartbeat、持续 60 秒——闪退后看
/// 最后一行心跳的时间，就知道进程死在哪一刻（弹框前、弹框中还是
/// 弹框后）。2.2.42 证据：蜘蛛从不调 dialog、detailContent 回空、
/// 约 1 秒后原生层杀进程（死亡落在并发 categoryContent 中）；
/// 2.2.44 把取证一次做全：Dart 侧全部蜘蛛调用的开始/回来
/// （[line]）、原生侧 invoke/runtime/jar/lifecycle/threads/host 行
/// 全进同一追踪文件，一次看清蜘蛛死之前碰了什么、没碰什么。
///
/// 两个文件（都在手机存储 `/storage/emulated/0/cmplayer pro/`，文件管理器
/// 直接可见，xu 发回即是证据）：
/// - `last-detail-trace.txt`：追踪文件，追加写（不覆盖——重开后首页会
///   再调蜘蛛，若覆盖会把闪退那次的证据冲掉；超 200KB 才重开新文件）。
///   每调一次 detailContent 追加一段头（时间、源、方法、标签），之后
///   的步骤逐行追加：raw-returned（蜘蛛回来的原串长度 + 前 200 字）、
///   detail-parsed（解析出的片名、线路数、播放地址前 120 字）、
///   t4-detail-returned、controller-got-detail、detail-ready、
///   play-episode-start、resolve-start。
/// - `last-detail.txt`：蜘蛛回来的详情原串（头 + 前 4000 字，孤立代理
///   已洗成 U+FFFD），每次调 detailContent 覆盖一次——同一张卡两次点
///   的结果相同，覆盖不丢信息；不同卡的结果以追踪文件里的前 200 字为准。
///
/// 只在 Android 写；写失败静默（取证不能挡正常流程）。[step] 在本进程
/// 内还没 [start] 过时是空操作——只有 jar 的 detailContent 调用才会
/// start（见 JarSpiderClient._callRaw），py/qjs 等路不留痕。非 jar 源
/// 的详情步骤在同进程已有 trace 时也可能追加一行（步骤行不标引擎），
/// 以段头为准读，不影响定罪。
abstract final class DetailTrace {
  /// 用户可见的导出根目录（与 last-crash.txt、woshinidie.jar 导出同根）。
  static const String sdcardDir = '/storage/emulated/0/cmplayer pro';

  /// 追踪文件名 / 原串文件名。
  static const String traceFileName = 'last-detail-trace.txt';
  static const String rawFileName = 'last-detail.txt';

  /// 原串最多记这么多字；步骤信息最多记这么多字。
  static const int maxRawChars = 4000;
  static const int maxStepChars = 300;

  /// 追踪文件超过这么大才重开（2.2.44 取证一次记全：类加载记录量大，
  /// 提到 4MB 免得证据中途被重开冲掉；测试可调小）。
  static int maxTraceBytes = 4 * 1024 * 1024;

  /// 心跳间隔与持续窗口（2.2.42；测试可调）。
  static Duration heartbeatInterval = const Duration(milliseconds: 250);
  static Duration heartbeatWindow = const Duration(seconds: 60);

  /// 测试注入：flutter test 里无手机存储，测试可直接传目录；生产传 null，
  /// 走 /storage/emulated/0/cmplayer pro。
  static Directory? testDir;

  static bool _active = false;
  static Timer? _hbTimer;
  static DateTime? _hbDeadline;

  @visibleForTesting
  static void resetForTest() {
    _active = false;
    _hbTimer?.cancel();
    _hbTimer = null;
    _hbDeadline = null;
  }

  static String _now() {
    final n = DateTime.now();
    String p(int v, [int w = 2]) => v.toString().padLeft(w, '0');
    return '${p(n.hour)}:${p(n.minute)}:${p(n.second)}.${p(n.millisecond, 3)}';
  }

  static String _date() {
    final n = DateTime.now();
    String p(int v, [int w = 2]) => v.toString().padLeft(w, '0');
    return '${n.year}-${p(n.month)}-${p(n.day)} ${_now()}';
  }

  static Directory _root() =>
      testDir ?? Directory(sdcardDir);

  static File _traceFile() => File('${_root().path}/$traceFileName');

  static File _rawFile() => File('${_root().path}/$rawFileName');

  static void _append(File f, String text) {
    try {
      if (!Platform.isAndroid && testDir == null) return;
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(text, mode: FileMode.append, flush: true);
    } catch (_) {}
  }

  static void _overwrite(File f, String text) {
    try {
      if (!Platform.isAndroid && testDir == null) return;
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(text, mode: FileMode.write, flush: true);
    } catch (_) {}
  }

  /// 新一段追踪开始（调 detailContent 前）：追加段头，激活本进程的步骤
  /// 记录，并启动心跳（见文件头）。文件过大时重开，避免无限长。
  static void start({
    required String siteName,
    required String method,
    required String label,
  }) {
    try {
      if (!Platform.isAndroid && testDir == null) return;
      final f = _traceFile();
      if (f.existsSync() && f.lengthSync() > maxTraceBytes) {
        _overwrite(f, '');
      }
      _active = true;
      _append(f, '===== ${_date()} $siteName · $method $label =====\n');
      _startHeartbeat();
    } catch (_) {}
  }

  /// 心跳：窗口内每 [heartbeatInterval] 写一行 heartbeat；新一段
  /// [start] 会取消旧心跳重开。进程被杀时最后一行心跳即死亡时刻
  /// （误差一个间隔）。写失败静默（_append 已兜）。
  static void _startHeartbeat() {
    _hbTimer?.cancel();
    _hbDeadline = DateTime.now().add(heartbeatWindow);
    _hbTimer = Timer.periodic(heartbeatInterval, (_) {
      final deadline = _hbDeadline;
      if (deadline == null || DateTime.now().isAfter(deadline)) {
        _hbTimer?.cancel();
        _hbTimer = null;
        return;
      }
      _append(_traceFile(), '${_now()} heartbeat\n');
    });
  }

  /// 后路上的一步。未 start 过时空操作。
  static void step(String name, String info) {
    if (!_active) return;
    final clean = sanitizeUtf16(info);
    final short =
        clean.length > maxStepChars ? clean.substring(0, maxStepChars) : clean;
    _append(_traceFile(), '${_now()} $name $short\n');
  }

  /// 独立取证行（2.2.44 一次记全）：不依赖 [start]，任何蜘蛛调用的
  /// 开始/回来都记一行，与原生侧 invoke/runtime/jar 行按时间对齐，
  /// 一次看清死亡窗口里全部蜘蛛活动。写失败静默（_append 已兜）。
  static void line(String name, String info) {
    final clean = sanitizeUtf16(info);
    final short =
        clean.length > maxStepChars ? clean.substring(0, maxStepChars) : clean;
    _append(_traceFile(), '${_now()} $name $short\n');
  }

  /// 蜘蛛回来的详情原串（调完、解码前记）：原串文件覆盖写一份，追踪文件
  /// 里再记一行长度 + 前 200 字。空串不记。
  static void recordRaw(String raw) {
    if (!_active || raw.isEmpty) return;
    final clean = sanitizeUtf16(raw);
    final head = clean.length > maxRawChars
        ? clean.substring(0, maxRawChars)
        : clean;
    _overwrite(
      _rawFile(),
      '时间：${_date()}\n原串长度：${raw.length} 字（只记前 $maxRawChars 字）\n$head\n',
    );
    final short =
        clean.length > 200 ? clean.substring(0, 200) : clean;
    _append(_traceFile(), '${_now()} raw-returned len=${raw.length} $short\n');
  }
}
