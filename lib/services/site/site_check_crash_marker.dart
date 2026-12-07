import 'dart:io';

import 'package:ds_player/utils/json_utils.dart';
import 'package:path_provider/path_provider.dart';

/// 源检测崩溃标记（2.2.15 jar 单源 → 2.2.17 扩到全部源 + 起步态）：
/// jar 源在主进程 DexClassLoader 里加载，死在原生层时 Java/Dart 都
/// 抓不住、也不留日志——检测页只能看到进程没了。标记是「测前写盘、测完
/// 清除」的哨兵文件。
///
/// 2.2.15 只记 jar 源：撒旦三回闪退里两回闪在 csp_Config 身上，第三回
/// （19:33 录屏）却闪在任何 jar 源开测之前、横幅没变——jar 之外的源和
/// 检测起步阶段是盲区。2.2.17 起每个桶各记一格：jar/py/qjs/dr3/http
/// 测前写自己那格、测完清掉；一轮开始先写起步时间。
///
/// 文件：`<appSupport>/site-check-crash-marker.json`；写盘 flush:true，
/// 进程被杀也留得下（断电不保，不影响定位）。
/// 形状：`{runStartedAt, slots: {桶名: {siteKey, siteName, siteType,
/// startedAt}}}`；格子空 = 那桶没在测源。单文件内各桶只动自己那格，
/// 读改写全程同步（await 只在取文件句柄之前），同 isolate 内不交错。
/// 一轮正常跑完/被停时删文件（只在「进程死了」时留下来）。
/// 旧格式（2.2.15 单源 `{siteKey, siteName, startedAt}`）读出来当 jar 格。
class SiteCheckCrashMarker {
  static const _fileName = 'site-check-crash-marker.json';

  /// 测试注入：flutter test 里 path_provider 不可用，测试可直接传目录；
  /// 生产传 null，走 getApplicationSupportDirectory。
  static Directory? testDir;

  static Future<File> _file() async {
    final dir = testDir ?? await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  /// 一轮开始：写下起步时间、清空各格（盖掉上次的旧标记）。
  static Future<void> markRunStarted() async {
    try {
      final f = await _file();
      f.writeAsStringSync(
        JsonUtils.encode({
          'runStartedAt': DateTime.now().millisecondsSinceEpoch,
          'slots': <String, Object?>{},
        }),
        flush: true,
      );
    } catch (_) {
      // 标记写失败不挡检测本身（最坏是这次闪退抓不到名字）。
    }
  }

  /// 测前标记：写下本桶正在测的源。调用方必须在测完（finally）调
  /// [clearSlot]。文件不存在时新建（单源重测不经过 run）。
  static Future<void> markSlot({
    required String bucket,
    required String siteKey,
    required String siteName,
    required String siteType,
  }) async {
    try {
      final f = await _file();
      final m = _readSync(f);
      (m['slots'] as Map<String, dynamic>)[bucket] = {
        'siteKey': siteKey,
        'siteName': siteName,
        'siteType': siteType,
        'startedAt': DateTime.now().millisecondsSinceEpoch,
      };
      f.writeAsStringSync(JsonUtils.encode(m), flush: true);
    } catch (_) {}
  }

  /// 测完清除本桶那格（只清还写着这个源的那格；并行桶里后起的源已盖
  /// 掉它时不动）。格子全空后删文件（只在「进程死了」时留下来）。
  static Future<void> clearSlot({
    required String bucket,
    required String siteKey,
  }) async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      final m = _readSync(f);
      final slots = m['slots'] as Map<String, dynamic>;
      final slot = slots[bucket];
      if (slot is Map && slot['siteKey'] == siteKey) {
        slots.remove(bucket);
      }
      if (slots.isEmpty) {
        f.deleteSync();
      } else {
        f.writeAsStringSync(JsonUtils.encode(m), flush: true);
      }
    } catch (_) {}
  }

  /// 删文件（横幅「知道了」+ 一轮正常收尾）。
  static Future<void> clear() async {
    try {
      final f = await _file();
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  /// 读标记：null = 上次没有死在检测里。旧格式归一成 jar 格。
  static Future<Map<String, dynamic>?> read() async {
    try {
      final f = await _file();
      if (!f.existsSync()) return null;
      return _readSync(f);
    } catch (_) {
      return null;
    }
  }

  /// 同步读 + 归一（无文件返回空表；坏文件返回空表，不抛）。
  static Map<String, dynamic> _readSync(File f) {
    if (!f.existsSync()) {
      return {
        'runStartedAt': DateTime.now().millisecondsSinceEpoch,
        'slots': <String, dynamic>{},
      };
    }
    final parsed = JsonUtils.parseMap(f.readAsStringSync());
    if (parsed == null) {
      return {
        'runStartedAt': DateTime.now().millisecondsSinceEpoch,
        'slots': <String, dynamic>{},
      };
    }
    return _normalize(parsed);
  }

  /// 归一成 v2 形：`{runStartedAt: int, slots: {桶: {siteKey, siteName,
  /// siteType, startedAt}}}`。旧单源格式当 jar 格。
  static Map<String, dynamic> _normalize(Map<String, dynamic> m) {
    final slots = <String, dynamic>{};
    final rawSlots = m['slots'];
    if (rawSlots is Map) {
      for (final e in rawSlots.entries) {
        if (e.value is Map) {
          slots[e.key.toString()] = Map<String, dynamic>.from(e.value as Map);
        }
      }
    } else if (m['siteKey'] is String) {
      slots['jar'] = {
        'siteKey': m['siteKey'],
        'siteName': m['siteName'] ?? '',
        'siteType': 'jar',
        'startedAt': m['startedAt'] ?? 0,
      };
    }
    return {
      'runStartedAt': (m['runStartedAt'] as num?)?.toInt() ??
          (m['startedAt'] as num?)?.toInt() ??
          0,
      'slots': slots,
    };
  }
}
