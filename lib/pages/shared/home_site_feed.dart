import 'dart:async' show unawaited;
import 'dart:convert' show utf8;
import 'dart:io' show Directory, File;

import 'package:crypto/crypto.dart' show sha256;
import 'package:path_provider/path_provider.dart' show getTemporaryDirectory;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show toIntOrNull;
import 'package:ds_player/utils/json_utils.dart';
import 'package:get/get.dart';

/// 首页源 home 接口 TTL 快照（AUDIT §N2/M17 附带）：home/vod/search 三处
/// 各自调 `client.home()` 的收敛点——同一首页源在 TTL 内复用快照，
/// 首页冷启动与搜索页热搜不再重复打 home 接口。
///
/// 快照按源 key 键控：首页源切换（含跟随模式下点播换源）自然失效；
/// [force]=true 绕过 TTL（源切换后的强制重拉）。
/// home() 的返回形状（T4Client.home 的 record 类型别名）
typedef HomeResult = ({
  List<T4Category> classes,
  Map<String, List<T4FilterGroup>> filters,
  List<T4Vod> list,
});

class HomeSiteFeed {
  static final HomeSiteFeed instance = HomeSiteFeed._();

  HomeSiteFeed._();

  static const _ttl = Duration(minutes: 5);

  String? _key;
  HomeResult? _snapshot;
  DateTime _fetchedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<HomeResult?>? _inFlight;
  String? _inFlightKey;

  /// 取首页源内容快照：TTL 内命中缓存；**同源且非 force** 的并发合并为
  /// 一次请求（单飞）。跨源或 force 一律新发——否则换源 B 的强制重拉会被
  /// 旧源 A 的在途 Future 吞掉：拿到 A 的数据（新源名+旧内容）或 A 失败
  /// 的 null（空态），且空态自愈 reload 再次吞在途 → 空态固化（荣耀真机
  /// 「首页换源动不动出不来分类/列表」实锤 2026-09-26）。
  Future<HomeResult?> snapshot(T4Site site, {bool force = false}) {
    if (!force &&
        _key == site.key &&
        _snapshot != null &&
        DateTime.now().difference(_fetchedAt) < _ttl) {
      return Future.value(_snapshot);
    }
    final inflight = _inFlight;
    if (inflight != null && _inFlightKey == site.key && !force) {
      return inflight;
    }
    // ignore: unnecessary_nullable_for_local_variable
    Future<HomeResult?>? f;
    f = _fetch(site).whenComplete(() {
      // 仅当在途槽仍是自己才清（被更新请求顶掉时不误清）
      if (identical(_inFlight, f)) {
        _inFlight = null;
        _inFlightKey = null;
      }
    });
    _inFlightKey = site.key;
    _inFlight = f;
    return f;
  }

  Future<HomeResult?> _fetch(T4Site site) async {
    final res = await T4Client(site).home();
    // 请求期间首页源切走：过期结果不落快照（调用方拿到也按 key 丢弃）
    _key = site.key;
    _snapshot = res;
    _fetchedAt = DateTime.now();
    // 磁盘快照（2.1.2）：成功拉到就落一份，供下次冷启动先画；空结果不写
    if (res != null) unawaited(_writeDiskSnapshot(site, res));
    return res;
  }

  // ===== 磁盘快照（2.1.2，MarcoMovie home_snap_v1 同款思路）=====
  // 首页每次成功拉到后落一份到应用缓存目录（非用户可见存储），冷启动先画
  // 上次的、再后台刷新——首页不再等网络。5 分钟有效，按源 key 分文件；
  // 快照只是加速手段，读写任何失败都静默回落正常拉取。

  static const _diskTtl = Duration(minutes: 5);
  static const _diskDirName = 'home_snap_v1';

  Future<Directory> _snapDir({bool create = false}) async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/$_diskDirName');
    if (create && !dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  Future<File> _snapFile(T4Site site) async {
    final dir = await _snapDir();
    final name = sha256.convert(utf8.encode(site.key)).toString();
    return File('${dir.path}/$name.json');
  }

  /// 磁盘快照读：命中返回上次的首页结果（调用方先画它，再正常拉取覆盖）；
  /// 文件缺失/过期/损坏/key 不符/空结果一律返回 null，不抛异常。
  Future<HomeResult?> readDiskSnapshot(T4Site site) async {
    try {
      final file = await _snapFile(site);
      if (!file.existsSync()) return null;
      final map = JsonUtils.parseMap(await file.readAsString());
      if (map == null) return null;
      if (map['siteKey']?.toString() != site.key) return null;
      final atMs = toIntOrNull(map['fetchedAt']);
      if (atMs == null) return null;
      if (DateTime.now().difference(
              DateTime.fromMillisecondsSinceEpoch(atMs)) >
          _diskTtl) {
        return null;
      }
      final classes = _parseCategories(map['classes']);
      final filters = _parseFilters(map['filters']);
      final list = _parseVodList(map['list']);
      if (classes.isEmpty && list.isEmpty) return null;
      return (classes: classes, filters: filters, list: list);
    } catch (_) {
      return null;
    }
  }

  /// 磁盘快照写：临时文件 + rename 落盘；空结果不写（脏空快照会固化空态，
  /// 同 PyResultCache 口径）；任何失败静默。
  Future<void> _writeDiskSnapshot(T4Site site, HomeResult res) async {
    try {
      if (res.classes.isEmpty && res.list.isEmpty) return;
      final dir = await _snapDir(create: true);
      final name = sha256.convert(utf8.encode(site.key)).toString();
      final file = File('${dir.path}/$name.json');
      final payload = JsonUtils.encode(<String, dynamic>{
        'siteKey': site.key,
        'fetchedAt': DateTime.now().millisecondsSinceEpoch,
        'classes': [
          for (final c in res.classes)
            {'type_id': c.typeId, 'type_name': c.name},
        ],
        'filters': {
          for (final e in res.filters.entries)
            e.key: [
              for (final g in e.value)
                {
                  'key': g.key,
                  'name': g.name,
                  'value': [
                    for (final o in g.options) {'v': o.value, 'n': o.label},
                  ],
                },
            ],
        },
        'list': [for (final v in res.list) _vodToMap(v)],
      });
      final tmpFile = File('${file.path}.tmp');
      await tmpFile.writeAsString(payload);
      await tmpFile.rename(file.path);
    } catch (_) {
      // 静默：快照写失败不影响首页
    }
  }

  static List<T4Category> _parseCategories(dynamic raw) {
    if (raw is! List) return [];
    return [
      for (final e in raw)
        if (e is Map) T4Category.fromJson(Map<String, dynamic>.from(e)),
    ];
  }

  static Map<String, List<T4FilterGroup>> _parseFilters(dynamic raw) {
    if (raw is! Map) return {};
    final out = <String, List<T4FilterGroup>>{};
    raw.forEach((k, groups) {
      if (groups is List) {
        out[k.toString()] = [
          for (final g in groups)
            if (g is Map)
              T4FilterGroup.fromJson(Map<String, dynamic>.from(g)),
        ];
      }
    });
    return out;
  }

  static List<T4Vod> _parseVodList(dynamic raw) {
    if (raw is! List) return [];
    return [
      for (final e in raw)
        if (e is Map) T4Vod.fromJson(Map<String, dynamic>.from(e)),
    ].where((v) => v.isValid).toList();
  }

  static Map<String, dynamic> _vodToMap(T4Vod v) => <String, dynamic>{
        'vod_id': v.vodId,
        'vod_name': v.vodName,
        'vod_pic': v.vodPic,
        'vod_remarks': v.vodRemarks,
        'vod_content': v.content,
        'vod_year': v.year,
        'vod_area': v.area,
        'vod_lang': v.lang,
        'vod_actor': v.actor,
        'vod_director': v.director,
        'vod_class': v.vodClass,
        'vod_score': v.score,
        'vod_play_from': v.playFrom,
        'vod_play_url': v.playUrl,
        'vod_tag': v.vodTag,
        if (v.action.isNotEmpty) 'action': v.action,
        if (v.style != null) 'style': v.style!.toJson(),
      };

  /// 首页源变更（或插件重载等）后主动失效
  void invalidate() {
    _key = null;
    _snapshot = null;
  }

  /// 清空磁盘快照（启动崩溃守卫连续崩溃时调用；快照只是加速手段，可重建）。
  Future<void> clearDiskSnapshots() async {
    try {
      final dir = await _snapDir();
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// 首页源 ever 监听统一（原 home/search 控制器各写一遍，AUDIT §N2）：
  /// 首页源 key 变化，或（跟随模式）点播换源且未单独配置首页源时触发
  void listen(void Function() onChanged) {
    ever<String?>(SiteController.to.homeSiteKey, (_) => onChanged());
    ever<T4Site?>(SiteController.to.current, (_) {
      if ((SiteController.to.homeSiteKey.value ?? '').isEmpty) onChanged();
    });
  }
}
