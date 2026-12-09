import 'dart:io' show Directory, File;

import 'package:ds_player/services/log/audit_log.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:path_provider/path_provider.dart';

/// 嗷呜二阶段 jar 导出（诊断取证，一次性功能）。
///
/// 背景：嗷呜的 jar 蜘蛛分两段——配置里 `spider` 字段指向的 PNG 藏的是
/// 启动器 jar（JarLoader 下载到应用缓存目录 `cache/jar/<md5>.jar`），
/// 真逻辑在启动器运行时再从网上拉的二阶段包 `woshinidie.jar` 里。
/// 二阶段包的落点是启动器 dex 自己的逻辑，不是 JarLoader 定的。
///
/// 落点实测依据（本地启动器 dex `aowu/spider-jar/extracted/classes.dex`
/// 反汇编，2026-12-08）：
/// - `merge/l1lIl1l1IlIlIl1l1I/l1lIl1l1IlIlIl1l1I.call()`：
///   `new File(context.getFilesDir(), "aowu")`（建目录）→
///   `new File(aowuDir, "woshinidie.jar")`（方法引用 0xd9 =
///   `File.<init>(File, String)`，字符串索引 390 = `"woshinidie.jar"`）。
/// - 同类的 `l1l1I1l1l1l1Il1Il1`（下载器）：目标文件不存在或 md5 不符才
///   下载（先写 `<名>.tmp`，md5 校验通过后 `renameTo` 覆盖）；md5/url
///   是运行时从站上 JSON 取的（`https://9763.kstore.vip/` 优先，
///   `http://xn--nsr30b.cc/files/` 兜底）。
/// - 所以固定落点是应用私有目录
///   `<files>/aowu/woshinidie.jar`，即 release 包
///   `/data/data/com.cmplayer.tv/files/aowu/woshinidie.jar`
///  （Android 也常显示为 `/data/user/0/com.cmplayer.tv/files/...`，
///   同一文件）。
///
/// 触发时机：第一次用嗷呜的 jar 源时（`JarSpiderClient._ensureLoaded` →
/// 桥 `parseJar` → `Init.init` → 原生 `NativeAmns.getSpider` → 上述
/// `call()`），不在应用启动时。嗷呜视频源能播、配置中心页能打开，
/// 就说明这次下载已成功过，文件应当在；反之（从没打开过嗷呜源）文件
/// 不存在，导出会明确提示而不是静默失败。
///
/// 导出复用两条应用内已验证的机制，不发明新权限、新目录：
/// 1. 主路：直拷到 `/storage/emulated/0/cmplayer/woshinidie.jar`——
///    与 `LogExporter.saveToSdcard`（`/sdcard/cmplayer/logs/`）、
///    catLib 落盘（`/sdcard/cmplayer/catLib/`）同一根目录、同一写权限，
///    文件管理器直接可见，路径固定、一次点到位。
/// 2. 回落：直拷失败（无写权限，Android 16 上可能）时走
///    `FilePicker.saveFile`（SAF 系统保存框，用户自选位置，无需权限；
///    与本页「导出收藏 / 导出历史」同一调用）。
abstract final class JarExporter {
  /// 二阶段 jar 文件名（启动器 dex 里写死）。
  static const String jarFileName = 'woshinidie.jar';

  /// 应用私有目录下二阶段 jar 所在子目录名（启动器 dex 里写死）。
  static const String _jarDirName = 'aowu';

  /// 用户可见的导出根目录（与日志落盘、catLib 同一根）。
  static const String sdcardDir = '/storage/emulated/0/cmplayer';

  /// 应用私有目录下已下载的二阶段 jar（存在且非空才返回）。
  ///
  /// 两个候选根都试：仓内约定 `getApplicationSupportDirectory()` 即
  /// app files 根（见 `service_model.dart` filesDir 注释），但
  /// path_provider 在 Android 上的两个目录映射不便在无工具链的本机上
  /// 逐字核实，按存在性二选一最稳妥；都不存在返回 null。
  static Future<File?> findDownloadedJar() async {
    final roots = <Directory>[
      await getApplicationSupportDirectory(),
      await getApplicationDocumentsDirectory(),
    ];
    for (final root in roots) {
      final f = File('${root.path}/$_jarDirName/$jarFileName');
      if (await f.exists() && await f.length() > 0) return f;
    }
    return null;
  }

  /// 一键导出。返回 true = 文件已交到用户手里（主路直拷或回落保存框）；
  /// false = 源 jar 不存在（已 toast 提示原因）或用户在保存框里取消。
  /// 失败（写权限/保存框异常）也 toast，不静默。
  static Future<bool> export() async {
    final src = await findDownloadedJar();
    if (src == null) {
      SmartDialog.showToast(
        '还没下载到 $jarFileName：先打开一次嗷呜的源（首页加载出来即可），再回来导出',
      );
      return false;
    }
    // 主路：固定位置直拷，用户在文件管理器一眼能找到。
    try {
      final dir = Directory(sdcardDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final dst = File('${dir.path}/$jarFileName');
      await src.copy(dst.path);
      final size = await dst.length();
      SmartDialog.showToast('已导出：$sdcardDir/$jarFileName（$size 字节）');
      Audit.log('data.export', target: jarFileName);
      return true;
    } catch (_) {
      // 直拷失败（常见于无写权限）→ 回落 SAF 系统保存框。
    }
    try {
      final bytes = await src.readAsBytes();
      final location = await FilePicker.saveFile(
        fileName: jarFileName,
        type: FileType.custom,
        allowedExtensions: ['jar'],
        bytes: bytes,
      );
      if (location != null) {
        SmartDialog.showToast('已导出');
        Audit.log('data.export', target: jarFileName);
        return true;
      }
      return false; // 用户在保存框里取消
    } catch (e) {
      SmartDialog.showToast('导出失败：$e');
      return false;
    }
  }
}
