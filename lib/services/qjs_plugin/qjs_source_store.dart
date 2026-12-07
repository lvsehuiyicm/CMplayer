import 'dart:io';

import 'package:collection/collection.dart' show ListEquality;
import 'package:ds_player/models/t4/t4.dart';
import 'package:path_provider/path_provider.dart';

/// QJS 源存储（docs/plugin/QJS-PLUGIN-DESIGN.md §6.2）。
///
/// 与 py 的三位置语义对齐，但**无插件运行时缓存层**（执行在宿主进程内）：
/// 1. qjs-online：api 存原始脚本 URL；主文件与依赖模块由 worker isolate
///    首调时同步下载并缓存到 `<appSupport>/js_cache/<siteKey>/`（QjsWorkerConfig
///    cacheDir），UI 层无需预下载。
/// 2. qjs-local 真源：本地源目录 `<name>.js` 直接读（api = 文件绝对路径，
///    worker 原样加载）；依赖模块放同目录相对引用。目录 Android = sdcard
///    公共区、桌面 = appSupport 同构（PC-PLUGIN-DESIGN §4.7）。
class QjsSourceStore {
  QjsSourceStore._();
  static const localKeyPrefix = 'local_js_';
  static const displayNameSuffix = '(JS)';

  /// 本地源目录（Android = sdcard；桌面 = appSupport 同构，§4.7）
  static Future<String> localDirPath() async {
    if (Platform.isAndroid) return '/storage/emulated/0/cmplayer/spider/js';
    final support = await getApplicationSupportDirectory();
    return '${support.path}/sdcard/cmplayer/spider/js';
  }

  static Future<Directory> localDir() async => Directory(await localDirPath());

  static const _bytesEq = ListEquality<int>();

  /// 从任意位置导入 .js 单文件（单源接口卡 +，py importFromSaf 同款）：
  /// 拷入内置本地源目录，同名同内容幂等（不重复拷），其余同名覆盖；
  /// 返回（导入数，错误）。
  static Future<({int imported, List<String> errors})> importFromSaf(
    List<String> paths,
  ) async {
    var imported = 0;
    final errors = <String>[];
    final dir = await localDir();
    if (!dir.existsSync()) dir.createSync(recursive: true);
    for (final p in paths) {
      final name = p.split('/').last.split('\\').last;
      try {
        final src = File(p);
        if (!name.toLowerCase().endsWith('.js')) {
          errors.add('$name：不是 .js 文件');
          continue;
        }
        final dst = File('${dir.path}/$name');
        if (dst.existsSync() &&
            _bytesEq.equals(src.readAsBytesSync(), dst.readAsBytesSync())) {
          continue; // 同名同内容幂等
        }
        src.copySync(dst.path);
        imported++;
      } catch (e) {
        errors.add('$name：$e');
      }
    }
    return (imported: imported, errors: errors);
  }

  /// 扫描本地 JS 源（.js 文件）→ 站点条目列表。
  /// `_lib.` 前缀是依赖库（TVBox 惯例，spider_sources_test 同约定），不成源。
  static Future<List<T4Site>> scanLocalSites() async {
    try {
      final dir = await localDir();
      if (!dir.existsSync()) return [];
      return _scanDir(dir);
    } catch (_) {
      return [];
    }
  }

  /// 多目录扫描（文件夹导入的同步入口）：内置目录 + 导入文件夹列表；
  /// 各目录只扫顶层（与单目录行为一致）；同 stem 撞 key 时后扫的覆盖；
  /// 不存在的目录跳过。
  static List<T4Site> scanLocalSitesIn(List<String> dirPaths) {
    final merged = <String, T4Site>{};
    for (final dirPath in dirPaths) {
      try {
        final dir = Directory(dirPath);
        if (!dir.existsSync()) continue;
        for (final site in _scanDir(dir)) {
          merged[site.key] = site; // 后扫覆盖先扫
        }
      } catch (_) {
        // 单目录失败跳过，不拖垮整批
      }
    }
    return merged.values.toList();
  }

  /// 单目录顶层扫描（.js 文件，`_lib.` 前缀依赖库不成源）。
  static List<T4Site> _scanDir(Directory dir) => dir
      .listSync()
      .whereType<File>()
      .where((f) =>
          f.path.toLowerCase().endsWith('.js') &&
          !f.uri.pathSegments.last.startsWith('_lib.'))
      .map(siteFromLocalFile)
      .toList();

  /// 把本地源文件包装成 qjs-local 站点条目。
  /// api = 文件绝对路径（worker 原样读取，相对依赖走同目录）。
  /// 文件名经 uri.pathSegments 提取（Windows 反斜杠路径兼容，§4.7）
  static T4Site siteFromLocalFile(File f) {
    final name = f.uri.pathSegments.last;
    final stem = name.endsWith('.js') ? name.substring(0, name.length - 3) : name;
    return T4Site(
      key: '$localKeyPrefix$stem',
      // 名称带 (JS) 后缀：与线上源、py 源 (PY) 一眼区分
      name: '$stem$displayNameSuffix',
      api: f.path,
      searchable: 1,
      quickSearch: 0,
      filterable: 1,
      sourceType: 'qjs-local',
      category: '影视',
    );
  }

  /// 本地源站点 key 是否归本 store 管理（删除过滤用）。
  static bool isLocalKey(String key) => key.startsWith(localKeyPrefix);
}
