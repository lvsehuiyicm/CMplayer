import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:collection/collection.dart';
import 'package:ds_player/common/constants.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/utils/app_root.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;

/// 用户级备份（L2）：zip 全量快照（BACKUP-RESTORE-DESIGN §5）。
///
/// 格式：根 manifest.json（sections 全量内容，人类可读）+ `files/{plugins,
/// services}/<名>/`（import 类插件与服务本体，按需携带）；排除 *.log/*.tmp/
/// __pycache__//cache/，node_modules 保留。落位 /sdcard/cmplayer pro/backup/
///（存储权限缺失回落 `<appSupport>/backup/`），滚动保留最近 5 份（只删
/// cmplayer_backup_*.zip（旧前缀 dsplayer_backup_*.zip 也认）；恢复前快照 pre_restore_ 前缀不参与滚动）。
/// 写法与 L1 同款：tmp + rename 原子。
abstract final class BackupService {
  static const schema = 1;
  static const keepCount = 5;

  /// 带本体单份体积上限：自动快照超限降级仅数据（手动「立即备份」恒按勾选）
  static const maxWithFilesBytes = 200 * 1024 * 1024;

  static const _zipPrefix = 'cmplayer_backup_';

  /// 旧前缀（2026-12-03 改名：新备份用 cmplayer_backup_；恢复列表与滚动清理
  /// 同时认旧前缀，旧备份照样能恢复、照样滚动清理）
  static const _legacyZipPrefix = 'dsplayer_backup_';
  static const _preRestorePrefix = 'pre_restore_backup_';

  // ===== section 表（id 即 manifest key，顺序即展示/恢复依赖序）=====
  static const sectionDefs = <BackupSectionDef>[
    BackupSectionDef('settings', '外观与设置', 'setting'),
    BackupSectionDef('sites', '接口配置', 'site'),
    BackupSectionDef('player', '播放偏好', 'video'),
    BackupSectionDef('favorites', '收藏', 'favorite'),
    BackupSectionDef('history', '观看历史', 'history'),
    BackupSectionDef('search', '搜索历史', 'historyWord'),
    // A3：Web 源 ds.store/fm.cache 页面侧数据（WEB-SOURCE-DESIGN「自动进
    // 备份恢复体系」承诺兑现，box 直连零改造）
    BackupSectionDef('webStore', 'Web 源数据', 'webStore'),
    BackupSectionDef('pluginFiles', '插件与服务本体', null),
  ];

  static BackupSectionDef? sectionDefOf(String id) =>
      sectionDefs.firstWhereOrNull((d) => d.id == id);

  // ===== 落位 =====

  /// 备份根目录：sdcard/cmplayer pro/backup（权限缺失回落 appSupport/backup）。
  /// install -r 清运行时授权 → 回落分支是常态路径，不是异常。
  /// sdcard 公共区仅 Android 语义——PC 的 PyPluginManager.hasStoragePermission
  /// 恒 true（引擎门语义，PC-PY-EXEC-DESIGN §5.3-4），不能当 sdcard 存在依据。
  ///
  /// open 版与 1.0 共用 `sdcard/cmplayer pro/backup`（schema=1，版本无关）。
  static Future<Directory> backupRoot() async {
    if (Platform.isAndroid && await PyPluginManager.hasStoragePermission()) {
      try {
        return Directory('/storage/emulated/0/cmplayer pro/backup')
          ..createSync(recursive: true);
      } catch (_) {
        // sdcard 只读等异常 → 回落
      }
    }
    return Directory('${_appSupportPath()}/backup')
      ..createSync(recursive: true);
  }

  static String _appSupportPath() => p.dirname(GStorage.hiveDir);

  // ===== 导出 =====

  /// 打包一份快照。[sectionIds] 数据类勾选；[includeFiles] 携带插件/服务
  /// 本体；[tag] 进 manifest（auto/manual/pre_restore）。返回 zip 文件，
  /// null = 失败（原因已 debugPrint）。
  ///
  /// 结构：主 isolate 只做 Hive 读与目录收集（box 不可跨 isolate），zip 压缩
  /// 整体迁 [Isolate.run]（真机实测 92.8MB 本体主线程压 13s+ 冻结 UI，debug
  /// JIT 更甚）；失败清理 .tmp（rename 前失败不留半截文件）。
  static Future<File?> export({
    required Set<String> sectionIds,
    bool includeFiles = false,
    String tag = 'manual',
  }) async {
    File? target;
    try {
      final root = await backupRoot();
      final now = DateTime.now();
      final prefix = tag == 'pre_restore' ? _preRestorePrefix : _zipPrefix;
      target = File(p.join(root.path, '$prefix${_tsName(now)}.zip'));
      final tmp = File('${target.path}.tmp');

      // 1) 主 isolate：sections（Hive toMap）+ 本体清单与文件路径收集
      final sections = <String, dynamic>{};
      for (final def in sectionDefs) {
        if (def.boxName == null) continue; // pluginFiles 单独构建
        if (!sectionIds.contains(def.id)) continue;
        final entries = Hive.box(def.boxName!).toMap();
        sections[def.id] = {'box': def.boxName, 'entries': entries};
      }
      final items = <Map<String, dynamic>>[];
      final filePairs = <(String, String)>[]; // (绝对路径, zip 条目名)
      if (includeFiles) {
        // 扫描 + 收集一趟（isolate 内执行；万级文件的递归遍历 + 逐文件
        // statSync 在主 isolate 是秒级冻结——2026-10-16 性能修订）
        final pluginsRoot = '${_appSupportPath()}/plugins';
        final serverRoot = await serverRootPath();
        final scanned = await Isolate.run(
            () => _scanAndCollectSync(pluginsRoot, serverRoot));
        for (final e in scanned.rows) {
          items.add({
            'name': e.name,
            'kind': e.kind,
            'version': e.version,
            'files': e.fileCount,
            'bytes': e.totalBytes,
          });
        }
        filePairs.addAll(scanned.pairs);
      }
      sections['pluginFiles'] = {
        'items': items,
        'optional': false,
        'omitted': !includeFiles,
      };

      final manifest = {
        'schema': schema,
        'app': 'CMplayer',
        'appVersion': Constants.appVersion,
        'platform': Platform.operatingSystem,
        'createdAt': now.toIso8601String(),
        'tag': tag,
        'sections': sections,
      };
      final manifestBytes = utf8.encode(JsonUtils.encode(manifest));

      // 2) 后台 isolate：压缩与写盘（只碰文件路径，不碰 Hive）
      final tmpPath = tmp.path;
      await Isolate.run(
          () => _writeZipArchive(tmpPath, manifestBytes, filePairs));

      // 3) 原子落位 + 成功后置
      await tmp.rename(target.path);
      GStorage.setting.put(SettingBoxKey.backupLastAt, now.toIso8601String());
      if (includeFiles) {
        GStorage.setting.put(
            SettingBoxKey.backupFilesFingerprint, await filesFingerprint());
      }
      if (tag != 'pre_restore') {
        await pruneSnapshots(root);
      }
      Audit.log('backup.export',
          target: p.basename(target.path),
          after: {'sections': '${sectionIds.length}', 'files': '$includeFiles'});
      return target;
    } catch (e, s) {
      // rename 前失败清 .tmp，防残留累积（成功路径 tmp 已 rename 走）
      try {
        final tmp = File('${target!.path}.tmp');
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      debugPrint('[backup] export failed: $e\n$s');
      Audit.log('backup.export', target: tag, ok: false);
      return null;
    }
  }

  /// zip 写盘（[Isolate.run] 内执行；参数全部可跨 isolate 发送）。
  /// 顺序：manifest 在前，files/ 树随后——解包侧只认根 manifest。
  static void _writeZipArchive(
      String tmpPath, List<int> manifestBytes, List<(String, String)> files) {
    final encoder = ZipFileEncoder()..create(tmpPath);
    try {
      encoder.addArchiveFile(
          ArchiveFile('manifest.json', manifestBytes.length, manifestBytes));
      for (final (src, entry) in files) {
        encoder.addFileSync(File(src), entry);
      }
    } finally {
      encoder.closeSync();
    }
  }

  /// 收集目录树为 (绝对路径, zip 条目名) 对（isolate 内执行，见
  /// [_scanAndCollectSync]）；排除清单与打包时同款：*.log / *.tmp /
  /// __pycache__/ / cache/
  static void _collectTreeAt(
      String dirPath, String prefix, List<(String, String)> out) {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return;
    for (final e in dir.listSync(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      final rel = p.posix.fromUri(p.toUri(p.relative(e.path, from: dir.path)));
      if (_excludedRel(rel)) continue;
      out.add((e.path, '$prefix/$rel'));
    }
  }

  // ===== 自动快照（§5.3）=====

  /// 每日首次启动后调用（main 30s 延迟）：开关开且当日未拍 → 拍；
  /// 指纹无变化只拍数据；本体超 200MB 降级仅数据。日期键在导出成功后才
  /// 落——失败（磁盘满等）当天会随下次启动重试，不会静默跳过一整天。
  static Future<bool> maybeAutoSnapshot() async {
    try {
      if (GStorage.setting.get(SettingBoxKey.backupAutoEnabled) == false) {
        return false;
      }
      final today = _dayKey(DateTime.now());
      if (GStorage.setting.get(SettingBoxKey.backupLastAutoDate) == today) {
        return false;
      }
      final fp = await filesFingerprint();
      final lastFp = GStorage.setting
          .get(SettingBoxKey.backupFilesFingerprint)
          ?.toString();
      var includeFiles = fp != lastFp;
      if (includeFiles) {
        final (_, bytes) = await filesStats();
        if (bytes > maxWithFilesBytes) includeFiles = false; // 降级仅数据
      }
      final ok = await export(
        sectionIds: {
          for (final d in sectionDefs)
            if (d.boxName != null) d.id,
        },
        includeFiles: includeFiles,
        tag: 'auto',
      ) != null;
      if (ok) {
        GStorage.setting.put(SettingBoxKey.backupLastAutoDate, today);
        debugPrint('[backup] auto snapshot done (withFiles=$includeFiles)');
      }
      return ok;
    } catch (e) {
      debugPrint('[backup] auto snapshot failed: $e');
      return false;
    }
  }

  // ===== 快照列表 =====

  static Future<List<BackupSnapshot>> listSnapshots() async {
    try {
      final root = await backupRoot();
      // 旧默认目录 cmplayer/backup 的存量快照一并列出（可恢复），
      // 新备份落新目录；滚动清理只清新目录，不碰旧目录
      final files = [
        for (final dirPath in AppRoot.withLegacy(root.path))
          if (Directory(dirPath).existsSync())
            ...Directory(dirPath).listSync().whereType<File>(),
      ]
          .where((f) =>
              p.basename(f.path).startsWith(_zipPrefix) ||
              p.basename(f.path).startsWith(_legacyZipPrefix) ||
              p.basename(f.path).startsWith(_preRestorePrefix))
          .toList()
        ..sort((a, b) =>
            p.basename(b.path).compareTo(p.basename(a.path))); // 名字=时间序
      return [
        for (final f in files) _snapshotOf(f),
      ];
    } catch (_) {
      return const [];
    }
  }

  static BackupSnapshot _snapshotOf(File f) {
    final meta = readManifest(f);
    final sections = meta?['sections'];
    return BackupSnapshot(
      file: f,
      createdAt:
          _parseTsName(p.basename(f.path)) ?? f.lastModifiedSync(),
      appVersion: meta?['appVersion']?.toString() ?? '',
      tag: meta?['tag']?.toString() ??
          (p.basename(f.path).startsWith(_preRestorePrefix)
              ? 'pre_restore'
              : 'manual'),
      withFiles: sections is Map &&
          sections['pluginFiles'] is Map &&
          (sections['pluginFiles'] as Map)['omitted'] != true,
      sectionCount: sections is Map ? sections.length : 0,
    );
  }

  /// 流式读 zip 根 manifest（坏 zip/缺 manifest 返回 null）。
  ///
  /// **快路径**（2026-10-16 性能修订，用户实锤备份页操作卡顿）：只读
  /// EOCD → 中央目录 → 目标条目，不遍历全部条目的本地头。旧实现用
  /// `ZipDecoder().decodeStream` 全量解析——14.6k 条目的快照 zip 每份
  /// 要逐条 seek+read 本地头，秒级耗时，而备份中心每次刷新逐份解析
  /// 必冻结 UI。快路径不适用（zip64/结构异常/未找到）时回落
  /// [_readManifestFull]（外来 zip 场景）。
  static Map<String, dynamic>? readManifest(File zip) {
    try {
      return _readManifestFast(zip) ?? _readManifestFull(zip);
    } catch (_) {
      return null;
    }
  }

  /// 中央目录单条扫描结果
  static ({int method, int compSize, int localOffset})? _scanCentralDir(
      List<int> cd, String name) {
    var p = 0;
    while (p + 46 <= cd.length) {
      // 中央目录记录签名 PK\x01\x02
      if (!(cd[p] == 0x50 &&
          cd[p + 1] == 0x4B &&
          cd[p + 2] == 0x01 &&
          cd[p + 3] == 0x02)) {
        return null;
      }
      final method = cd[p + 10] | (cd[p + 11] << 8);
      final compSize =
          cd[p + 20] | (cd[p + 21] << 8) | (cd[p + 22] << 16) | (cd[p + 23] << 24);
      final nameLen = cd[p + 28] | (cd[p + 29] << 8);
      final extraLen = cd[p + 30] | (cd[p + 31] << 8);
      final commentLen = cd[p + 32] | (cd[p + 33] << 8);
      final localOffset =
          cd[p + 42] | (cd[p + 43] << 8) | (cd[p + 44] << 16) | (cd[p + 45] << 24);
      final end = p + 46 + nameLen;
      if (end > cd.length) return null; // 窗口截断：交整表重读
      if (compSize == 0xFFFFFFFF || localOffset == 0xFFFFFFFF) return null; // zip64
      if (utf8.decode(cd.sublist(p + 46, end), allowMalformed: true) == name) {
        return (method: method, compSize: compSize, localOffset: localOffset);
      }
      p = end + extraLen + commentLen;
    }
    return null;
  }

  static Map<String, dynamic>? _readManifestFast(File zip) {
    RandomAccessFile? raf;
    try {
      raf = zip.openSync();
      final len = raf.lengthSync();
      if (len < 22) return null;
      // 1) EOCD：末尾 64KB+22 窗口内反向找签名（zip 注释 64KB 上限）
      final tailLen = len < 65558 ? len : 65558;
      raf.setPositionSync(len - tailLen);
      final tail = raf.readSync(tailLen);
      var eocd = -1;
      for (var i = tail.length - 22; i >= 0; i--) {
        if (tail[i] == 0x50 &&
            tail[i + 1] == 0x4B &&
            tail[i + 2] == 0x05 &&
            tail[i + 3] == 0x06) {
          eocd = i;
          break;
        }
      }
      if (eocd < 0) return null;
      final cdSize = tail[eocd + 12] |
          (tail[eocd + 13] << 8) |
          (tail[eocd + 14] << 16) |
          (tail[eocd + 15] << 24);
      final cdOffset = tail[eocd + 16] |
          (tail[eocd + 17] << 8) |
          (tail[eocd + 18] << 16) |
          (tail[eocd + 19] << 24);
      if (cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF) return null; // zip64
      if (cdSize <= 0 || cdSize > 64 * 1024 * 1024) return null; // 异常量级
      // 2) 中央目录：本包出口 manifest 恒首条——先读头段窗口，未命中再整表
      //（外来 zip manifest 可在任意位置）
      final headSize = cdSize < 256 * 1024 ? cdSize : 256 * 1024;
      for (final window in [headSize, cdSize]) {
        raf.setPositionSync(cdOffset);
        final cd = raf.readSync(window);
        final hit = _scanCentralDir(cd, 'manifest.json');
        if (hit == null) continue;
        if (hit.method != 0 && hit.method != 8) return null; // 仅 store/deflate
        if (hit.compSize <= 0 || hit.compSize > 64 * 1024 * 1024) return null;
        // 3) 本地头 → 数据起点（尺寸以中央目录记录为准，兼容数据描述符位）
        raf.setPositionSync(hit.localOffset);
        final lh = raf.readSync(30);
        if (!(lh[0] == 0x50 && lh[1] == 0x4B && lh[2] == 0x03 && lh[3] == 0x04)) {
          return null;
        }
        final dataStart =
            hit.localOffset + 30 + (lh[26] | (lh[27] << 8)) + (lh[28] | (lh[29] << 8));
        raf.setPositionSync(dataStart);
        final raw = raf.readSync(hit.compSize);
        final bytes = hit.method == 0
            ? raw
            : const ZLibDecoder().decodeBytes(raw, raw: true);
        final json = JsonUtils.parseStrict(utf8.decode(bytes));
        return json is Map ? Map<String, dynamic>.from(json) : null;
      }
      return null;
    } finally {
      raf?.closeSync();
    }
  }

  /// 全量解析（旧实现，外来 zip/快路径不适用时的回落）
  static Map<String, dynamic>? _readManifestFull(File zip) {
    InputStream? stream;
    try {
      stream = InputFileStream(zip.path);
      final archive = ZipDecoder().decodeStream(stream);
      final entry =
          archive.firstWhereOrNull((f) => f.name == 'manifest.json');
      if (entry == null || !entry.isFile) return null;
      final json = JsonUtils.parseStrict(utf8.decode(entry.content));
      return json is Map ? Map<String, dynamic>.from(json) : null;
    } catch (_) {
      return null;
    } finally {
      stream?.close();
    }
  }

  /// 滚动清理：只删本目录 cmplayer_backup_*.zip（及旧前缀 dsplayer_backup_*.zip）
  /// 的最旧份（保 keepCount 份），pre_restore 快照与用户自放文件不碰
  static Future<void> pruneSnapshots(Directory? root) async {
    try {
      final dir = root ?? await backupRoot();
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) =>
              p.basename(f.path).startsWith(_zipPrefix) ||
              p.basename(f.path).startsWith(_legacyZipPrefix))
          .toList()
        ..sort((a, b) => p.basename(b.path).compareTo(p.basename(a.path)));
      for (final f in files.skip(keepCount)) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  // ===== 指纹与统计 =====

  /// plugins+services 目录指纹（文件数:总字节:maxMtime 汇总，遍历两千文件
  /// 毫秒级）
  static Future<String> filesFingerprint() async {
    final (count, bytes, maxMtime) = await _walkStats();
    return '$count:$bytes:$maxMtime';
  }

  /// (文件数, 总字节)——UI 展示与超限判定
  static Future<(int, int)> filesStats() async {
    final (count, bytes, _) = await _walkStats();
    return (count, bytes);
  }

  static Future<(int, int, int)> _walkStats() async {
    final base = _appSupportPath();
    final serverRoot = await serverRootPath();
    // 万级文件的递归遍历 + 逐文件 statSync：isolate 内执行（2026-10-16
    // 性能修订——原实现主 isolate 同步扫，自动快照/手动备份时冻结 UI）
    return Isolate.run(() => _walkStatsSync(base, serverRoot));
  }

  static (int, int, int) _walkStatsSync(String base, String serverRoot) {
    var count = 0, bytes = 0, maxMtime = 0;
    // A2 口径同步：与 _scanRowsSync 同根（plugins + server），否则自动
    // 快照指纹不含服务本体 →「换了服务包指纹不变自动快照不带」
    final roots = [
      Directory('$base/plugins'),
      Directory(serverRoot),
    ];
    for (final dir in roots) {
      if (!dir.existsSync()) continue;
      for (final e in dir.listSync(recursive: true, followLinks: false)) {
        if (e is! File) continue;
        final rel = p.relative(e.path, from: dir.parent.path);
        if (_excludedRel(p.posix.fromUri(p.toUri(rel)))) continue;
        count++;
        final st = e.statSync();
        bytes += st.size;
        final m = st.modified.millisecondsSinceEpoch;
        if (m > maxMtime) maxMtime = m;
      }
    }
    return (count, bytes, maxMtime);
  }

  /// 插件/服务本体条目统计（UI 展示「binary 2 + so 载体 3 · 本体 38MB」）
  static Future<List<({String name, String kind, String version,
      int fileCount, int totalBytes})>>
      scanFileItemsSummary() async {
    return [
      for (final e in await _scanRows())
        (
          name: e.name,
          kind: e.kind,
          version: e.version,
          fileCount: e.fileCount,
          totalBytes: e.totalBytes,
        ),
    ];
  }

  // ===== section 当前条目数（UI 展示）=====
  static int sectionEntryCount(String id) {
    final def = sectionDefOf(id);
    if (def == null || def.boxName == null) return 0;
    try {
      return Hive.box(def.boxName!).length;
    } catch (_) {
      return 0;
    }
  }

  // ===== 内部 =====

  static String _tsName(DateTime t) =>
      '${t.year}${_two(t.month)}${_two(t.day)}_${_two(t.hour)}${_two(t.minute)}${_two(t.second)}';

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String _dayKey(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)}';

  static DateTime? _parseTsName(String name) {
    final m = RegExp(r'(\d{8})_(\d{6})').firstMatch(name);
    if (m == null) return null;
    final d = m.group(1)!, t = m.group(2)!;
    return DateTime.tryParse(
        '${d.substring(0, 4)}-${d.substring(4, 6)}-${d.substring(6, 8)} '
        '${t.substring(0, 2)}:${t.substring(2, 4)}:${t.substring(4, 6)}');
  }

  /// 排除清单：*.log / *.tmp / __pycache__/ / cache/（node_modules 保留）
  static bool _excludedRel(String relPosix) {
    final segs = relPosix.split('/');
    final base = segs.last.toLowerCase();
    if (base.endsWith('.log') || base.endsWith('.tmp')) return true;
    return segs.any((s) => s == '__pycache__' || s == 'cache');
  }

  /// 服务本体真实落点根（A2：`<sdcard>/cmplayer pro/server`，服务包解压/demo/
  /// 预设 workDir 全在此树）。经 [ServiceManager.resolveRoots] 与运行时
  /// 口径一致（Android=/storage/emulated/0/，PC=appSupport/sdcard 模拟根）；
  /// 解析失败回落 `<appSupport>/server`（旧 restore 侧同 base 前缀，不炸）。
  /// **不硬编码平台分支**——resolveRoots 已内聚。
  static Future<String> serverRootPath() async {
    try {
      return '${(await ServiceManager.resolveRoots()).sdcard}cmplayer pro/server';
    } catch (_) {
      return '${_appSupportPath()}/server';
    }
  }

  /// 扫描插件/服务目录 → 行清单（纯数据，可跨 isolate 发送；path 供
  /// export 携带本体时收集文件用）。扫描根 = appSupport/plugins +
  /// sdcard/cmplayer pro/server（A2：`services` 目录只有 pid/日志恒空，替换为
  /// server 根；旧 zip 的空 files/services 向后兼容）。
  /// 扫描结果短 TTL 缓存（30s）：实测本体树 14.7k 文件全量扫 4~6s——
  /// 「打开页 → 立即备份 → 刷新」这类链里同一棵树没必要重复扫。只服务
  /// UI 展示口径；**导出/指纹走各自的实时扫，不受此缓存影响**（入包清单
  /// 与变更判定必须实时）
  static ({DateTime at, List<_ScanRow> rows})? _rowsCache;
  static const _rowsCacheTtl = Duration(seconds: 30);

  static Future<List<_ScanRow>> _scanRows() async {
    final hit = _rowsCache;
    if (hit != null && DateTime.now().difference(hit.at) < _rowsCacheTtl) {
      return hit.rows;
    }
    final pluginsRoot = '${_appSupportPath()}/plugins';
    final serverRoot = await serverRootPath();
    // 万级文件的递归遍历 + 逐文件 statSync：isolate 内执行（2026-10-16
    // 性能修订——备份中心每次刷新都全量扫，主 isolate 同步扫必冻结 UI；
    // 真机实测 14.7k 文件 ~4-6s，isolate 化后 UI 零冻结）
    final rows = await Isolate.run(() => _scanRowsSync(pluginsRoot, serverRoot));
    _rowsCache = (at: DateTime.now(), rows: rows);
    return rows;
  }

  static List<_ScanRow> _scanRowsSync(String pluginsRoot, String serverRoot) {
    final out = <_ScanRow>[];
    void scan(String rootPath, String rootName) {
      final root = Directory(rootPath);
      if (!root.existsSync()) return;
      for (final e in root.listSync(followLinks: false)) {
        if (e is! Directory) continue;
        var count = 0, bytes = 0;
        var hasSo = false;
        for (final f in e.listSync(recursive: true, followLinks: false)) {
          if (f is! File) continue;
          final rel =
              p.posix.fromUri(p.toUri(p.relative(f.path, from: e.path)));
          if (_excludedRel(rel)) continue;
          count++;
          bytes += f.statSync().size;
          if (rel.toLowerCase().endsWith('.so')) hasSo = true;
        }
        if (count == 0) continue;
        final name = p.basename(e.path);
        // kind：server→service；含 .so→so；其余→binary
        final kind = rootName == 'server'
            ? 'service'
            : hasSo
                ? 'so'
                : 'binary';
        out.add((
          root: rootName,
          name: name,
          kind: kind,
          version: _readVersion(e),
          fileCount: count,
          totalBytes: bytes,
          path: e.path,
        ));
      }
    }

    scan(pluginsRoot, 'plugins');
    scan(serverRoot, 'server');
    return out;
  }

  /// 扫描 + 文件对收集一趟（export 携带本体时用；同一 isolate 调用内完成，
  /// 避免拆成两次遍历）
  static ({List<_ScanRow> rows, List<(String, String)> pairs})
      _scanAndCollectSync(String pluginsRoot, String serverRoot) {
    final rows = _scanRowsSync(pluginsRoot, serverRoot);
    final pairs = <(String, String)>[];
    for (final e in rows) {
      _collectTreeAt(e.path, 'files/${e.root}/${e.name}', pairs);
    }
    return (rows: rows, pairs: pairs);
  }

  /// plugin.json 的 pluginVersion / server.json 的 version（无则空串）
  static String _readVersion(Directory dir) {
    for (final name in ['plugin.json', 'server.json']) {
      try {
        final f = File(p.join(dir.path, name));
        if (!f.existsSync()) continue;
        final json = JsonUtils.parseStrict(f.readAsStringSync());
        if (json is! Map) continue;
        final v = json['pluginVersion'] ?? json['version'];
        if (v != null && v.toString().isNotEmpty) return v.toString();
      } catch (_) {}
    }
    return '';
  }
}

/// 插件/服务本体扫描行（纯数据——跨 isolate 发送用；path 供 export 收集文件）
typedef _ScanRow = ({
  String root,
  String name,
  String kind,
  String version,
  int fileCount,
  int totalBytes,
  String path,
});

/// 数据 section 定义（pluginFiles 的 boxName 为 null）
class BackupSectionDef {
  final String id;
  final String label;
  final String? boxName;
  final bool defaultOn;
  const BackupSectionDef(this.id, this.label, this.boxName,
      {this.defaultOn = true});
}

/// 快照条目（备份中心列表用）
class BackupSnapshot {
  final File file;
  final DateTime createdAt;
  final String appVersion;
  final String tag; // auto / manual / pre_restore
  final bool withFiles;
  final int sectionCount;
  const BackupSnapshot({
    required this.file,
    required this.createdAt,
    required this.appVersion,
    required this.tag,
    required this.withFiles,
    required this.sectionCount,
  });

  String get tagLabel =>
      tag == 'auto' ? '自动' : tag == 'pre_restore' ? '恢复前' : '手动';
}
