// 内置 cat 生态库一致性守卫。
//
// 随包的 cat 库（assets/qjs/catlib/，QjsPluginManager.ensureBundledCatLib
// 的 files 表）是 cat 格式 js 源的公共依赖：文件缺一个，依赖它的源就打不
// 开。本测试断言 assets 目录与 files 表同集（不多不少），只改一处就会
// 被抓住。
//
// 注意：集成时 pubspec.yaml 须加 `- path: assets/qjs/catlib/`（目录资产，
// 与 assets/qjs/drpy2/ 同款），否则 rootBundle 读不到这些文件。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // asset 文件名（与 QjsPluginManager.ensureBundledCatLib 的 files 表
  // 保持同序同集）。
  const files = <String>[
    'cat.js',
    'cheerio.min.js',
    'crypto-js.js',
    'gbk.js',
    'http.js',
    'similarity.js',
    'spider.js',
    'jquery.min.js',
    'pako.min.js',
    'node-rsa.js',
    'net.js',
    'utils.js',
    '模板.js',
    'drpy2.min.js',
    'jinja.js',
    'jsencrypt.js',
    'json5.js',
    'template.js',
  ];

  final repoRoot = _findRepoRoot();

  group('内置 cat 生态库 assets 同步', () {
    for (final name in files) {
      test('assets/qjs/catlib/$name 存在', () {
        expect(File('${repoRoot!}/assets/qjs/catlib/$name').existsSync(),
            isTrue,
            reason: 'assets/qjs/catlib/$name 不存在');
      });
    }

    test('assets/qjs/catlib/ 不多不少，恰好是 files 表这 18 个', () {
      final dir = Directory('${repoRoot!}/assets/qjs/catlib');
      final actual = dir
          .listSync()
          .whereType<File>()
          .map((f) => f.uri.pathSegments.last)
          .toSet();
      expect(actual, files.toSet(),
          reason: 'assets/qjs/catlib/ 与 ensureBundledCatLib 的 files 表不一致');
    });
  });
}

/// 从当前工作目录向上找 pubspec.yaml（flutter test 的 CWD 是包根，
/// 但为稳妥仍向上兜底）。
String? _findRepoRoot() {
  var dir = Directory.current;
  for (var i = 0; i < 6; i++) {
    if (File('${dir.path}/pubspec.yaml').existsSync() &&
        Directory('${dir.path}/assets/qjs/catlib').existsSync()) {
      return dir.path;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  return null;
}
