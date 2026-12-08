// 远程 JS 模块缓存过期判定守卫。
//
// 7 天有效期（AVBox setCache(604800) 同款）：mtime 超过 7 天按过期算，
// 调用方过期重下；mtime 读不到也按过期算。
import 'dart:io';

import 'package:ds_player/services/qjs_plugin/remote_module_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('远程模块缓存过期判定', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('remote_module_cache_');
    });

    tearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    File stampFile(DateTime mtime) {
      final f = File('${tmp.path}/mod.js')
        ..writeAsStringSync('// x')
        ..setLastModifiedSync(mtime);
      return f;
    }

    test('刚下载的不过期', () {
      final now = DateTime.now();
      expect(isRemoteModuleCacheExpired(stampFile(now), now: now), isFalse);
    });

    test('6 天 23 小时的不过期', () {
      final now = DateTime.now();
      expect(
        isRemoteModuleCacheExpired(
          stampFile(now.subtract(const Duration(days: 6, hours: 23))),
          now: now,
        ),
        isFalse,
      );
    });

    test('正好 7 天的过期', () {
      final now = DateTime.now();
      expect(
        isRemoteModuleCacheExpired(
          stampFile(now.subtract(const Duration(days: 7))),
          now: now,
        ),
        isTrue,
      );
    });

    test('8 天前的过期', () {
      final now = DateTime.now();
      expect(
        isRemoteModuleCacheExpired(
          stampFile(now.subtract(const Duration(days: 8))),
          now: now,
        ),
        isTrue,
      );
    });

    test('文件不存在按过期算', () {
      expect(
        isRemoteModuleCacheExpired(File('${tmp.path}/missing.js')),
        isTrue,
      );
    });
  });
}
