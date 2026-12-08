import 'dart:io';

import 'package:ds_player/utils/json_utils.dart';
import 'package:path_provider/path_provider.dart';

/// 蜘蛛 action 崩溃标记（2.2.24 建、2.2.25 分阶段，配置中心点卡闪退定位）：
/// 点配置中心任何一张卡都闪退（2.2.23 实测），框一次没弹出来，日志里
/// 没有点卡的记录、闪退也没有任何 Dart 报错——死在 Dart 外面（蜘蛛
/// 自己起的线程 / 原生层 / 蜘蛛主动杀进程），且死在调 Runtime.dialog
/// 之前。桥的 asyncCall 只接得住自己线程上的 Throwable，所以普通
/// Java 报错杀不死进程；标记是唯一能定罪的办法。
///
/// 2.2.24 日志实锤：死不是死在调蜘蛛那一下，是死在动作回来之后
/// 1~2 秒（2.2.24 的日志里没有定罪那句——动作一回来标记就清掉了，
/// 死在回来之后抓不到）。所以 2.2.25 标记多留 5 秒并记阶段：
/// 调蜘蛛前 [mark] 写盘（阶段 'call'），回来（成功/失败都走
/// finally）先 [updateStage] 改成 'returned'，5 秒后再 [clear]。
/// 下次启动 main 里 [read] 读出来往悬浮日志写一句定罪，分清死在
/// 调的时候还是回来之后。
///
/// 文件：`<appSupport>/jar-action-crash-marker.json`；写盘 flush:true，
/// 进程被杀也留得下（断电不保，不影响定位）。
/// 形状：`{siteKey, siteName, action, startedAt, stage}`，
/// stage 为 'call'（调蜘蛛中）或 'returned'（动作已回来，5 秒窗口内）。
/// 单文件单格（一次只跑一个 action）；[clear] 与 [updateStage] 只动
/// 还写着同一份标记的文件，并行里后起的 action 已盖掉它时不动（源检测
/// 标记 clearSlot 同款「只清对上身份的」语义）。
class JarActionCrashMarker {
  static const _fileName = 'jar-action-crash-marker.json';

  /// 测试注入：flutter test 里 path_provider 不可用，测试可直接传目录；
  /// 生产传 null，走 getApplicationSupportDirectory。
  static Directory? testDir;

  static Future<File> _file() async {
    final dir = testDir ?? await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  /// 调蜘蛛前标记：写下正在调的源和动作，阶段 'call'。返回 startedAt
  /// （毫秒），调用方调 [clear] / [updateStage] 时原样传回，用作身份比对。
  static Future<int> mark({
    required String siteKey,
    required String siteName,
    required String action,
  }) async {
    final startedAt = DateTime.now().millisecondsSinceEpoch;
    try {
      final f = await _file();
      f.writeAsStringSync(
        JsonUtils.encode({
          'siteKey': siteKey,
          'siteName': siteName,
          'action': action,
          'startedAt': startedAt,
          'stage': 'call',
        }),
        flush: true,
      );
    } catch (_) {
      // 标记写失败不挡点卡本身（最坏是这次闪退抓不到名字）。
    }
    return startedAt;
  }

  /// 动作回来后改阶段：调完（成功/失败都走 finally）把阶段改成
  /// 'returned'，不清文件——2.2.25：2.2.24 日志证明死在动作回来
  /// 之后 1~2 秒，回来就清掉抓不到；改完阶段由调用方 5 秒后 [clear]。
  /// 只改还写着这份标记的文件，身份对不上不动。
  static Future<void> updateStage({
    required String siteKey,
    required String action,
    required int startedAt,
    required String stage,
  }) async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      final m = _readSync(f);
      if (m == null) return;
      if (m['siteKey'] != siteKey ||
          m['action'] != action ||
          (m['startedAt'] as num?)?.toInt() != startedAt) {
        return;
      }
      f.writeAsStringSync(
        JsonUtils.encode({
          'siteKey': m['siteKey'],
          'siteName': m['siteName'],
          'action': m['action'],
          'startedAt': m['startedAt'],
          'stage': stage,
        }),
        flush: true,
      );
    } catch (_) {}
  }

  /// 调完清除（只清还写着这份标记的文件；后起的 action 已盖掉它时不动）。
  static Future<void> clear({
    required String siteKey,
    required String action,
    required int startedAt,
  }) async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      final m = _readSync(f);
      if (m == null) {
        f.deleteSync();
        return;
      }
      if (m['siteKey'] == siteKey &&
          m['action'] == action &&
          (m['startedAt'] as num?)?.toInt() == startedAt) {
        f.deleteSync();
      }
    } catch (_) {}
  }

  /// 删文件（启动报完定罪后调用，下次启动不再重复报）。
  static Future<void> clearFile() async {
    try {
      final f = await _file();
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  /// 读标记：null = 上次没有死在蜘蛛 action 里。
  static Future<Map<String, dynamic>?> read() async {
    try {
      final f = await _file();
      if (!f.existsSync()) return null;
      return _readSync(f);
    } catch (_) {
      return null;
    }
  }

  /// 同步读（无文件/坏文件返回 null，不抛）。
  static Map<String, dynamic>? _readSync(File f) {
    if (!f.existsSync()) return null;
    final parsed = JsonUtils.parseMap(f.readAsStringSync());
    if (parsed == null || parsed['siteKey'] is! String) return null;
    return {
      'siteKey': parsed['siteKey'],
      'siteName': parsed['siteName']?.toString() ?? '',
      'action': parsed['action']?.toString() ?? '',
      'startedAt': (parsed['startedAt'] as num?)?.toInt() ?? 0,
      // 旧文件（2.2.24）无 stage 字段，默认 'call'。
      'stage': parsed['stage']?.toString() ?? 'call',
    };
  }
}
