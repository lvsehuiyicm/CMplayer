import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/utils/app_root.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/recursive_list.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';

/// Web 源存储（docs/web/WEB-SOURCE-DESIGN.md §3.2，范式=Drpy3SourceStore）。
///
/// 本地源目录：`/sdcard/cmplayer pro/spider/html/`（桌面 = appSupport 同构）。
/// 两种形态各注册一源：
/// - 单文件源 `<名>.html`：api = 文件绝对路径
/// - 目录包源 `<名>/index.html`：api = **目录绝对路径**（WebPane 加载时补
///   `/index.html`；css/js/img 相对资源靠网关同源直解）
///
/// key 前缀 `local_web_`（对齐 `local_drpy3_*` 惯例）；文件删除 → 源自动移除
/// （pruneMissingLocalSites 软删回收站语义，site_service.syncWebLocalSources）。
class WebSourceStore {
  WebSourceStore._();
  static const localKeyPrefix = 'local_web_';

  /// 名称后缀：与 (DR3)/(DR2)/(PY)/(JS) 后缀族对仗
  static const displayNameSuffix = '(WEB)';

  /// 本地源目录（Android = sdcard；桌面 = appSupport 同构，PC-paths 口径）
  static Future<String> localDirPath() async {
    if (Platform.isAndroid) {
      return '/storage/emulated/0/cmplayer pro/spider/html';
    }
    final support = await getApplicationSupportDirectory();
    return '${support.path}/sdcard/cmplayer pro/spider/html';
  }

  static Future<Directory> localDir() async => Directory(await localDirPath());

  /// 确保本地源目录存在（py ensureLocalDir 同款语义）：app 身份 mkdir
  /// recursive——adb/root 通道预建的目录在部分 FUSE 实现（雷电 Android 9
  /// 实锤）对 app 呈现 other 无 r 位 → listSync errno 13，app 自建目录
  /// 天然可读。已存在时 no-op（真机上 adb push 目录可读，不受影响）
  static Future<void> ensureLocalDir() async {
    try {
      final d = await localDir();
      if (!d.existsSync()) {
        d.createSync(recursive: true);
        debugPrint('[web_local] ensure dir created: ${d.path}');
      }
    } catch (e) {
      debugPrint('[web_local] ensure dir failed: $e');
    }
  }

  /// 扫描本地 Web 源 → 站点条目列表。
  /// 目录包（`<名>/index.html`，市场 zip 解包形态）取根目录下第一层子目录；
  /// 单文件 html 递归扫至多 2 层（与 py/dr3 深扫同语义）。已注册包内的
  /// html 不重复成源（子页面不是源入口）。
  static Future<List<T4Site>> scanLocalSites() async {
    // 旧默认目录 cmplayer 一并扫（同名新目录优先），存量源不丢
    final merged = <String, T4Site>{};
    for (final dirPath in AppRoot.withLegacy(await localDirPath())) {
      for (final site in scanDirectory(Directory(dirPath))) {
        merged[site.key] = site;
      }
    }
    return merged.values.toList();
  }

  /// 扫描主体（目录参数化：单测喂临时目录 fixture 直入）
  static List<T4Site> scanDirectory(Directory dir) {
    try {
      if (!dir.existsSync()) {
        debugPrint('[web_local] scan: dir not exists ${dir.path}');
        return [];
      }
      final sites = <T4Site>[];
      final pkgRoots = <String>{};
      final rootEntries = dir.listSync(followLinks: false);
      debugPrint('[web_local] scan: ${dir.path} entries=${rootEntries.length}');
      for (final e in rootEntries) {
        if (e is Directory) {
          final idx = File('${e.path}/index.html');
          if (idx.existsSync()) {
            pkgRoots.add(_normPath(e.path));
            sites.add(siteFromLocalDir(e.path));
          }
        } else if (e is File &&
            e.path.toLowerCase().endsWith('.web.json')) {
          // 页面增强器清单（§十六）：一个 json = 一个注入型源（api 指向
          // 第三方站 + ext 挂增强脚本）——无自有 html 的 Web 源分发形态
          final s = siteFromWebManifest(e);
          if (s != null) sites.add(s);
        }
      }
      for (final f in listFilesDeep(dir, maxDepth: 2)) {
        final lower = f.path.toLowerCase();
        if (!lower.endsWith('.html') && !lower.endsWith('.htm')) continue;
        final name = f.uri.pathSegments.last.toLowerCase();
        if (name == 'index.html') continue; // 单独的 index.html 不成源
        if (pkgRoots.any((p) => _normPath(f.path).startsWith('$p/'))) {
          continue; // 目录包内的子页面不重复成源
        }
        sites.add(siteFromLocalFile(f));
      }
      debugPrint('[web_local] scan done: sites=${sites.length}');
      return sites;
    } catch (e) {
      debugPrint('[web_local] scan exception: $e');
      return [];
    }
  }

  /// `*.web.json` 清单 → 注入型源条目。schema：{"name", "api", "ext"}，
  /// api 必填（web:// 或 http(s)），ext 选填（增强脚本路径/URL）；ext 为空
  /// 且同目录存在 `<同名>.js` 时自动挂（分发零路径耦合——两文件落
  /// spider/html/ 即成对生效）。解析失败静默跳过（坏清单不阻塞扫描）
  static T4Site? siteFromWebManifest(File f) {
    try {
      final raw = JsonUtils.parseMap(f.readAsStringSync());
      if (raw == null) {
        debugPrint('[web_local] bad manifest (not json): ${f.path}');
        return null;
      }
      final api = raw['api']?.toString() ?? '';
      if (api.isEmpty) {
        debugPrint('[web_local] manifest missing api: ${f.path}');
        return null;
      }
      // <名>.web.json → <名>：先剥 .json 再剥 .web（显式两步，勿复用
      // _stemOf——它只认 html/htm 后缀）
      var stem = f.uri.pathSegments.last;
      if (stem.toLowerCase().endsWith('.json')) {
        stem = stem.substring(0, stem.length - 5);
      }
      if (stem.toLowerCase().endsWith('.web')) {
        stem = stem.substring(0, stem.length - 4);
      }
      // ext 解析：显式值 > 同名 .js 约定
      var ext = raw['ext']?.toString() ?? '';
      if (ext.isEmpty) {
        final sibling = File('${f.parent.path}/$stem.js');
        if (sibling.existsSync()) ext = 'file://${sibling.path}';
      }
      final name = raw['name']?.toString().isNotEmpty == true
          ? raw['name'].toString()
          : stem;
      return T4Site(
        key: '$localKeyPrefix$stem',
        name: name,
        api: api,
        ext: ext,
        searchable: 0,
        quickSearch: 0,
        filterable: 0,
        sourceType: 'web',
        category: '影视',
      );
    } catch (e) {
      debugPrint('[web_local] manifest parse failed: $e');
      return null;
    }
  }

  /// 路径归一（分隔符统一 /，嵌套包含判断与 Windows 反斜杠路径兼容）
  static String _normPath(String p) => p.replaceAll('\\', '/');

  /// 单 html 文件 → 站点条目。api = 文件绝对路径（WebPane 经 gatewayUrlOf
  /// 网关加载，相对资源同源直解）。文件名经 uri.pathSegments 提取
  /// （Windows 反斜杠路径兼容，drpy3 同款）。
  static T4Site siteFromLocalFile(File f) {
    final name = f.uri.pathSegments.last;
    return T4Site(
      key: '$localKeyPrefix${_stemOf(name)}',
      name: '${_stemOf(name)}$displayNameSuffix',
      api: f.path,
      searchable: 1,
      quickSearch: 0,
      filterable: 1,
      sourceType: 'web',
      category: '影视',
    );
  }

  /// 目录包 → 站点条目。api = 目录绝对路径（WebPane 加载时补 /index.html，
  /// 设计 §3.2「目录形态自动补 /index.html」）。目录名经路径段解码提取
  /// （中文包名往返一致）。
  static T4Site siteFromLocalDir(String dirPath) {
    final segs = _normPath(dirPath)
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList();
    final stem = segs.isEmpty ? 'web' : Uri.decodeComponent(segs.last);
    return T4Site(
      key: '$localKeyPrefix$stem',
      name: '$stem$displayNameSuffix',
      api: dirPath,
      searchable: 1,
      quickSearch: 0,
      filterable: 1,
      sourceType: 'web',
      category: '影视',
    );
  }

  /// `<名>.html` / `<名>.htm` → `<名>`；无后缀原样
  static String _stemOf(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.html')) {
      return fileName.substring(0, fileName.length - 5);
    }
    if (lower.endsWith('.htm')) {
      return fileName.substring(0, fileName.length - 4);
    }
    return fileName;
  }

  /// 本地源站点 key 是否归本 store 管理（删除过滤用）
  static bool isLocalKey(String key) => key.startsWith(localKeyPrefix);
}
