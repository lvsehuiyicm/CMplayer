import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/utils/app_root.dart';
import 'package:path_provider/path_provider.dart';

/// DR2 规则源存储（docs/plugin/DR2-OPT-DESIGN.md W10）。
///
/// dr2 规则源（`var rule = {...}` 形态，如「百忙无果[官]」）必须由 drpy2
/// 引擎装配——`init(ext)` 拉取规则文本 eval，不能像普通 js 源那样单独作
/// 主模块。因此 site 形态固定为：`api = 引擎标识（bundledEngineApi 哨兵，
/// worker 侧展开为内置适配包路径）+ ext = file://规则文件`。
///
/// 与 py/qjs/drpy3 三位置语义对齐：扫描本地源目录（Android = sdcard
/// spider/dr2/——导入路由 ImportGateActivity 按 `var rule` 特征落盘的目录；
/// 桌面 = appSupport 同构，PC-PLUGIN-DESIGN §4.7）。
class Dr2SourceStore {
  Dr2SourceStore._();

  /// **前缀勿改回 `drpy2_`**：DS 配置的在线 dr2 源 key 就是 `drpy2_<名>`
  /// （drpy2_百忙无果[官] 等），本地源同前缀会撞 key——_rebuildSites 按
  /// key 去重时本地源被 profile 在线版静默顶掉（真机实锤）。`dr2local_`
  /// 仍命中 site_picker dr2 家族 tag 的 `key.startsWith('dr2')`。
  static const localKeyPrefix = 'dr2local_';
  static const displayNameSuffix = '(dr2)';

  /// drpy2 引擎哨兵 api：QjsRunnerPool._spawn 展开为 ensureBundledDrpy2()
  /// 的本地适配包路径（离线可用，不依赖在线引擎站）。含 "drpy2" 便于
  /// site_picker 的 dr2 家族 tag 与日志辨识。**必须含 `.js`**：
  /// _rebuildSites 对 qjs-online 源的自愈过滤要求 api 含 .js（对齐在线
  /// drpy2 引擎 URL 形态），否则本地 dr2 源被静默滤掉（真机实锤）。
  static const bundledEngineApi = 'drpy2://bundled/drpy2.min.js';

  /// 本地源目录（Android = sdcard；桌面 = appSupport 同构，§4.7）
  static Future<String> localDirPath() async {
    if (Platform.isAndroid) return '/storage/emulated/0/cmplayer pro/spider/dr2';
    final support = await getApplicationSupportDirectory();
    return '${support.path}/sdcard/cmplayer pro/spider/dr2';
  }

  static Future<Directory> localDir() async => Directory(await localDirPath());

  /// 扫描本地 dr2 规则源目录（.js 文件）→ 站点条目列表。
  /// `_lib.` 前缀是依赖库（TVBox 惯例），不成源。
  static Future<List<T4Site>> scanLocalSites() async {
    try {
      // 旧默认目录 cmplayer 一并扫（同名新目录优先），存量源不丢
      final merged = <String, T4Site>{};
      for (final dirPath in AppRoot.withLegacy(await localDirPath())) {
        final dir = Directory(dirPath);
        if (!dir.existsSync()) continue;
        for (final site in dir
            .listSync()
            .whereType<File>()
            .where((f) =>
                f.path.toLowerCase().endsWith('.js') &&
                !f.uri.pathSegments.last.startsWith('_lib.'))
            .map(siteFromLocalFile)) {
          merged[site.key] = site;
        }
      }
      return merged.values.toList();
    } catch (_) {
      return [];
    }
  }

  /// 把规则文件包装成 dr2 站点条目。
  /// ext = file://绝对路径（引擎 init 的 is_file 分支 + 宿主 _http 的
  /// file:// 桥接读取）。文件名经 uri.pathSegments 提取（Windows 反斜杠
  /// 路径兼容，§4.7）。
  static T4Site siteFromLocalFile(File f) {
    final name = f.uri.pathSegments.last;
    final stem = name.endsWith('.js') ? name.substring(0, name.length - 3) : name;
    return T4Site(
      key: '$localKeyPrefix$stem',
      name: '$stem$displayNameSuffix',
      api: bundledEngineApi,
      ext: 'file://${f.path}',
      searchable: 1,
      quickSearch: 0,
      filterable: 1,
      sourceType: 'qjs-online',
      category: '影视',
    );
  }

  /// 本地 dr2 源站点 key 是否归本 store 管理（删除过滤用）。
  static bool isLocalKey(String key) => key.startsWith(localKeyPrefix);
}
