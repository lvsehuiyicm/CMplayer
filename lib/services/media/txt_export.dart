import 'dart:convert' show utf8;
import 'dart:io' show File, Platform;
import 'dart:typed_data' show Uint8List;

import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// TXT 导出落地（docs/reader/BOOKSHELF-DESIGN.md §3.2）：
/// Android → 系统分享面板（临时文件，可发微信/存文件管理器）；
/// Windows → 系统保存对话框（file_picker.saveFile 收 bytes 自写文件）。
/// 内容拼接在 NovelDownloadService.buildTxtContent（DrPlayer 同款格式）。
abstract final class TxtExporter {
  /// 导出一本书；返回是否成功落地（用户取消分享/保存 = false）
  static Future<bool> export(NovelShelfItem item) async {
    final String content;
    try {
      content = await NovelDownloadService.to.buildTxtContent(item.key);
    } catch (e) {
      SmartDialog.showToast('$e');
      return false;
    }
    final fileName = '${_safeFileName(item.vodName)}.txt';
    final bytes = Uint8List.fromList(utf8.encode(content));
    try {
      if (Platform.isWindows) {
        final uri = await FilePicker.saveFile(
          fileName: fileName,
          bytes: bytes,
          mimeType: 'text/plain',
        );
        if (uri == null) return false; // 用户取消
        SmartDialog.showToast('已保存：${uri.toFilePath()}');
        return true;
      }
      // Android：缓存目录临时文件 → 分享面板（v13 新 API SharePlus.instance.share）
      final tmp = await getTemporaryDirectory();
      final f = File('${tmp.path}/$fileName');
      await f.writeAsBytes(bytes, flush: true);
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(f.path, mimeType: 'text/plain', name: fileName)],
          title: item.vodName,
        ),
      );
      return true;
    } catch (e) {
      SmartDialog.showToast('导出失败：$e');
      return false;
    }
  }

  /// 文件名消毒：Windows/Android 非法字符剔除，超长截断
  static String _safeFileName(String name) {
    final cleaned = name
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '')
        .trim();
    if (cleaned.isEmpty) return '导出书籍';
    return cleaned.length > 60 ? cleaned.substring(0, 60) : cleaned;
  }
}
