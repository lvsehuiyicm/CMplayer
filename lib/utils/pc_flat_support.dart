import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:path_provider_windows/path_provider_windows.dart';

/// 数据根扁平化（2026-10-10 用户拍板，open 版沿用）。
///
/// path_provider(windows) 缺省把 appSupport 落在
/// `%APPDATA%/(CompanyName)/(ProductName)`（= `%APPDATA%\com.dsplayer\ds_player`），
/// 公司目录里只套一个产品目录、且模拟树再叠一层 `cmplayer`
/// （`...\ds_player\cmplayer`），两层难看。改型目标布局：
///
/// ```text
/// %APPDATA%\com.dsplayer\          ← appSupport 直接扁平（shim 剥产品段）
///     plugins\ hive\ logs\ ...     ← 原 ds_player 内容上提一层
///     sdcard\                      ← 桌面 sdcard 模拟根（↔ /storage/emulated/0）
///         cmplayer\                ← 模拟树（↔ /sdcard/cmplayer；spider/server/catLib）
/// ```
///
/// 由此「sdcard 根 + cmplayer/…」的全部既有拼法（源仓/网关根/__sdcard__
/// 占位符展开）零改动获得与移动端逐段对应的映射。Android 零变化
/// （shim 不安装、迁移不执行）。
///
/// open 版产品段 = `ds_player`（与 1.0 同），数据根与 1.0 对齐。
abstract final class PcFlatSupport {
  static bool installed = false;

  /// 需要剥除的产品段名（open 版与 1.0 同段）
  static const _productSegments = {'ds_player'};

  /// 剥掉 path_provider(windows) 自动追加的产品段。必须在一切
  /// getApplicationSupportDirectory 调用前执行（main 首步）
  static void install() {
    if (installed || !Platform.isWindows) return;
    if (PathProviderPlatform.instance is! PathProviderWindows) return;
    PathProviderPlatform.instance = _FlatSupportShim();
    installed = true;
  }
}

/// PathProviderWindows 无实例状态（各方法直查系统），继承重写单一入口即可
class _FlatSupportShim extends PathProviderWindows {
  @override
  Future<String?> getApplicationSupportPath() async {
    final raw = await super.getApplicationSupportPath();
    if (raw == null) return null;
    // 剥段防御：非预期形态（无已知产品段可剥）时保持原值
    return PcFlatSupport._productSegments.contains(p.basename(raw).toLowerCase())
        ? p.dirname(raw)
        : raw;
  }
}

/// 旧布局一次性迁移（幂等，逐项 rename、失败留旧下次重试）：
/// - 旧根 `<新根>\ds_player\`；子项 `cmplayer\` → `<新根>\sdcard\cmplayer\`
/// - 其余子项上提一层；目标已存在跳过留旧
/// 必须在一切路径消费者（GStorage/FileErrorSink/插件扫描）之前执行。
/// [newRootPath] 传迁移后的 appSupport（main 的 appSupportDirPath）
Future<void> migratePcFlatDataRoot(String newRootPath) async {
  if (!Platform.isWindows) return;
  final newRoot = Directory(newRootPath);
  final oldRoot = Directory(p.join(newRootPath, 'ds_player'));
  if (!oldRoot.existsSync()) return; // 全新安装或已迁移
  newRoot.createSync(recursive: true);
  for (final e in oldRoot.listSync(followLinks: false)) {
    final name = p.basename(e.path);
    try {
      if (name == 'cmplayer' && e is Directory) {
        // 模拟树 → sdcard/cmplayer。合并语义（勿预建目标后 rename——
        // Windows 对已存在目录 rename 必败，首轮迁移即栽在此）：只建父，
        // 目标存在时逐子项并入（同名跳过），不存在时整树直改
        final dst = Directory(p.join(newRootPath, 'sdcard', 'cmplayer'));
        if (dst.existsSync()) {
          _mergeTreeInto(e, dst);
          if (e.listSync(followLinks: false).isEmpty) e.deleteSync();
        } else {
          dst.parent.createSync(recursive: true);
          e.renameSync(dst.path);
        }
      } else {
        final dst = p.join(newRootPath, name);
        if (FileSystemEntity.typeSync(dst) != FileSystemEntityType.notFound) {
          continue; // 目标已占：跳过留旧（幂等重试空间）
        }
        e.renameSync(dst);
      }
    } catch (_) {
      // 被占/权限：留旧，下次启动重试
    }
  }
  // 旧壳清尾：全部迁空则删；有残留保留（幂等重试依据）
  try {
    if (oldRoot.listSync(followLinks: false).isEmpty) {
      oldRoot.deleteSync();
    }
  } catch (_) {}
}

/// 逐子项把 [src] 并入 [dst]（同名跳过；失败留旧）——新旧树并存的
/// 修复态收敛（首轮迁移目标被预建致 rename 失败后的场景）
void _mergeTreeInto(Directory src, Directory dst) {
  for (final e in src.listSync(followLinks: false)) {
    final name = p.basename(e.path);
    final target = p.join(dst.path, name);
    try {
      if (FileSystemEntity.typeSync(target) != FileSystemEntityType.notFound) {
        continue;
      }
      e.renameSync(target);
    } catch (_) {}
  }
}
