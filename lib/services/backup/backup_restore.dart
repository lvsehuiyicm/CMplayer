import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_osd_overlay.dart'
    show PlayerOsd;
import 'package:ds_player/services/backup/backup_service.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/history_backup.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:ds_player/utils/site_backup.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;

/// 恢复侧冲突策略（BACKUP-RESTORE-DESIGN §5.5）
enum RestorePolicy { merge, fillOnly, overwrite }

/// 预览数据（屏 C 文件卡 + section 卡）
class RestorePreview {
  final File zip;
  final int schema;
  final String appVersion;
  final String platform;
  final DateTime? createdAt;
  final Map<String, int> backupCounts; // sectionId → 备份条目数
  final Map<String, Map> backupEntries; // sectionId → entries（执行时用）
  final List<RestorePluginItem> pluginItems;
  final bool hasFiles;
  final int unknownSectionCount;
  const RestorePreview({
    required this.zip,
    required this.schema,
    required this.appVersion,
    required this.platform,
    required this.createdAt,
    required this.backupCounts,
    required this.backupEntries,
    required this.pluginItems,
    required this.hasFiles,
    required this.unknownSectionCount,
  });

  /// 备份来源平台与当前不一致（binary/so 类可能不可运行，预览/结果标黄）
  bool get abiMismatch => platform != Platform.operatingSystem;

  /// 备份是否携带服务配置（A4：结果页「服务已全部停止」+ 自启按钮显示
  /// 条件——servicesRepo 在 setting 箱 entries，空表不算）
  bool get hasServicesBackup {
    final raw = backupEntries['settings']?['servicesRepo']?.toString() ?? '';
    return raw.isNotEmpty && raw != '[]';
  }

  /// 备份中的服务数（提示文案用；解析失败 0）
  int get servicesBackupCount {
    final raw = backupEntries['settings']?['servicesRepo']?.toString() ?? '';
    final v = JsonUtils.parse(raw);
    return v is List ? v.length : 0;
  }
}

class RestorePluginItem {
  final String name;
  final String kind; // binary / so / ui / service
  final String version;
  final int files;
  final int bytes;
  const RestorePluginItem(this.name, this.kind, this.version, this.files,
      this.bytes);
}

/// 单 section 执行结果
class RestoreSectionResult {
  final String id;
  final int imported;
  final int skipped;
  final int failed;
  final bool omitted; // 勾了但备份里没有（如数据包无本体）
  const RestoreSectionResult(this.id, this.imported, this.skipped, this.failed,
      {this.omitted = false});
}

/// 插件/服务还原结果（对账缺件 / ABI 不一致标黄）
class PluginRestoreResult {
  final String name;
  final String kind;
  final bool restored;
  final bool missingEntries; // manifest items 对账缺件
  final bool abiMismatch;
  const PluginRestoreResult(this.name, this.kind,
      {required this.restored,
      this.missingEntries = false,
      this.abiMismatch = false});

  bool get warn => missingEntries || abiMismatch;
}

/// 恢复总结果（屏 C-vDone / 屏 D）
class RestoreResult {
  final List<RestoreSectionResult> sections;
  final List<PluginRestoreResult> plugins;
  final bool preRestoreTaken;
  final int unknownSectionCount;
  final Duration elapsed;
  const RestoreResult({
    required this.sections,
    required this.plugins,
    required this.preRestoreTaken,
    required this.unknownSectionCount,
    required this.elapsed,
  });

  int get importedTotal =>
      sections.fold(0, (a, s) => a + s.imported) +
      plugins.where((x) => x.restored).length;
}

/// 恢复流程核心（BACKUP-RESTORE-DESIGN §5.5）：预览解析 + 执行 + 分发重载。
/// UI 在 restore_preview_page.dart；本层不碰 Flutter 组件。
abstract final class BackupRestore {
  /// 解析 zip → 预览。抛 [RestoreReject]（坏 zip/缺 manifest/schema 超前）
  static RestorePreview loadPreview(File zip) {
    final manifest = BackupService.readManifest(zip);
    if (manifest == null) {
      throw const RestoreReject('无法读取备份（损坏或缺少 manifest.json）');
    }
    final schema = (manifest['schema'] as num?)?.toInt() ?? 0;
    if (schema > BackupService.schema) {
      throw RestoreReject('备份格式版本（v$schema）高于当前 app 支持'
          '（v${BackupService.schema}），请先升级 DsPlayer');
    }
    final sections = manifest['sections'];
    if (sections is! Map || sections.isEmpty) {
      throw const RestoreReject('备份内无数据（sections 为空）');
    }
    final counts = <String, int>{};
    final entries = <String, Map>{};
    for (final e in sections.entries) {
      final id = e.key.toString();
      final def = BackupService.sectionDefOf(id);
      if (def == null || def.boxName == null) continue;
      final map = e.value is Map ? (e.value as Map)['entries'] : null;
      if (map is! Map) continue;
      counts[id] = map.length;
      entries[id] = map;
    }
    var unknown = 0;
    for (final id in sections.keys) {
      if (BackupService.sectionDefOf(id.toString()) == null) unknown++;
    }
    final pluginItems = <RestorePluginItem>[];
    var hasFiles = false;
    final pf = sections['pluginFiles'];
    if (pf is Map) {
      final items = pf['items'];
      if (items is List) {
        for (final it in items) {
          if (it is! Map) continue;
          pluginItems.add(RestorePluginItem(
            it['name']?.toString() ?? '',
            it['kind']?.toString() ?? 'binary',
            it['version']?.toString() ?? '',
            (it['files'] as num?)?.toInt() ?? 0,
            (it['bytes'] as num?)?.toInt() ?? 0,
          ));
        }
      }
      hasFiles = pf['omitted'] != true && pluginItems.isNotEmpty;
    }
    return RestorePreview(
      zip: zip,
      schema: schema,
      appVersion: manifest['appVersion']?.toString() ?? '',
      platform: manifest['platform']?.toString() ?? '',
      createdAt: DateTime.tryParse(manifest['createdAt']?.toString() ?? ''),
      backupCounts: counts,
      backupEntries: entries,
      pluginItems: pluginItems,
      hasFiles: hasFiles,
      unknownSectionCount: unknown,
    );
  }

  /// 当前各 section 条目数（预览对比「备份 N / 当前 M」）
  static int currentCount(String id) => BackupService.sectionEntryCount(id);

  /// 执行恢复（预览页「开始恢复」）。前置 pre_restore 快照 + 停服务，
  /// 逐 section 依赖序执行，pluginFiles 解压还原 + 可执行位 + 对账，
  /// 导入箱立即拍 L1，分发重载。
  static Future<RestoreResult> execute({
    required RestorePreview preview,
    required Set<String> selected,
    required Map<String, RestorePolicy> policies,
    required bool restoreFiles,
  }) async {
    final sw = Stopwatch()..start();
    // 前置一：恢复前快照（当前数据 sections，防恢复错文件无法反悔；
    // pre_restore 前缀不参与滚动清理）
    final pre = await BackupService.export(
      sectionIds: {
        for (final d in BackupService.sectionDefs)
          if (d.boxName != null) d.id,
      },
      includeFiles: false,
      tag: 'pre_restore',
    );
    // 前置二：停服务（运行中服务的 bin/ 被覆盖在 Linux 上报 ETXTBSY，必停）
    try {
      await ServiceManager.stopAll();
    } catch (e) {
      debugPrint('[backup] stopAll services failed: $e');
    }

    // 逐 section 依赖序执行：设置先入，业务箱随后
    final results = <RestoreSectionResult>[];
    for (final def in BackupService.sectionDefs) {
      if (def.boxName == null) continue;
      if (!selected.contains(def.id)) continue;
      final entries = preview.backupEntries[def.id];
      if (entries == null) {
        results.add(RestoreSectionResult(def.id, 0, 0, 0, omitted: true));
        continue;
      }
      results.add(await _restoreBox(
          def.id, def.boxName!, entries, policies[def.id] ?? RestorePolicy.merge));
    }

    // pluginFiles：文件树还原 + 可执行位 + 对账
    final pluginResults = <PluginRestoreResult>[];
    if (restoreFiles && preview.hasFiles) {
      pluginResults.addAll(await _restoreFiles(
          preview, policies['pluginFiles'] ?? RestorePolicy.merge));
    } else if (preview.hasFiles) {
      pluginResults.addAll([
        for (final it in preview.pluginItems)
          PluginRestoreResult(it.name, it.kind, restored: false),
      ]);
    }

    // 导入箱立即拍 L1（防导入后损坏回退到导入前）
    _snapL1(selected);

    // 恢复 settings 会把备份时的 backupLastAt 等备份元键一并写回（时间点
    // 快照语义正确），但「上次备份」展示应反映本次恢复——以恢复前快照的
    // 落盘时间重写（真机验收 2026-10-04 发现：小米机上入口卡显示旧时间）
    if (selected.contains('settings')) {
      GStorage.setting.put(
          SettingBoxKey.backupLastAt, DateTime.now().toIso8601String());
    }

    // 分发重载（恢复的箱对应 service；未注册时跳过——测试环境）
    try {
      if (selected.contains('sites') && Get.isRegistered<SiteController>()) {
        SiteController.to.reloadFromBox();
      }
      if (selected.contains('favorites') &&
          Get.isRegistered<FavoriteService>()) {
        FavoriteService.to.reloadFromBox();
      }
      if (selected.contains('history') && Get.isRegistered<HistoryService>()) {
        HistoryService.to.reloadFromBox();
      }
      // 音乐收藏/书架的 Rx 内存态同步重建（缺了会显示恢复前旧数据到重启）
      // 外观完成态刷新：settings 恢复后主题/背景即时生效——bumpRevision
      // 驱动 MyApp rebuild 换 ThemeData（forceAppUpdate=ANR 实锤禁用；
      // Get.appUpdate 够不到 ThemeData 生成，theme_utils 头注释）
      if (selected.contains('settings')) {
        // open 版无授权凭证需要重载/重封。servicesRepo 在
        // setting 箱（A1 根修）：一次性守卫会把还原的新配置挡在内存外，
        // 后续 save 用旧内存覆盖 box = 真丢——时序在写箱完成后、结果返回
        // 前，reload 后内存=box 关闭覆盖窗口
        ThemeUtils.bumpRevision();
        await ServiceManager.reloadFromBox();
        // 屏显开关是静态 Rx 镜像（2.1.10）：只在初始化读一次 Pref，
        // settings 恢复后重读，否则恢复的 OSD 开关失灵到下次重启
        PlayerOsd.reloadFromPref();
      }
    } catch (e) {
      debugPrint('[backup] reload dispatch failed: $e');
    }

    Audit.log('backup.import',
        target: p.basename(preview.zip.path),
        after: {
          'sections': '${results.where((r) => r.imported > 0).length}',
          'plugins': '${pluginResults.where((r) => r.restored).length}',
        });

    return RestoreResult(
      sections: results,
      plugins: pluginResults,
      preRestoreTaken: pre != null,
      unknownSectionCount: preview.unknownSectionCount,
      elapsed: sw.elapsed,
    );
  }

  static Future<RestoreSectionResult> _restoreBox(
      String id, String boxName, Map entries, RestorePolicy policy) async {
    var imported = 0, skipped = 0;
    try {
      final box = Hive.box(boxName);
      // 注意：hive_ce 的 put/putAll/clear 内存生效点在写盘完成后
      //（keystore.commitTransaction）——必须 await，execute 返回时数据
      // 已可见，随后的 L1 快照/分发重载才不会读到旧态
      switch (policy) {
        case RestorePolicy.merge:
          await box.putAll(entries);
          imported = entries.length;
        case RestorePolicy.fillOnly:
          for (final e in entries.entries) {
            if (box.containsKey(e.key)) {
              skipped++;
            } else {
              await box.put(e.key, e.value);
              imported++;
            }
          }
        case RestorePolicy.overwrite:
          await box.clear();
          await box.putAll(entries);
          imported = entries.length;
      }
    } catch (e) {
      debugPrint('[backup] restore box $id failed: $e');
      return RestoreSectionResult(id, imported, skipped, entries.length);
    }
    return RestoreSectionResult(id, imported, skipped, 0);
  }

  /// files/{plugins,server}/<名>/ 文件树还原。merge=同名覆盖 /
  /// fillOnly=已存在目录整体跳过 / overwrite=先删现有目录再写。
  /// **解压整体在 isolate 执行**（2026-10-16 性能修订：万级条目逐条
  /// writeAsBytesSync + 逐条解压在主 isolate 会整段冻结 UI）；主 isolate
  /// 只做对账 + 可执行位补位（平台通道不可跨 isolate）。
  /// root='server'（服务本体，A2）落 sdcard/cmplayer pro/server（运行时口径），
  /// 其余落 appSupport base——两根不同父，目标前缀按 root 分派。
  static Future<List<PluginRestoreResult>> _restoreFiles(
      RestorePreview preview, RestorePolicy policy) async {
    final out = <PluginRestoreResult>[];
    final base = p.dirname(GStorage.hiveDir);
    final serverRoot = await BackupService.serverRootPath();
    Map<String, int> itemCounts;
    try {
      itemCounts = await Isolate.run(() => _extractZipSync(
            zipPath: preview.zip.path,
            pluginsBase: base,
            serverBase: serverRoot,
            policy: policy.name,
          ));
    } catch (e, s) {
      debugPrint('[backup] restore files failed: $e\n$s');
      return [
        for (final it in preview.pluginItems)
          PluginRestoreResult(it.name, it.kind, restored: false),
      ];
    }
    // 对账 + 可执行位 + ABI 提示
    for (final it in preview.pluginItems) {
      // kind→root 逆映射与采集侧一致（service→server 树；A2 修正原
      // 'services' 死映射——services 根恒空，该分支此前永不可达）
      final rootName = it.kind == 'service' ? 'server' : 'plugins';
      final actual = itemCounts['$rootName/${it.name}'] ?? 0;
      final itemDir = Directory(_destOf(rootName, it.name, base, serverRoot));
      final restored = itemDir.existsSync();
      // 可执行位补位覆盖 binary 与 so 两类（真机实锤 2026-10-16：proot
      // 插件目录含 .so 被 kind 判为 so，此前只补 binary → 还原后 proot
      // 四件套无 x 位、execve Permission denied 沙盒全死。qjs/mpv 的
      // so 走 dlopen 本不需要 x 位，多补无害；bin/** 本就是可执行物）
      if (restored && (it.kind == 'binary' || it.kind == 'so')) {
        final binDir = Directory(p.join(itemDir.path, 'bin'));
        if (binDir.existsSync()) {
          for (final f in binDir.listSync().whereType<File>()) {
            try {
              await BinaryPluginManager.ensureExecutable(f.path);
            } catch (_) {}
          }
        }
      }
      out.add(PluginRestoreResult(
        it.name,
        it.kind,
        restored: restored,
        missingEntries: restored && actual < it.files,
        abiMismatch: preview.abiMismatch &&
            (it.kind == 'binary' || it.kind == 'so'),
      ));
    }
    return out;
  }

  /// root→目标 item 目录：plugins 树挂 appSupport base 下（保留 root 段
  /// `base/plugins/<item>`）；server 根本身就是树根（`serverRoot/<item>`）
  static String _destOf(
          String root, String item, String pluginsBase, String serverBase) =>
      root == 'server'
          ? p.join(serverBase, item)
          : p.join(pluginsBase, root, item);

  /// zip 文件树解压（isolate 内执行；纯文件 I/O，无 Hive/平台通道依赖）。
  /// 返回 `<root>/<item>` → 实际 zip 条目数（对账缺件判定用）
  static Map<String, int> _extractZipSync({
    required String zipPath,
    required String pluginsBase,
    required String serverBase,
    required String policy,
  }) {
    String dest(String root, String item) =>
        _destOf(root, item, pluginsBase, serverBase);
    InputStream? stream;
    try {
      stream = InputFileStream(zipPath);
      final archive = ZipDecoder().decodeStream(stream);
      // 收集 files/<root>/<item>/<rel> 条目
      final entries = <(String, String, String, ArchiveFile)>[];
      for (final f in archive) {
        if (!f.isFile) continue;
        final seg = f.name.split('/');
        if (seg.length < 4 || seg[0] != 'files') continue;
        entries.add((seg[1], seg[2], seg.sublist(3).join('/'), f));
      }
      final itemCounts = <String, int>{};
      for (final e in entries) {
        final key = '${e.$1}/${e.$2}';
        itemCounts[key] = (itemCounts[key] ?? 0) + 1;
      }
      if (policy == 'overwrite') {
        for (final key in itemCounts.keys) {
          final segs = key.split('/');
          final dir = Directory(dest(segs.first, segs.skip(1).join('/')));
          if (dir.existsSync()) {
            try {
              dir.deleteSync(recursive: true);
            } catch (_) {}
          }
        }
      }
      final skipItems = <String>{};
      if (policy == 'fillOnly') {
        for (final key in itemCounts.keys) {
          final segs = key.split('/');
          if (Directory(dest(segs.first, segs.skip(1).join('/'))).existsSync()) {
            skipItems.add(key);
          }
        }
      }
      for (final e in entries) {
        if (skipItems.contains('${e.$1}/${e.$2}')) continue;
        try {
          final f = File(p.join(dest(e.$1, e.$2), e.$3));
          f.parent.createSync(recursive: true);
          f.writeAsBytesSync(e.$4.content);
        } catch (err) {
          debugPrint('[backup] extract ${e.$1}/${e.$2}/${e.$3} failed: $err');
        }
      }
      return itemCounts;
    } finally {
      stream?.close();
    }
  }

  /// 导入箱立即补拍 L1（防「导入后损坏 → 回退到导入前」）
  static void _snapL1(Set<String> selected) {
    try {
      if (selected.contains('sites')) SiteBackup.save();
      if (selected.contains('history')) HistoryBackup.save();
      if (selected.contains('settings')) BoxBackups.setting.saveNow();
      if (selected.contains('player')) BoxBackups.video.saveNow();
      if (selected.contains('search')) BoxBackups.historyWord.saveNow();
      if (selected.contains('favorites')) BoxBackups.favorite.saveNow();
    } catch (_) {}
  }
}

/// 恢复拒绝（坏包/schema 超前），UI toast 提示 [message]
class RestoreReject implements Exception {
  final String message;
  const RestoreReject(this.message);
  @override
  String toString() => message;
}
