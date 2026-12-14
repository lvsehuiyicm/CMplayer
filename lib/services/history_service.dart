import 'package:ds_player/utils/json_utils.dart';
import 'dart:convert' show jsonEncode, utf8;

import 'package:crypto/crypto.dart' show sha1;
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/history_backup.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';

/// Hive String key 上限 255：vodId 可能是超长 URL/JSON（如设置中心 action
/// 条目），超限时降级为 sha1 摘要；读写两侧同走本函数保证一致
String _boxKey(String siteKey, String vodId) {
  final raw = '$siteKey:$vodId';
  return raw.length <= 255 ? raw : 'h:${sha1.convert(utf8.encode(raw))}';
}

/// 源改名迁移（2.1.10）：把旧 key 下的条目迁到新 key（box + 内存 RxMap
/// 同步迁）。box key 是 `siteKey:vodId`（超长时为 `h:sha1`）：普通 key
/// 按 key 前缀匹配，哈希 key 按 value 里嵌的 site.key 匹配；value 里嵌
/// 的 site.key 一并改，否则条目仍指向旧源。目标 key 已有条目时跳过
/// （不覆盖、不丢数据）。
void _migrateBoxSiteKey(
  Box<dynamic> box,
  RxMap<String, dynamic> rx,
  String oldKey,
  String newKey,
) {
  if (oldKey == newKey || oldKey.isEmpty || newKey.isEmpty) return;
  final prefix = '$oldKey:';
  final moves = <String, Map<String, dynamic>>{}; // 新 box key -> 新值
  final staleKeys = <String>[];
  for (final k in box.keys.whereType<String>().toList()) {
    final v = box.get(k);
    if (v is! Map) continue;
    final siteMap = v['site'];
    final siteKey = siteMap is Map ? siteMap['key']?.toString() : null;
    final byPrefix = k.startsWith(prefix);
    if (!byPrefix && siteKey != oldKey) continue;
    final vodId =
        byPrefix ? k.substring(prefix.length) : (v['vodId']?.toString() ?? '');
    // 历史条目带接口标识（3.0.9）：box key 含 profileId 前缀，迁移保留
    final pid = v['profileId']?.toString() ?? '';
    final targetKey =
        _boxKey(pid.isEmpty ? newKey : '$pid|$newKey', vodId);
    // 目标已有条目（旧同名源的孤儿）：跳过，不覆盖
    if (targetKey != k && box.containsKey(targetKey)) continue;
    final newValue = Map<String, dynamic>.from(v);
    if (siteMap is Map) {
      newValue['site'] = Map<String, dynamic>.from(siteMap)
        ..['key'] = newKey;
    }
    moves[targetKey] = newValue;
    staleKeys.add(k);
  }
  if (moves.isEmpty) return;
  for (final k in staleKeys) {
    box.delete(k);
    rx.remove(k);
  }
  for (final e in moves.entries) {
    box.put(e.key, e.value);
    rx[e.key] = e.value;
  }
  rx.refresh();
}

/// 收藏：box key = siteKey:vodId，值含 site 三元组 + vod 精简字段 + 时间
class FavoriteService extends GetxService {
  static FavoriteService get to => Get.find();

  final favorites = RxMap<String, dynamic>();

  @override
  void onInit() {
    super.onInit();
    _load();
  }

  void _load() {
    // 显式 clear+addAll+refresh：RxMap.assignAll 在「清空」场景不可靠
    // （旧条目残留且不通知 UI，收藏清空要执行两次才生效的实锤根因）
    favorites
      ..clear()
      ..addAll(Map<String, dynamic>.from(GStorage.favorite.toMap()))
      ..refresh();
  }

  /// 备份恢复后的重载入口（BACKUP-RESTORE §5.5 分发重载）
  void reloadFromBox() => _load();

  static String _key(String siteKey, String vodId) => _boxKey(siteKey, vodId);

  bool isFav(String siteKey, String vodId) =>
      GStorage.favorite.containsKey(_key(siteKey, vodId));

  void toggle(SiteTuple tuple, T4Vod vod) {
    final key = _key(tuple.key, vod.vodId);
    // 增量更新（PERF B2-2，对照 History.record 模式）：单键增删 RxMap 直接
    // 通知，不再全量 _load 重建（收藏数千条时点收藏几十 ms 卡顿）；clear
    // 场景保留 _load——RxMap 清空 assignAll 不可靠是实锤
    if (isFav(tuple.key, vod.vodId)) {
      GStorage.favorite.delete(key);
      favorites.remove(key);
    } else {
      final entry = {
        'site': tuple.toMap(),
        'vodId': vod.vodId,
        'vodName': vod.vodName,
        'vodPic': vod.vodPic,
        'vodRemarks': vod.vodRemarks,
        'time': DateTime.now().millisecondsSinceEpoch,
      };
      GStorage.favorite.put(key, entry);
      favorites[key] = entry;
    }
  }

  void remove(String key) {
    GStorage.favorite.delete(key);
    favorites.remove(key);
    // 删至空箱同步作废备份，防下次启动整箱复活（同 HistoryService.remove）
    if (GStorage.favorite.isEmpty) BoxBackups.favorite.discard();
  }

  /// 源改名迁移（2.1.10）：旧 key 的收藏条目迁到新 key（box + 内存
  /// RxMap 同步迁，value 里嵌的 site.key 一并改）。
  void migrateSiteKey(String oldKey, String newKey) {
    _migrateBoxSiteKey(GStorage.favorite, favorites, oldKey, newKey);
  }

  /// 清空必须 await box.clear()：hive_ce 的 clear 实现是「await backend 清
  /// 文件之后才清 keystore（内存）」——不 await 就跑 _load 的话，toMap 读到
  /// 的还是未清的内存旧条目，整箱搬回 RxMap（「清空要操作两遍才生效」实锤
  /// 根因：第一遍只清了磁盘，第二遍内存已空才显示正常）
  Future<void> clear() async {
    await GStorage.favorite.clear();
    // 清空语义闭环（G2d）：作废 L1 备份，防「清空后下次启动整箱复活」
    BoxBackups.favorite.discard();
    _load();
  }

  // ignore: invalid_use_of_protected_member
  String exportJson() => jsonEncode({'favorites': favorites.value});

  /// 返回导入条数
  int importJson(String content) {
    final json = JsonUtils.parseStrict(content);
    if (json is! Map || json['favorites'] is! Map) {
      throw const FormatException('格式错误：缺少 favorites');
    }
    var count = 0;
    (json['favorites'] as Map).forEach((key, value) {
      if (value is Map) {
        GStorage.favorite.put(key.toString(), value);
        count++;
      }
    });
    _load();
    return count;
  }
}

/// 历史：box key = siteKey:vodId（同键覆盖），含线路/集数/进度。
/// 条目上限 60 条、保留 60 天（超出按 time 驱逐最旧/过期，超出即删且不墓碑
/// ——用户重看会重新 record 进来），防 Hive box 无限膨胀
class HistoryService extends GetxService {
  /// 历史条目上限（超出按 time 升序驱逐最旧）
  static const int _maxEntries = 60;

  /// 历史保留窗口：超过 60 天的条目在记录/加载时剪掉
  static const Duration _maxAge = Duration(days: 60);

  /// 崩溃兜底备份节流间隔（record 每 5 秒一次，全量快照按 60s 节流；
  /// 退后台另有无条件拍点，见 main.dart AppLifecycleListener）
  static const Duration _backupInterval = Duration(seconds: 60);
  DateTime _lastBackupAt = DateTime.now();

  static HistoryService get to => Get.find();

  final histories = RxMap<String, dynamic>();

  /// 当前接口标识（3.0.9）：文件夹模式用文件夹路径，接口用 profile id，
  /// 不使用接口用哨兵。历史按此归属，同名源跨接口不串
  static String get currentScopeId {
    final sc = SiteController.to;
    if (sc.isFolderMode) return 'folder:${sc.activeFolder.value}';
    final id = sc.activeProfileId.value;
    return id.isEmpty ? SiteController.noneProfileId : id;
  }

  /// 条目是否属于当前接口：新记录认 profileId；老记录（无此字段）按
  /// 源 key+api 与当前接口源集对（同名不同地址不串；同名同地址的老
  /// 记录无法区分，重看一次即带上 profileId）
  bool entryInCurrentScope(Map entry) {
    final pid = entry['profileId']?.toString() ?? '';
    if (pid.isNotEmpty) return pid == currentScopeId;
    final site = entry['site'];
    if (site is! Map) return false;
    final key = site['key']?.toString() ?? '';
    final api = site['api']?.toString() ?? '';
    return SiteController.to.sites.any((s) => s.key == key && s.api == api);
  }

  /// 当前接口历史条数（「我的」页数字与历史页一致，Obx 内读双 Rx）
  int get currentCount {
    // ignore: invalid_use_of_protected_member
    final all = histories.value.values;
    // 读 sites 注册切接口依赖（entryInCurrentScope 老记录分支也读）
    SiteController.to.sites.length;
    return all.where((e) => e is Map && entryInCurrentScope(e)).length;
  }

  /// 播放中用户删除的条目墓碑：DetailController 播放期间每 5 秒 record()
  /// 写回历史，不拦的话删除后条目立刻复活（「删两次才生效」实锤根因）。
  /// 重新进详情页观看时 [revive] 解除
  final Set<String> _removedTombstones = {};

  @override
  void onInit() {
    super.onInit();
    _load();
  }

  void _load() {
    // 同 FavoriteService：assignAll 清空场景不可靠，显式重建+refresh
    histories
      ..clear()
      ..addAll(Map<String, dynamic>.from(GStorage.history.toMap()))
      ..refresh();
    // 加载时剪掉过期条目（60 天前）与超量条目
    _evictOverflow();
  }

  /// 备份恢复后的重载入口（BACKUP-RESTORE §5.5 分发重载）
  void reloadFromBox() => _load();

  List<MapEntry<String, Map<String, dynamic>>> get sortedEntries {
    // 必须经 .value 读取：RxMap 的 entries 等 MapMixin 成员不经 value
    // getter 拦截，Obx 不注册依赖（页面删除不刷新的实锤根因）
    // ignore: invalid_use_of_protected_member
    final entries = histories.value.entries
        .map((e) => MapEntry(e.key, Map<String, dynamic>.from(e.value as Map)))
        .toList()
      ..sort((a, b) => ((b.value['time'] as int?) ?? 0)
          .compareTo((a.value['time'] as int?) ?? 0));
    return entries;
  }

  void record({
    required SiteTuple tuple,
    required T4Vod vod,
    required int lineIndex,
    required int episodeIndex,
    required int positionSeconds,
    int? durationSeconds,
    int? headSkip,
    int? tailSkip,
    double? readerScrollRatio,
    int? readerPage,
    String? mergeVodId,
    String? mergeTid,
    String? mergeCategoryName,
    String? historyKey,
  }) {
    if (vod.vodId.isEmpty || tuple.key.isEmpty) return;
    // historyKey：merge 模式传入口条目 id——部分源 detail 回显的 vod_id
    // 与列表条目 id 不一致，回显 id 做 key 恢复时查不到历史
    // 3.0.9：box key 带接口标识，同名源跨接口各记各的、不互相覆盖
    final scopeId = currentScopeId;
    final key = _boxKey('$scopeId|${tuple.key}', historyKey ?? vod.vodId);
    final legacyKey = _boxKey(tuple.key, historyKey ?? vod.vodId);
    // 播放中已被用户删除的条目不写回（墓碑拦截，防复活；新旧 key 都认）
    if (_removedTombstones.contains(key) ||
        _removedTombstones.contains(legacyKey)) {
      return;
    }
    // 未显式传跳过设置时沿用该片已有记忆（docs/player/PLAYER-ENHANCE.md §一；
    // 老记录在旧 key 下，迁移读它，写完删旧 key 防双份）
    final existingRaw =
        GStorage.history.get(key) ?? GStorage.history.get(legacyKey);
    final existing =
        existingRaw is Map ? Map<String, dynamic>.from(existingRaw) : null;
    if (legacyKey != key && GStorage.history.containsKey(legacyKey)) {
      GStorage.history.delete(legacyKey);
      histories.remove(legacyKey);
    }
    GStorage.history.put(key, {
      'profileId': scopeId,
      'site': tuple.toMap(),
      'vodId': vod.vodId,
      'vodName': vod.vodName,
      'vodPic': vod.vodPic,
      'vodRemarks': vod.vodRemarks,
      'lineIndex': lineIndex,
      'episodeIndex': episodeIndex,
      'position': positionSeconds,
      'duration': durationSeconds ?? 0,
      'headSkip': headSkip ?? existing?['headSkip'],
      'tailSkip': tailSkip ?? existing?['tailSkip'],
      // 阅读进度（docs/reader/READER-DESIGN.md §3.5）：旧记录缺字段按 null 存，
      // 读取侧 ?? 0 兼容；不显式传时沿用已有记忆防翻页抖动抹掉进度
      'readerScrollRatio':
          readerScrollRatio ?? existing?['readerScrollRatio'],
      'readerPage': readerPage ?? existing?['readerPage'],
      // mergeList 合并分类锚点（docs/t4/MERGE-LIST-DESIGN.md §三）：恢复时
      // 优先按 mergeVodId 匹配合并列表索引，mergeTid 供历史页重进重建线路；
      // 非 merge 播放显式清空，防旧 merge 记忆残留错位
      'mergeVodId': mergeVodId,
      'mergeTid': mergeTid,
      'mergeCategoryName': mergeCategoryName,
      'time': DateTime.now().millisecondsSinceEpoch,
    });
    // 增量更新内存 RxMap：不再 _load() 整箱 clear+addAll 重建（播放中每
    // 5 秒 record 一次，全量重建是持续 O(n) 写放大）。同键覆盖 GetX 相等
    // 短路不通知，refresh 强制发一次保证 UI 刷新
    histories[key] = Map<String, dynamic>.from(GStorage.history.get(key) as Map);
    histories.refresh();
    _evictOverflow();
    _maybeBackup();
  }

  /// 崩溃兜底快照（lib/utils/history_backup.dart）：record 高频，60s 节流
  void _maybeBackup() {
    final now = DateTime.now();
    if (now.difference(_lastBackupAt) < _backupInterval) return;
    _lastBackupAt = now;
    HistoryBackup.save();
  }

  /// 驱逐：先清超过 60 天的过期条目（无 time 的不判过期），再按条数上限
  /// 60 按 time 升序删除最旧条目，同步移出内存 RxMap。
  /// 驱逐条目**不加墓碑**——墓碑语义是「用户删除不写回」，LRU 驱逐后用户
  /// 重新观看应重新记入历史
  void _evictOverflow() {
    // 必须经 .value 读取（同 sortedEntries：MapMixin 成员不经 Obx 依赖拦截）
    // ignore: invalid_use_of_protected_member
    final entries = histories.value.entries.toList()
      ..sort((a, b) => ((a.value['time'] as int?) ?? 0)
          .compareTo((b.value['time'] as int?) ?? 0));
    if (entries.isEmpty) return;
    final cutoff =
        DateTime.now().millisecondsSinceEpoch - _maxAge.inMilliseconds;
    final deleteKeys = <String>{};
    for (final e in entries) {
      final t = e.value['time'] as int?;
      if (t != null && t < cutoff) deleteKeys.add(e.key);
    }
    // 超量部分从最旧的未过期条目里补
    var over = entries.length - deleteKeys.length - _maxEntries;
    for (final e in entries) {
      if (over <= 0) break;
      if (deleteKeys.add(e.key)) over--;
    }
    if (deleteKeys.isEmpty) return;
    for (final k in deleteKeys) {
      GStorage.history.delete(k);
      histories.remove(k);
    }
    histories.refresh();
  }

  Map<String, dynamic>? get(String siteKey, String vodId) {
    // 先认当前接口的记录，老记录回落旧 key（3.0.9）
    final raw =
        GStorage.history.get(_boxKey('$currentScopeId|$siteKey', vodId)) ??
            GStorage.history.get(_boxKey(siteKey, vodId));
    return raw is Map ? Map<String, dynamic>.from(raw) : null;
  }

  void remove(String key) {
    GStorage.history.delete(key);
    _removedTombstones.add(key);
    _load();
    // 删至空箱同步作废备份，防下次启动整箱复活（同 clear）
    if (GStorage.history.isEmpty) HistoryBackup.discard();
  }

  /// 源改名迁移（2.1.10）：旧 key 的历史条目迁到新 key（box + 内存
  /// RxMap 同步迁，value 里嵌的 site.key 一并改）。
  void migrateSiteKey(String oldKey, String newKey) {
    _migrateBoxSiteKey(GStorage.history, histories, oldKey, newKey);
  }

  /// 重新观看已删除的影片（进详情页）时解除墓碑，恢复历史记录
  void revive(String siteKey, String vodId) {
    _removedTombstones.remove(_boxKey(siteKey, vodId));
    _removedTombstones.remove(_boxKey('$currentScopeId|$siteKey', vodId));
  }

  /// 条目 box key（详情页/外部对齐墓碑用）
  static String keyOf(String siteKey, String vodId) => _boxKey(siteKey, vodId);

  /// 同 FavoriteService.clear：必须 await box.clear()（hive_ce 的 keystore
  /// 内存清空在 await backend 之后，不 await 则 _load 把旧条目整箱搬回）
  Future<void> clear() async {
    // 全量墓碑：清空确认后，播放中影片同样不得被 record 复活
    // ignore: invalid_use_of_protected_member
    _removedTombstones.addAll(histories.value.keys.cast<String>());
    await GStorage.history.clear();
    _load();
    HistoryBackup.discard(); // 同步作废备份，防「清空后启动复活」
  }

  /// 只清指定条目（历史页按当前接口过滤后清空用，3.0.8）：墓碑同
  /// clear 防播放中 record 复活；删空才作废备份
  Future<void> clearEntries(Iterable<String> keys) async {
    final list = keys.toList();
    if (list.isEmpty) return;
    _removedTombstones.addAll(list);
    for (final k in list) {
      await GStorage.history.delete(k);
    }
    _load();
    if (GStorage.history.isEmpty) HistoryBackup.discard();
  }

  // ignore: invalid_use_of_protected_member
  String exportJson() => jsonEncode({'histories': histories.value});

  /// 返回导入条数
  int importJson(String content) {
    final json = JsonUtils.parseStrict(content);
    if (json is! Map || json['histories'] is! Map) {
      throw const FormatException('格式错误：缺少 histories');
    }
    var count = 0;
    (json['histories'] as Map).forEach((key, value) {
      if (value is Map) {
        GStorage.history.put(key.toString(), value);
        count++;
      }
    });
    _load();
    HistoryBackup.save(); // 批量导入是大变更，立即拍快照
    return count;
  }
}
