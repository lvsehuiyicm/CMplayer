import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

/// 目录递归枚举文件（2026-09-19 本地源深度扫描，需求 todo4#16：
/// 用户常在 spider/hipy、spider/dr3 里建子目录放源，一级扫描收不全）。
///
/// [maxDepth] = 允许下钻的子目录层数（0 = 仅 dir 直下）。传 2 即
/// 「最多 3 层目录」语义（dir 直下 + 两层子目录）。
/// 符号链接不跟随（防环）；任一层 IO 异常跳过该子目录不整体失败。
List<File> listFilesDeep(Directory dir, {int maxDepth = 2}) {
  final out = <File>[];
  void walk(Directory d, int depth) {
    List<FileSystemEntity> entries;
    try {
      entries = d.listSync(followLinks: false);
    } catch (e) {
      // 顶层目录列失败不要静默吞：调用方会把“读不到”误判成“空文件夹”
      // （子目录失败继续吞掉，只跳过该子目录）
      if (depth == 0) {
        debugPrint('[recursive_list] list failed: ${d.path}: $e');
      }
      return;
    }
    for (final e in entries) {
      if (e is File) {
        out.add(e);
      } else if (e is Directory && depth < maxDepth) {
        // __pycache__ = CPython 跑 py 源时自动生成的字节码缓存目录，
        // 不是源；扫进去会把 <name>.cpython-312.pyc 入库成假源（删掉
        // 即复活的「资源管理.cpython-312(PY) 文件已丢失」实锤）
        if (e.uri.pathSegments.where((s) => s.isNotEmpty).last ==
            '__pycache__') {
          continue;
        }
        walk(e, depth + 1);
      }
    }
  }

  walk(dir, 0);
  return out;
}
