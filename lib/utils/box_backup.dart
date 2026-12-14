import 'dart:io';

import 'package:collection/collection.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as path;

/// Hive box 崩溃兜底备份通用层（BACKUP-RESTORE-DESIGN §四 G2）。
///
/// HistoryBackup 范式（2026-09-26 强杀清空实锤换来的）的通用化：JSON 原子写
/// （tmp + rename，任意时刻崩溃文件要么旧版要么新版）、`_pending` 串行化防
/// 并发写竞争、空箱不拍（保留旧备份供损坏恢复）、discard 清空闭环、
/// box 空且备份有数据时整箱还原。文件落 hive 目录父级 `<name>_backup.json`
/// （与数据同区，`GStorage.hiveDir` 同步可得，测试传 dir 即天然隔离）。
///
/// hive_ce 对写坏 box 的自恢复 = 整箱静默清空且 open 不抛异常，`_openSafe`
/// 接不住——这就是本层存在的全部理由，别试图「修 hive」。
class BoxBackup {
  BoxBackup(
    this.boxName, {
    this.throttle,
    this.extra,
    this.snapshotEmpty = false,
  });

  /// hive box 名（同时是备份文件名前缀）
  final String boxName;

  /// 拍快照节流（null = 不节流；高频写箱接 [save] 时配 60s 防写放大）
  final Duration? throttle;

  /// 附带键（SiteBackup 的 customLiveUrl 等）：拍时合并进 payload 顶层。
  /// 还原侧由门面自行从 [loadRaw] 取。
  final Map<String, Object?> Function()? extra;

  /// 空箱是否也落盘。默认 false（空箱不拍，保留旧备份）；SiteBackup 语义
  /// 特殊——「箱空即还原」链要求用户删光源后备份同步为空（防复活），
  /// 传 true。
  final bool snapshotEmpty;

  static const _version = 1;
  File? _cached;
  Future<void> _pending = Future.value();
  DateTime _lastSavedAt =
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  /// 用户清空标志：discard 后排队中的快照不落盘（再 save 才恢复）
  bool _discarded = false;

  Box<dynamic> get _box {
    // init 之后的启动链必然已 open；未 open（极端时序）抛错由调用方 catch
    return Hive.box(boxName);
  }

  File _file() => _cached ??=
      File('${path.dirname(GStorage.hiveDir)}/${boxName}_backup.json');

  /// 拍快照（fire-and-forget；节流窗口内的调用静默跳过）
  void save() {
    final window = throttle;
    if (window != null) {
      final now = DateTime.now();
      if (now.difference(_lastSavedAt) < window) return;
      _lastSavedAt = now;
    }
    saveNow();
  }

  /// 无条件拍快照（退后台/退出前/大变更点的拍点，绕过节流）
  void saveNow() {
    _discarded = false;
    _pending = _pending.then((_) => _doSave());
  }

  /// 测试钩子：等待串行化队列排空
  Future<void> flush() => _pending;

  Future<void> _doSave() async {
    try {
      final box = _box;
      if (_discarded) return;
      if (box.isEmpty && !snapshotEmpty) return;
      final payload = <String, Object?>{
        'v': _version,
        'entries': box.toMap(),
        ...?extra?.call(),
      };
      final f = _file();
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(JsonUtils.encode(payload), flush: true);
      await tmp.rename(f.path);
    } catch (_) {
      // 备份失败不影响主流程
    }
  }

  /// 备份原始 payload；null = 无可用备份（同步读——启动链在 service
  /// 注册前调用）
  Map<String, dynamic>? loadRaw() {
    try {
      final f = _file();
      if (!f.existsSync()) return null;
      final json = JsonUtils.parseStrict(f.readAsStringSync());
      if (json is! Map || json['entries'] is! Map) return null;
      return Map<String, dynamic>.from(json);
    } catch (_) {
      return null;
    }
  }

  /// box 为空时的恢复数据；null = 无可用备份（空 entries 视同无备份）
  Map<dynamic, dynamic>? loadEntries() {
    final entries = loadRaw()?['entries'] as Map?;
    return (entries == null || entries.isEmpty) ? null : entries;
  }

  /// box 空且备份有数据 → 整箱还原（hive_ce 静默清空 / _openSafe 隔离重建
  /// 后走此路）。返回还原条数（0 = 无需恢复）。Box.putAll 内存态同步生效。
  int restoreIfNeeded() {
    try {
      if (GStorage.hiveDir.isEmpty) return 0;
      final box = _box;
      if (box.isNotEmpty) return 0;
      final entries = loadEntries();
      if (entries == null || entries.isEmpty) return 0;
      box.putAll(entries);
      return entries.length;
    } catch (_) {
      return 0;
    }
  }

  /// 用户清空语义：作废备份（删文件 + 置位标志令排队中的快照跳过），
  /// 防「清空后下次启动整箱复活」与测试环境 fire-and-forget 落盘跨用例污染。
  ///
  /// **必须再排一次尾巴删除**（2026-10-22 实测：`custom_tab_scope_test`
  /// 约 1/10 概率失败）。原因：`_doSave()` 只在**开头**检查 [_discarded]，
  /// 若它已经过了那道检查、正卡在 `tmp.writeAsString` / `rename` 的 await 上，
  /// 这里的同步删除会**先执行完**，随后那个快照又把文件写回来 → 下一个用例
  /// 的启动链看到「box 空 + 备份在」→ 整箱复活（实测日志
  /// `[site] site box 为空，已从 JSON 备份恢复 2 项配置`）。
  ///
  /// 修法：置位（挡住还没开始的任务）+ 把删除**排进同一串行队列**
  /// （在已经在跑的任务之后执行）。`saveNow()` 会把 `_discarded` 置回 false，
  /// 所以后续正常保存不会被这条尾巴误删。
  void discard() {
    _discarded = true;
    try {
      final f = _file(); // 未拍过快照时 _cached 为 null，仍按路径清残留
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
    // 排空后再删一次：清掉「已越过 _discarded 检查、正在写盘」的那一份
    _pending = _pending.then((_) {
      try {
        final f = _file();
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    });
  }
}

/// 四箱 L1 防损实例（G2c）+ DataGuard 聚合注册表。
///
/// localCache 显式不做（近空置，拍快照白付写放大）；site / history 由既有
/// SiteBackup / HistoryBackup 门面持有实例（语义特殊，不进本表）。
abstract final class BoxBackups {
  /// setting：全设置 + siteBackup 大快照，节流 60s 防写放大
  static final setting = BoxBackup('setting', throttle: const Duration(seconds: 60));

  static final video = BoxBackup('video');
  static final historyWord = BoxBackup('historyWord');
  static final favorite = BoxBackup('favorite');
  // Pro：小说书架 / 音乐收藏（原版六箱 L1 防损恢复）
  static final novelShelf = BoxBackup('novelShelf');
  static final musicFav = BoxBackup('musicFav');
  static List<BoxBackup> get all => [
        setting,
        video,
        historyWord,
        favorite,
        novelShelf,
        musicFav,
      ];

  /// 按 box 名取实例（测试隔离 helper 用；site/history 走门面不在此表）
  static BoxBackup? byName(String name) =>
      all.firstWhereOrNull((b) => b.boxName == name);

  /// 退后台/失焦统一无条件拍（DataGuard 调用）
  static void snapshotAll() {
    for (final b in all) {
      b.saveNow();
    }
  }

  /// 退出前排空全部串行化队列
  static Future<void> flushAll() async {
    for (final b in all) {
      await b.flush();
    }
  }
}
