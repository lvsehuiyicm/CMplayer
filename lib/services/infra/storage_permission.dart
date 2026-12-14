import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';

/// sdcard 存储权限（app 级基础能力）：检查与引导授权。
///
/// 归属说明：权限是壳子通用功能（外部打开 py 文件、订阅深链落盘、
/// 本地源扫描都依赖），不绑定任何插件；底层 MethodChannel 通道暂由
/// py 插件桥承载（历史原因，其 Kotlin 侧实现本就是 app 级 appops/
/// 系统页跳转），通道重构前调用侧一律走本层与 py 插件解耦。
abstract final class StoragePermission {
  /// 已授予「所有文件访问」（11+）/ WRITE（legacy）返回 true。
  /// 11+ 判据是**实写测试**（sdcard/cmplayer pro 建删探测文件）+ 开关/SAF
  /// 机制位——厂商 ROM 存在「开关已开但 FUSE 实际拒绝」的幽灵态
  /// （荣耀 Android 16 实锤：appops allow 但 run-as Permission denied），
  /// 只看开关会误判，能写才是真有权限。
  static Future<bool> has() => PyPluginManager.hasStoragePermission();

  /// 引导授权：11+ 直接跳系统「所有文件访问」页。返回 null=已授权或
  /// 系统页已拉起（用户开启后返回由调用方重新检查）；非 null 为失败原因。
  static Future<String?> ensure() => PyPluginManager.ensureStoragePermission();

  /// 完整授权流程（有交互，阻塞至完成/取消）。兼容三级现实：
  /// ①「所有文件访问」开关已开但实际不可写（幽灵态）→ 直接拉 SAF
  ///   文件夹授权（阻塞至用户选择；tree grant 是否放行 dart:io 直接
  ///   路径因 ROM 而异，has() 会实测授权树可不可读，不只看“有授权”）；
  /// ② 开关未开 → 跳系统页（用户开启返回后**重新进入业务流程**，
  ///   再次调用本方法时 has() 已通过或进入①）。
  /// 返回 null=已具备写权限；非 null=提示文案（调用方 toast 后终止）。
  static Future<String?> ensureCompatible() async {
    if (await has()) return null;
    if (!await PyPluginManager.needsFolderAccess()) {
      final err = await ensure();
      return err ?? '请在系统页开启「所有文件访问」后重试';
    }
    final phys = await PathPicker.pickDirectory();
    if (phys == null) return '未完成文件夹授权'; // 取消或解析失败（后者封装已 toast）
    if (await has()) return null;
    return '文件夹授权后仍无法写入，请选择 cmplayer pro 文件夹重试';
  }
}
