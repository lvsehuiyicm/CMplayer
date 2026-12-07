import 'dart:io';

import 'package:ds_player/utils/json_utils.dart';
import 'package:path_provider/path_provider.dart';

/// 源检测崩溃标记（2.2.15，xu 2026-12-07 拍板）：jar 源在主进程
/// DexClassLoader 里加载，死在原生层时 Java/Dart 都抓不住、也不留日志——
/// 检测页只能看到进程没了。标记是「测前写盘、测完清除」的哨兵文件：测
/// 每个 jar 源之前先把名字写到手机上，测完（无论成败）清掉；下次打开
/// 检测页如果文件还在，说明上次就是测到这个源时闪退的，一次就能抓到
/// 是哪个源。
///
/// 文件：`<appSupport>/site-check-crash-marker.json`；写盘 flush:true，
/// 进程被杀也留得下（断电不保，不影响定位）。
/// 单文件哨兵只支持串行：jar 桶恒 1（site_checker.dart），并行时多源
/// 共用一个文件会互相覆盖，标记作废。
class SiteCheckCrashMarker {
  static const _fileName = 'site-check-crash-marker.json';

  /// 测试注入：flutter test 里 path_provider 不可用，测试可直接传目录；
  /// 生产传 null，走 getApplicationSupportDirectory。
  static Directory? testDir;

  static Future<File> _file() async {
    final dir = testDir ?? await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  /// 测前标记：写下正在测的源。调用方必须在测完（finally）调 [clear]。
  static Future<void> mark({
    required String siteKey,
    required String siteName,
  }) async {
    try {
      final f = await _file();
      await f.writeAsString(
        JsonUtils.encode({
          'siteKey': siteKey,
          'siteName': siteName,
          'startedAt': DateTime.now().millisecondsSinceEpoch,
        }),
        flush: true,
      );
    } catch (_) {
      // 标记写失败不挡检测本身（最坏是这次闪退抓不到名字）。
    }
  }

  /// 测完清除（成败都清；只在「进程死了」时留下来）。
  static Future<void> clear() async {
    try {
      final f = await _file();
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// 读标记：null = 上次没有死在检测里。
  static Future<Map<String, dynamic>?> read() async {
    try {
      final f = await _file();
      if (!await f.exists()) return null;
      return JsonUtils.parseMap(await f.readAsString());
    } catch (_) {
      return null;
    }
  }
}
