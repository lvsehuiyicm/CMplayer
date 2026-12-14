import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

/// sdcard/cmplayer pro 根目录 `.nomedia` 守卫（2026-09-20 用户紧急需求）：
/// 该目录下有缓存/下载的 ts 分段、音乐/小说缓存等二进制文件，缺 `.nomedia`
/// 时系统相册/媒体扫描器会把它们误当媒体收录。`.nomedia` 生效为目录级
/// （MediaScanner 不递归进入），放根一处覆盖整棵 cmplayer pro 子树。
///
/// 调用点：main() 启动序列 + AppLifecycleListener.onResume 双点确保——
/// 被用户/清理工具误删后最迟下次回前台自动补上。未授权存储时写失败静默
///（授权后 resume 路径自然补齐）。
Future<void> ensureDsPlayerNoMedia() async {
  if (!Platform.isAndroid) return;
  try {
    const dirPath = '/storage/emulated/0/cmplayer pro';
    final dir = Directory(dirPath);
    if (!dir.existsSync()) {
      // 首装尚未写过任何内容：提前建目录占位（含 .nomedia），后续写入点
      // 不必各自操心
      await dir.create(recursive: true);
    }
    final f = File('$dirPath/.nomedia');
    if (!f.existsSync()) {
      await f.writeAsString('', flush: true);
      debugPrint('[NoMedia] created $dirPath/.nomedia');
    }
  } catch (e) {
    // 未授权/只读 FUSE 等场景静默：主流程无关紧要
    debugPrint('[NoMedia] ensure failed: $e');
  }
}
