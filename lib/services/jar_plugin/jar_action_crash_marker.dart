import 'dart:io';

import 'package:ds_player/utils/json_utils.dart';
import 'package:path_provider/path_provider.dart';

/// 蜘蛛调用崩溃标记（2.2.24 建、2.2.25 分阶段、2.2.40 扩到全部蜘蛛调用）：
/// 配置中心点卡闪退定位——死在 Dart 外面（蜘蛛自己起的线程 / 原生层 /
/// 蜘蛛主动杀进程），日志里没有点卡记录、闪退也没有任何 Dart 报错，
/// 标记是唯一能定罪的办法。
///
/// 2.2.24–2.2.39 的教训：标记只包 JarSpiderClient.action()，点卡走
/// detail/category 等路时一次都没记上，定罪句从没出现过；定罪句还只
/// 在重开那次会话的悬浮日志内存里、报完就清，晚导出就丢。所以 2.2.40
/// 两处改硬：① 标记挪到 _callRaw（全部蜘蛛调用的唯一漏斗：home/
/// category/detail/search/play/action 都经这里），不管点卡走哪条路
/// 都留得下，并记下方法名；② 定罪句除写悬浮日志外，再写一份到手机
/// 存储 /storage/emulated/0/cmplayer pro/last-crash.txt（main 里），
/// 重开几次、晚导出都丢不了。
///
/// 标记写盘 flush:true，进程被杀也留得下（断电不保，不影响定位）。
/// 文件：`<appSupport>/jar-action-crash-marker.json`；形状：
/// `{siteKey, siteName, method, label, startedAt, stage}`，
/// stage 为 'call'（调蜘蛛中）或 'returned'（调用已回来，5 秒窗口内）。
/// method 是桥方法名（action/detailContent/categoryContent/…），
/// label 是人话标签（动作串 / 详情 id / 分类 tid…）。
/// 单文件单格（一次只跑一个调用）；[clear] 与 [updateStage] 只动
/// 还写着同一份标记的文件，并行里后起的调用已盖掉它时不动（源检测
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

  /// 调蜘蛛前标记：写下正在调的源、方法和标签，阶段 'call'。返回 startedAt
  /// （毫秒），调用方调 [clear] / [updateStage] 时原样传回，用作身份比对。
  static Future<int> mark({
    required String siteKey,
    required String siteName,
    required String method,
    required String label,
  }) async {
    final startedAt = DateTime.now().millisecondsSinceEpoch;
    try {
      final f = await _file();
      f.writeAsStringSync(
        JsonUtils.encode({
          'siteKey': siteKey,
          'siteName': siteName,
          'method': method,
          'label': label,
          'startedAt': startedAt,
          'stage': 'call',
        }),
        flush: true,
      );
    } catch (_) {
      // 标记写失败不挡调用本身（最坏是这次闪退抓不到名字）。
    }
    return startedAt;
  }

  /// 调用回来后改阶段：调完（成功/失败都走 finally）把阶段改成
  /// 'returned'，不清文件——2.2.24 日志证明死在调用回来之后 1~2 秒，
  /// 回来就清掉抓不到；改完阶段由调用方 5 秒后 [clear]。
  /// 只改还写着这份标记的文件，身份对不上不动。
  static Future<void> updateStage({
    required String siteKey,
    required String label,
    required int startedAt,
    required String stage,
  }) async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      final m = _readSync(f);
      if (m == null) return;
      if (m['siteKey'] != siteKey ||
          m['label'] != label ||
          (m['startedAt'] as num?)?.toInt() != startedAt) {
        return;
      }
      f.writeAsStringSync(
        JsonUtils.encode({
          'siteKey': m['siteKey'],
          'siteName': m['siteName'],
          'method': m['method'],
          'label': m['label'],
          'startedAt': m['startedAt'],
          'stage': stage,
        }),
        flush: true,
      );
    } catch (_) {}
  }

  /// 调完清除（只清还写着这份标记的文件；后起的调用已盖掉它时不动）。
  static Future<void> clear({
    required String siteKey,
    required String label,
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
          m['label'] == label &&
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

  /// 读标记：null = 上次没有死在蜘蛛调用里。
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
  /// 旧文件（2.2.24–2.2.39）只有 action 字段、无 method/label：
  /// method 默认 'action'，label 取 action 的值。
  static Map<String, dynamic>? _readSync(File f) {
    if (!f.existsSync()) return null;
    final parsed = JsonUtils.parseMap(f.readAsStringSync());
    if (parsed == null || parsed['siteKey'] is! String) return null;
    final label = parsed['label']?.toString() ??
        parsed['action']?.toString() ??
        '';
    return {
      'siteKey': parsed['siteKey'],
      'siteName': parsed['siteName']?.toString() ?? '',
      'method': parsed['method']?.toString() ?? 'action',
      'label': label,
      // 旧读法兼容：action 即 label。
      'action': label,
      'startedAt': (parsed['startedAt'] as num?)?.toInt() ?? 0,
      // 旧文件（2.2.24）无 stage 字段，默认 'call'。
      'stage': parsed['stage']?.toString() ?? 'call',
    };
  }
}
