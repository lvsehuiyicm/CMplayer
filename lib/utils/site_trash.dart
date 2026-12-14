import 'dart:convert' show jsonEncode, jsonDecode;
import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/storage.dart';
import 'package:flutter/foundation.dart' show debugPrint;

/// 源回收站（SOURCE-CHECK-DESIGN §3.3，D8 删除统一软删）。
///
/// **文件即唯一事实源**：回收站列表 = 目录扫描，不落 Hive（防双源漂移）。
/// 每次删除写 `<safeKey>_<ts>.json`（原子写：临时文件 + rename，任意时刻
/// 崩溃文件要么旧版要么新版），30 天内可恢复 / 彻底删除 / 清空；启动时
/// 静默清理超期文件。
///
/// **本地源真源文件不移动**（保留 spider/hipy|js|dr3|dr2 原位）——移动会
/// 产生同目录双份与恢复路径分支，收益为负；恢复时校验文件仍在（缺失 →
/// 仅恢复配置并标「文件已缺失」）。彻底删除本地源时连真源文件一并删
/// （UI 层二次确认列出路径）。
///
/// sdcard 权限缺失时降级 `<appSupport>/trash`（UI 不区分）。
abstract final class SiteTrash {
  static const retention = Duration(days: 30);

  /// 当前 trash 目录：sdcard（用户可见域）→ appSupport 回落
  static Future<Directory> dir() async {
    if (Platform.isAndroid && await StoragePermission.has()) {
      return Directory('/sdcard/cmplayer pro/trash');
    }
    return _fallbackDir();
  }

  /// appSupport 回落；appSupportDirPath 未初始化（单测直入 SiteController，
  /// main 启动链未跑）时回落系统临时目录——trash 属可再生日志型数据，
  /// 静默降级不炸启动链
  static Directory _fallbackDir() {
    try {
      return Directory('$appSupportDirPath/trash');
    } catch (_) {
      return Directory(
          '${Directory.systemTemp.path}/cmplayer_trash_fallback');
    }
  }

  /// 回收站条目（列表页模型）
  static Future<List<TrashEntry>> list() async {
    final d = await dir();
    if (!d.existsSync()) return const [];
    final entries = <TrashEntry>[];
    for (final f in d.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      try {
        final json =
            JsonUtils.parse(f.readAsStringSync()) ?? jsonDecode(f.readAsStringSync());
        if (json is! Map || json['site'] is! Map) continue;
        final site = T4Site.fromDbMap(Map<String, dynamic>.from(json['site']));
        final meta = json['meta'];
        entries.add(TrashEntry(
          file: f,
          site: site,
          deletedAt: meta is Map
              ? (meta['deletedAt'] as num?)?.toInt() ?? 0
              : 0,
          verdict: meta is Map ? meta['verdict']?.toString() ?? '' : '',
          from: meta is Map ? meta['from']?.toString() ?? '' : '',
        ));
      } catch (e) {
        debugPrint('[site_trash] skip broken file ${f.path}: $e');
      }
    }
    entries.sort((a, b) => b.deletedAt.compareTo(a.deletedAt)); // 新删在前
    return entries;
  }

  /// 回收站条目数（源管理页「回收站 N」入口徽标；目录不在/不可读 = 0）
  static Future<int> count() async {
    final d = await dir();
    if (!d.existsSync()) return 0;
    try {
      return d
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .length;
    } catch (_) {
      return 0;
    }
  }

  /// 回收站内全部条目的 safeKey 集（收录链×回收站互斥 R1-B 的名单源：
  /// **目录即名单**，恢复/彻底删即出站、自动放行收录）。文件名 =
  /// `<safeKey>_<ts>.json`，按尾段 `_数字.json` 剥回 safeKey——不用裸前缀
  /// 匹配（safeKey `foo` 会误命中 `foo_bar_<ts>.json`）。原子写的 .tmp
  /// 瞬态文件不匹配 .json 结尾，天然排除。
  static Future<Set<String>> trashedSafeKeys() async {
    final d = await dir();
    if (!d.existsSync()) return const {};
    final keys = <String>{};
    final re = RegExp(r'^(.+)_(\d+)\.json$');
    try {
      for (final f in d.listSync().whereType<File>()) {
        final m = re.firstMatch(f.uri.pathSegments.last);
        if (m != null) keys.add(m.group(1)!);
      }
    } catch (_) {}
    return keys;
  }

  /// 该 key 是否在回收站（收录链入库前的唯一互斥判据；单次 sync 请用
  /// [trashedSafeKeys] 取一次集合并查内存，勿逐条落盘扫描）
  static Future<bool> isKeyInTrash(String key) async =>
      (await trashedSafeKeys()).contains(siteCheckSafeKeyOf(key));

  /// 软删单源（trashSites 的单条原语）：写 JSON → 从 site box 移除由
  /// SiteController.trashSites 统一编排（合并落盘）
  static Future<File> writeEntry(
    T4Site site, {
    required String from,
    String verdict = '',
  }) async {
    final d = await dir();
    if (!d.existsSync()) d.createSync(recursive: true);
    final ts = DateTime.now().millisecondsSinceEpoch;
    final name =
        '${siteCheckSafeKeyOf(site.key)}_$ts.json';
    final target = File('${d.path}/$name');
    final payload = jsonEncode({
      'site': site.toDbMap(),
      'meta': {
        'deletedAt': ts,
        'verdict': verdict,
        'from': from,
      },
    });
    // 原子写：临时文件 + rename（同目录，rename 原子）
    File('${target.path}.tmp')
      ..writeAsStringSync(payload, flush: true)
      ..renameSync(target.path);
    return target;
  }

  /// 恢复：读 JSON → 回灌 [onRestore]（SiteController 注入 addSite——本层
  /// 是 utils 不依赖 controller）。返回 null=成功；非 null 为 toast 文案
  ///（key 已存在 / 文件损坏）。本地源真源文件缺失时仍恢复配置，
  /// [onRestore] 后由调用方按返回的 missingFile 提示。
  static Future<({String? error, String? missingFile})> restore(
    File entryFile,
    {required bool Function(String key) existsKey,
    required void Function(T4Site site) onRestore}
  ) async {
    Map<String, dynamic>? json;
    try {
      final raw = entryFile.readAsStringSync();
      final parsed = JsonUtils.parse(raw) ?? jsonDecode(raw);
      if (parsed is Map && parsed['site'] is Map) {
        json = Map<String, dynamic>.from(parsed);
      }
    } catch (_) {}
    if (json == null) return (error: '回收站条目已损坏', missingFile: null);
    final site =
        T4Site.fromDbMap(Map<String, dynamic>.from(json['site'] as Map));
    if (existsKey(site.key)) {
      return (error: '该源已存在（在线接口源刷新后会重新收录）', missingFile: null);
    }
    // fromProfile 指向的 profile 已不存在 → 转手动源（key 不变；现网
    // fromProfile 基本恒空，此为防御分支）
    final fp = site.fromProfile;
    if (fp != null && fp.isNotEmpty) {
      final profileAlive =
          (GStorage.site.get('profiles') as List? ?? const []).any((p) =>
              p is Map && (p['id']?.toString() == fp || p['url']?.toString() == fp));
      if (!profileAlive) site.fromProfile = null;
    }
    onRestore(site);
    String? missing;
    final src = sourceFileOf(site);
    if (src != null && !File(src).existsSync()) missing = src;
    entryFile.deleteSync(); // 恢复即出站
    return (error: null, missingFile: missing);
  }

  /// 彻底删除单条（本地源连真源文件一并删——UI 层已二次确认）。
  /// [removed] = 实际删除的文件路径表；[fileFailed] = 删除失败的源文件
  /// 路径（null = 无文件语义或删除成功）——失败不阻塞 trash 条目删除
  /// （R3：UI 按 fileFailed 分文案，不再恒报「已彻底删除」）。
  static Future<({List<String> removed, String? fileFailed})> purge(
      File entryFile) async {
    String? fileFailed;
    final removed = <String>[];
    try {
      final raw = entryFile.readAsStringSync();
      final parsed = JsonUtils.parse(raw) ?? jsonDecode(raw);
      if (parsed is Map && parsed['site'] is Map) {
        final site = T4Site.fromDbMap(
            Map<String, dynamic>.from(parsed['site'] as Map));
        final src = sourceFileOf(site);
        if (src != null) {
          final f = File(src);
          try {
            if (f.existsSync()) {
              f.deleteSync();
              removed.add(src);
            }
          } catch (e) {
            debugPrint('[site_trash] source file delete failed: $e');
            fileFailed = src;
          }
        }
      }
    } catch (_) {}
    if (entryFile.existsSync()) {
      entryFile.deleteSync();
      removed.add(entryFile.path);
    }
    return (removed: removed, fileFailed: fileFailed);
  }

  /// 清空：删除全部条目（**不碰真源文件**——清空语义 = 放弃恢复凭证，
  /// 与单条「彻底删除」不同，批量删真源文件风险过大）
  static Future<int> empty() async {
    final d = await dir();
    if (!d.existsSync()) return 0;
    var n = 0;
    for (final f in d.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      try {
        f.deleteSync();
        n++;
      } catch (_) {}
    }
    return n;
  }

  /// 条目是否为本地源条目（R2 超期清理豁免的判定；utils 层不依赖
  /// controller，前缀清单自持——与五个 store 的 localKeyPrefix 对齐）：
  /// key 前缀（local_py_/local_js_/local_drpy3_/local_web_/dr2local_）
  /// 或 sourceType 带 `-local` 后缀。
  static bool _isLocalSiteEntry(Map? parsed) {
    final site = parsed is Map ? parsed['site'] : null;
    if (site is! Map) return false;
    const prefixes = [
      'local_py_',
      'local_js_',
      'local_drpy3_',
      'local_web_',
      'dr2local_',
    ];
    final key = site['key']?.toString() ?? '';
    if (prefixes.any(key.startsWith)) return true;
    final st = site['sourceType']?.toString() ?? '';
    return st.endsWith('-local');
  }

  /// 启动清理：静默删除超期条目（deletedAt 超 30 天），返回清理数。
  /// 本地源条目豁免（R2 裁决：条目是收录链回灌屏蔽的唯一凭证，清理 =
  /// 30 天后复活；且不自动删用户文件）；在线/手动源条目照旧清理。
  static Future<int> cleanupExpired() async {
    final d = await dir();
    if (!d.existsSync()) return 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    var n = 0;
    for (final f in d.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      try {
        final parsed =
            JsonUtils.parse(f.readAsStringSync()) ?? jsonDecode(f.readAsStringSync());
        if (_isLocalSiteEntry(parsed is Map ? parsed : null)) continue;
        final meta = parsed is Map ? parsed['meta'] : null;
        final at = meta is Map ? (meta['deletedAt'] as num?)?.toInt() ?? 0 : 0;
        if (at > 0 && now - at > retention.inMilliseconds) {
          f.deleteSync();
          n++;
        }
      } catch (_) {
        // 损坏文件无法判龄：保守保留（用户手动清空处理）
      }
    }
    if (n > 0) debugPrint('[site_trash] cleaned $n expired entries');
    return n;
  }

  /// 本地源真源文件路径（null = 非本地源 / 无法判定）：
  /// - qjs-local / drpy3-local：api = 裸绝对路径
  /// - dr2local：ext = `file://`绝对路径（api 是引擎哨兵）
  /// - py-local：api = 文件绝对路径（2.1.21 起；旧记录 api 为空时按
  ///   key 规则推 spider/hipy/`<stem>`.py）
  static String? sourceFileOf(T4Site s) {
    if (s.key.startsWith('dr2local_')) {
      return s.ext.startsWith('file://') ? s.ext.substring(7) : null;
    }
    if (s.api.startsWith('/')) return s.api;
    if (s.api.startsWith('file://')) return s.api.substring(7);
    if (s.key.startsWith(PySourceStore.localKeyPrefix)) {
      final stem = s.key.substring(PySourceStore.localKeyPrefix.length);
      return '${PySourceStore.localDirPath}/$stem.py';
    }
    return null;
  }
}

/// 回收站条目（列表页）
class TrashEntry {
  final File file;
  final T4Site site;
  final int deletedAt;
  final String verdict; // 删除时检测结论（healthy/partial/dead/…，可空）
  final String from; // manual|profile|check（删除来源）

  const TrashEntry({
    required this.file,
    required this.site,
    required this.deletedAt,
    this.verdict = '',
    this.from = '',
  });

  /// 真源文件是否存在（本地源恢复前校验；非本地源恒 true）
  bool get sourceFileExists {
    final p = SiteTrash.sourceFileOf(site);
    return p == null || File(p).existsSync();
  }

  /// 真源文件路径（非本地源 null）
  String? get sourceFile => SiteTrash.sourceFileOf(site);
}

/// trash 文件名 / UiActions id 安全化（§3.3 白名单）唯一实现：
/// [A-Za-z0-9_\-\u4e00-\u9fa5] 之外的字符全部替换为 _。
/// 放 utils 层（site_checker 等 services 单点转发引用），防双源漂移。
String siteCheckSafeKeyOf(String key) =>
    key.replaceAll(RegExp(r'[^A-Za-z0-9_\-\u4e00-\u9fa5]'), '_');
