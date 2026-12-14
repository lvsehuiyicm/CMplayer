import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/utils/app_root.dart';
import 'package:ds_player/utils/recursive_list.dart';
import 'package:path_provider/path_provider.dart';

/// drpy3 源存储（对齐 QjsSourceStore 语义）。
///
/// drpy3-local 真源：本地源目录 `<name>.js` 直接读（api = 文件绝对路径，
/// Drpy3SpiderClient 首调时装载）；无相对 import 的源可直接跑，带相对
/// import 的源须发布端预打包（esbuild 内联）后才成源（drpy3 仓库
/// hosts/fjs/APK接入指南.md §5.3）。目录 Android = sdcard spider/dr3/
/// （由 spider/drpy3 更名，docs/ui/IMPORT-AUTO-ROUTE-DESIGN.md §二，
/// 2026-09-14 用户拍板；旧目录不再扫描，存量用户自行迁移）、桌面 =
/// appSupport 同构（PC-PLUGIN-DESIGN §4.7）。
class Drpy3SourceStore {
  Drpy3SourceStore._();
  static const localKeyPrefix = 'local_drpy3_';

  /// 2026-09-19 todo4#8：(D3) → (DR3)，与 (DR2)/(PY)/(JS) 后缀族对仗；
  /// 存量条目由 syncDrpy3LocalSources 按文件名规则刷新自动迁移
  static const displayNameSuffix = '(DR3)';

  /// 本地源目录（Android = sdcard；桌面 = appSupport 同构，§4.7）
  static Future<String> localDirPath() async {
    if (Platform.isAndroid) return '/storage/emulated/0/cmplayer pro/spider/dr3';
    final support = await getApplicationSupportDirectory();
    return '${support.path}/sdcard/cmplayer pro/spider/dr3';
  }

  static Future<Directory> localDir() async => Directory(await localDirPath());

  /// 扫描本地 drpy3 源（.js 文件）→ 站点条目列表。
  /// 递归最多 3 层目录（2026-09-19 todo4#16，与 py 深扫同语义）。
  /// `_lib.` 前缀是依赖库（TVBox 惯例），不成源；drpy2 老源特征过滤
  /// （fjs 档 A 无同步 HTTP 原语，load2x 兼容层跑不了——指南 §5.3/红线 6，
  /// 不要等运行时报错）。
  static Future<List<T4Site>> scanLocalSites() async {
    try {
      // 旧默认目录 cmplayer 一并扫（同名新目录优先），存量源不丢
      final merged = <String, T4Site>{};
      for (final dirPath in AppRoot.withLegacy(await localDirPath())) {
        final dir = Directory(dirPath);
        if (!dir.existsSync()) continue;
        for (final site in listFilesDeep(dir, maxDepth: 2)
            .where((f) =>
                f.path.toLowerCase().endsWith('.js') &&
                !f.uri.pathSegments.last.startsWith('_lib.'))
            .where((f) => !_isDrpy2(f.readAsStringSync()))
            .map(siteFromLocalFile)) {
          merged[site.key] = site;
        }
      }
      return merged.values.toList();
    } catch (_) {
      return [];
    }
  }

  /// drpy2 老源特征（指南 §5.3 判别表）：`var rule =` 声明式老引擎 或
  /// `lang:'dr2'` 显式标注
  static bool _isDrpy2(String code) =>
      code.contains('var rule =') || code.contains("lang:'dr2'") ||
      code.contains('lang: \'dr2\'') || code.contains('lang:"dr2"');

  /// 把文件包装成 drpy3-local 站点条目。
  /// api = 文件绝对路径（Drpy3SpiderClient 原样读取装载）。文件名经
  /// uri.pathSegments 提取（Windows 反斜杠路径兼容，§4.7）。
  static T4Site siteFromLocalFile(File f) {
    final name = f.uri.pathSegments.last;
    final stem =
        name.endsWith('.js') ? name.substring(0, name.length - 3) : name;
    return T4Site(
      key: '$localKeyPrefix$stem',
      // 名称带 (DR3) 后缀：与线上源、py (PY) / qjs (JS) / dr2 (DR2) 源一眼区分
      name: '$stem$displayNameSuffix',
      api: f.path,
      searchable: 1,
      quickSearch: 0,
      filterable: 1,
      sourceType: 'drpy3-local',
      category: '影视',
    );
  }

  /// 本地源站点 key 是否归本 store 管理（删除过滤用）。
  static bool isLocalKey(String key) => key.startsWith(localKeyPrefix);
}
