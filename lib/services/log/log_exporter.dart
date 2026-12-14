import 'dart:convert' show utf8;
import 'dart:io' show Directory, File, Platform;
import 'dart:typed_data' show Uint8List;

import 'package:ds_player/common/constants.dart';
import 'package:ds_player/services/diag/play_diag.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/pages/log/log_root_context.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kDebugMode, kProfileMode;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// 日志导出（docs/infra/LOGGER-DESIGN.md §4.3.4）：剪贴板 / 保存 .txt / 系统分享。
/// 双平台落地策略照 TxtExporter（Windows → FilePicker.saveFile；Android →
/// 临时文件 + SharePlus.share），但内容拼接独立于小说导出（其 export() 入参
/// 是 NovelShelfItem，不可直接复用——设计 §3.6）。
///
/// 头部固定带环境快照（含构建类型）：release 混淆包的堆栈须配合
/// `flutter symbolize -i <stack> -d build/symbols/app.android-arm64.symbols`
/// 还原（§4.7）。
abstract final class LogExporter {
  static String get buildType => kDebugMode
      ? 'debug'
      : kProfileMode
          ? 'profile'
          : 'release-obfuscated（堆栈需 flutter symbolize + build/symbols 还原）';

  /// 导出内容 = 环境快照 + 全量缓冲（按时间正序）+ 播放诊断（§4.4）
  static String buildContent() {
    final bus = LogBus.instance;
    final site = Get.isRegistered<SiteController>()
        ? SiteController.to.current.value?.name
        : null;
    final env = PlayDiag.cachedEnv;
    final b = StringBuffer()
      ..writeln('# DsPlayer 日志导出')
      ..writeln('版本: v${Constants.appVersion} · 构建: $buildType')
      ..writeln(
          '平台: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
    if (env != null) {
      // 诊断报告全字段（HARMONY-DIAG-DESIGN §4.2；桌面自测字段为 unknown）
      b
        ..writeln(
            '设备: ${env['manufacturer']} ${env['model']} · 系统: ${env['osVersion']}')
        ..writeln(
            '显示: ${env['display']} · ABI: ${env['abi']} · 网络: ${env['netType']}')
        ..writeln('鸿蒙判读: ${env['harmonyHint']}')
        ..writeln(
            '内核: ${env['kernel']} · 硬件渲染: ${env['hwRender']} · '
            '硬解: ${env['hwdec']} · mpv插件: ${env['mpvPlugin']}');
    } else {
      b.writeln(
          '内核: ${Pref.playerKernel.name} · 硬件渲染: ${Pref.hwRender ? 'on' : 'off'}');
    }
    b
      ..writeln(
          '源: ${site ?? '-'} · 路由: ${Get.currentRoute} · 时间: ${DateTime.now()}')
      ..writeln('--- 日志（${bus.totalCount} 条，丢弃 ${bus.dropped} 条） ---');
    for (final r in bus.snapshot()) {
      b.writeln(r.oneLine());
    }
    // 播放会话时间线（PlayDiag 独立数据面，§4.4 一键诊断报告）
    b.writeln(PlayDiag.buildReport());
    return b.toString();
  }

  /// 诊断报告（关于页「生成播放诊断报告」入口，同一内容强调转发）：
  /// 先确保环境快照已取（Android 通道异步）
  static Future<String> buildDiagReport() async {
    await PlayDiag.ensureEnv();
    return buildContent();
  }

  /// 导出选单（标题栏 ⋮ / 状态栏 / 关于页共用）；[content] 覆盖默认内容，
  /// [filePrefix] 定制落盘文件名前缀
  static Future<void> showExportSheet(
    BuildContext context, {
    String? content,
    String filePrefix = 'cmplayer_log',
  }) async {
    final text = content ?? buildContent();
    await showLogSheet(
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 8),
          ListTile(
            dense: true,
            leading: const Icon(Icons.copy_rounded, size: 18),
            title: const Text('复制到剪贴板', style: TextStyle(fontSize: 13)),
            onTap: () async {
              dismissLogSheet();
              await Clipboard.setData(ClipboardData(text: text));
              SmartDialog.showToast('已复制（${text.length} 字符）');
            },
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.save_outlined, size: 18),
            title: const Text('保存为 .txt', style: TextStyle(fontSize: 13)),
            onTap: () {
              dismissLogSheet();
              saveTxt(text, filePrefix: filePrefix);
            },
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.share_rounded, size: 18),
            title: const Text('系统分享', style: TextStyle(fontSize: 13)),
            onTap: () {
              dismissLogSheet();
              share(text, filePrefix: filePrefix);
            },
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  /// 保存为 .txt（宿主导出面板直接消费；Android 侧经系统分享交付文件）
  static Future<void> saveTxt(String content,
      {String filePrefix = 'cmplayer_log'}) async {
    await _saveFile(content, filePrefix);
  }

  /// 免交互直接落盘到 sdcard 固定目录（**自动化/AI 排查专用**）。
  ///
  /// 与 [saveTxt] 的区别：不走系统分享/SAF 选择器（那些需要用户点选，
  /// 自动化无法完成）。直接写
  /// `/sdcard/cmplayer pro/logs/<prefix>_<时间戳>.txt`，配合 adb pull 即可
  /// 一条命令取回本地分析——真机日志被 ROM 屏蔽（荣耀 logcat 全盲）时
  /// 这是唯一可靠的取证通道。
  ///
  /// 返回落盘路径（失败返回 null，不抛——取证失败不该影响主流程）。
  static Future<String?> saveToSdcard(
      {String filePrefix = 'cmplayer_log'}) async {
    try {
      final content = buildContent();
      final dir = Directory('/storage/emulated/0/cmplayer pro/logs');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final f = File('${dir.path}/${_fileName(filePrefix)}');
      await f.writeAsString(content, flush: true);
      _pruneOldLogs(dir, keep: 10);
      return f.path;
    } catch (_) {
      return null;
    }
  }

  /// 只保留最近 [keep] 份落盘日志（超出按修改时间删除）。
  /// 排查用途的文件会随每次调用累积，不清会一直堆在用户 sdcard 上。
  static void _pruneOldLogs(Directory dir, {required int keep}) {
    try {
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.txt'))
          .toList()
        ..sort((a, b) =>
            b.statSync().modified.compareTo(a.statSync().modified));
      for (final f in files.skip(keep)) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 系统分享文本（宿主导出面板直接消费）
  static Future<void> share(String content,
      {String filePrefix = 'cmplayer_log'}) async {
    await _share(content, filePrefix);
  }

  static Future<void> _saveFile(String content, String filePrefix) async {
    final bytes = Uint8List.fromList(utf8.encode(content));
    try {
      if (Platform.isWindows) {
        final uri = await FilePicker.saveFile(
          fileName: _fileName(filePrefix),
          bytes: bytes,
          mimeType: 'text/plain',
        );
        if (uri == null) return; // 用户取消
        SmartDialog.showToast('已保存：${uri.toFilePath()}');
      } else {
        final tmp = await getTemporaryDirectory();
        final f = File('${tmp.path}/${_fileName(filePrefix)}');
        await f.writeAsBytes(bytes, flush: true);
        await SharePlus.instance.share(
          ShareParams(
            files: [
              XFile(f.path, mimeType: 'text/plain',
                  name: _fileName(filePrefix))
            ],
            title: 'DsPlayer 日志',
          ),
        );
      }
      Audit.log('data.export', target: '日志');
    } catch (e) {
      SmartDialog.showToast('导出失败：$e');
    }
  }

  static Future<void> _share(String content, String filePrefix) async {
    if (PlatformUtils.isDesktop) {
      // 桌面无分享面板：直接走保存
      await _saveFile(content, filePrefix);
      return;
    }
    try {
      await SharePlus.instance.share(
        ShareParams(text: content, title: 'DsPlayer 日志'),
      );
      Audit.log('data.export', target: '日志');
    } catch (e) {
      SmartDialog.showToast('分享失败：$e');
    }
  }

  static String _fileName(String filePrefix) {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${filePrefix}_${now.year}${two(now.month)}${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}.txt';
  }
}
