import 'dart:async' show unawaited;

import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

import 'package:ds_player/pages/backup/restore_preview_page.dart' show showRestorePreview;
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/site/sub_link_import.dart';

/// 外部 intent 接收端（docs/plugin/PY-PLUGIN-DESIGN.md §6.4 扩展）：
/// Kotlin 经 com.dsplayer/py_plugin 通道转发两类外部输入——
/// 1. 「用 DsPlayer 打开」py 源文件（content/file 流字节）→ 弹窗确认
///    → 安装为 sdcard 本地源（换源列表带 (PY) 标识）
/// 2. dsplayer://sub 订阅深链（壳子通用能力，见 SubLinkImport）
///    → 转交通用层：确认 → 下载 → 落盘 sdcard/cmplayer pro 对应目录
class PyIncomingService extends GetxService {
  static const MethodChannel _channel = MethodChannel('com.dsplayer/py_plugin');

  @override
  void onInit() {
    super.onInit();
    // native→Dart 的 incoming 分发（Kotlin handleIncomingIntent 转发）
    _channel.setMethodCallHandler(_handle);
    // 冷启动场景：Kotlin 在 Flutter 就绪前收到 intent，已暂存——通知补发
    unawaited(_markReady());
  }

  Future<void> _markReady() async {
    // 本服务在 main() 里 put（runApp 之前）：若立刻 markReady，Kotlin 补发的
    // incoming 会在首帧绘制前被处理——SmartDialog overlay 未挂载时 show
    // 静默失效（弹窗不出现，荣耀 Android 16 冷启动实锤），且 root zone 跨
    // zone 调 SmartDialog 报 Zone mismatch。等首帧完成再就绪，转发/弹窗
    // 自然落到 UI 就绪之后。
    await WidgetsBinding.instance.endOfFrame;
    try {
      await _channel.invokeMethod<bool>('markReady');
    } catch (_) {
      // 非 Android/桥不可用静默
    }
  }

  Future<dynamic> _handle(MethodCall call) async {
    switch (call.method) {
      case 'incoming':
        final args = call.arguments;
        debugPrint('[PyIncoming]收到 incoming kind=${args is Map ? args['kind'] : '?'}');
        if (args is Map) {
          if (args['kind'] == 'sub') {
            // dsplayer://sub 订阅深链：壳子通用能力，转交通用层
            unawaited(SubLinkImport.confirmAndFetch(Map<String, dynamic>.from(args)));
            return null;
          }
          // 备份恢复 zip（BACKUP-RESTORE §5.5）：Kotlin 已拷缓存文件，直入
          // 恢复预览；拷贝失败 toast
          if (args['kind'] == 'restore') {
            final name = args['name']?.toString() ?? '备份';
            final path = args['path']?.toString();
            final error = args['error']?.toString();
            if ((error != null && error.isNotEmpty) ||
                path == null ||
                path.isEmpty) {
              SmartDialog.showToast('备份包「$name」读取失败：${error ?? '路径缺失'}');
            } else {
              debugPrint('[PyIncoming]backup zip restore: $path');
              unawaited(showRestorePreview(path));
            }
            return null;
          }
          final name = args['name']?.toString() ?? '';
          final bytes = args['bytes'];
          debugPrint('[PyIncoming]py文件 name=$name bytesType=${bytes.runtimeType}');
          if (bytes is Uint8List && name.isNotEmpty) {
            // SEND filter 是 */*（分享方 MIME 不统一，精确枚举会从分享菜单
            // 消失），图片/视频分享也会选中本 app——按扩展名守卫
            if (!name.toLowerCase().endsWith('.py')) {
              SmartDialog.showToast('仅支持导入 .py 源文件（当前：$name）');
              return null;
            }
            unawaited(_confirmAndInstall(name, bytes));
          }
        }
      case 'incomingFailed':
        final args = call.arguments;
        final name = args is Map ? args['name']?.toString() ?? '' : '';
        final error = args is Map ? args['error']?.toString() ?? '' : '';
        debugPrint('[PyIncoming]读流失败 name=$name err=$error');
        SmartDialog.showToast('py 源「$name」读取失败：$error');
      case 'externalInstalled':
        // ImportGateActivity 原生安装完成（docs/ui/IMPORT-AUTO-ROUTE-DESIGN.md
        // §八）：文件已落 sdcard，前台正在用的 app 按路由 lang 实时刷新对应
        // 源列表——hipy→py 本地源、js→QJS 本地源、dr3→drpy3 本地源、
        // html→Web 本地源；其余 lang（dr2/catvod/php/json/jx/txt/ds）无
        // 本端消费端不通知。app 未注册 SiteController（冷启动中）时由启动
        // 自扫兜底
        final installed = call.arguments;
        final name = installed is Map ? installed['name']?.toString() ?? '' : '';
        final lang = installed is Map ? installed['lang']?.toString() ?? '' : '';
        debugPrint('[PyIncoming]外部导入完成 name=$name lang=$lang，刷新本地源');
        if (Get.isRegistered<SiteController>()) {
          switch (lang) {
            case 'hipy':
            case 'py': // 存量别名
              await SiteController.to.syncPyLocalSources(force: true);
            case 'js':
              await SiteController.to.syncQjsLocalSources();
            case 'dr3':
              await SiteController.to.syncDrpy3LocalSources();
            case 'html':
              await SiteController.to.syncWebLocalSources();
          }
        }
    }
    return null;
  }

  // 审计 A：函数体守卫覆盖三通道（UI 手势/UiActions/adb）防重复弹安装框
  static bool _inFlight = false;

  Future<void> _confirmAndInstall(String name, Uint8List bytes) {
    if (_inFlight) return Future.value();
    _inFlight = true;
    // 守卫复位必须 whenComplete：覆盖整个确认框+安装流程，try/finally 不可用（async 体提前 return）
    return _doConfirmAndInstall(name, bytes).whenComplete(() => _inFlight = false);
  }

  Future<void> _doConfirmAndInstall(String name, Uint8List bytes) async {
    // sdcard 写入需要存储权限：app 被拉起处于前台，可走完整授权流程
    // （含 SAF 文件夹授权兜底——幽灵态设备「所有文件访问」不可用）
    final has = await StoragePermission.has();
    debugPrint('[PyIncoming]存储权限 has=$has');
    if (!has) {
      final err = await StoragePermission.ensureCompatible();
      debugPrint('[PyIncoming]授权流程结果 err=$err');
      if (err != null) {
        SmartDialog.showToast(err);
        return;
      }
    }
    debugPrint('[PyIncoming]弹安装确认框');
    // 授权/已授权都确保目录存在（11+ 跳系统页授权回来时目录尚不存在）
    PySourceStore.ensureLocalDir();
    final size = PySourceStore.humanSize(bytes.length);
    // fork GetX 无 Get.dialog/theme：用 SmartDialog 全局弹窗（CLAUDE.md 已知坑）
    final ok = await SmartDialog.show<bool>(
      builder: (ctx) => AlertDialog(
        title: const Text('检测到可用的 py 源',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        content: Text(
          '「$name」（$size）\n\n是否安装到本地源目录 '
          'sdcard/cmplayer pro/spider/py/？安装后将出现在点播源列表'
          '（带 (PY) 标识）。',
          style: const TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () =>
                SmartDialog.dismiss(status: SmartStatus.dialog, result: false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                SmartDialog.dismiss(status: SmartStatus.dialog, result: true),
            child: const Text('安装'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final installed = await PySourceStore.installFromBytes(name, bytes);
      if (Get.isRegistered<SiteController>()) {
        await SiteController.to.syncPyLocalSources(force: true);
      }
      SmartDialog.showToast(
          '已安装为本地源「${installed.endsWith('.py') ? installed.substring(0, installed.length - 3) : installed}」');
    } catch (e) {
      SmartDialog.showToast('py 源安装失败：$e');
    }
  }
}
