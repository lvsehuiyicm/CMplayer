import 'dart:async' show unawaited;
import 'dart:collection' show LinkedHashMap;
import 'dart:convert' show utf8;
import 'dart:io' show Directory, File;

import 'package:crypto/crypto.dart' show sha256;
import 'package:path_provider/path_provider.dart' show getTemporaryDirectory;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show toIntOrNull;
import 'package:ds_player/utils/json_utils.dart';

/// 详情缓存（2.1.4，MarcoMovie DetailCache + detail_v1 同款思路）：
/// 详情正文内存 5 分钟（24 条）+ 磁盘一份（5 分钟、100 文件上限）。
/// 详情页与首页焦点预取共用：点海报时命中即零引擎调用。
/// 读写任何失败都静默回落正常拉取，绝不炸详情页。
abstract final class DetailCache {
  static const _ttl = Duration(minutes: 5);
  static const _maxMemory = 24;
  static const _maxDiskFiles = 100;
  static const _diskDirName = 'detail_v1';

  static final LinkedHashMap<String, ({T4Vod vod, DateTime at})> _memory =
      LinkedHashMap();

  static String _key(String siteKey, String vodId) => '$siteKey\x1f$vodId';

  /// 内存命中（同步，供预取跳过判断）；过期条目清除。
  static T4Vod? peekMemory(String siteKey, String vodId) {
    final e = _memory[_key(siteKey, vodId)];
    if (e == null) return null;
    if (DateTime.now().difference(e.at) > _ttl) {
      _memory.remove(_key(siteKey, vodId));
      return null;
    }
    return e.vod;
  }

  /// 内存 → 磁盘；未命中/过期返回 null，不抛异常。
  static Future<T4Vod?> get(String siteKey, String vodId) async {
    final hit = peekMemory(siteKey, vodId);
    if (hit != null) return hit;
    try {
      final file = await _file(siteKey, vodId);
      if (!file.existsSync()) return null;
      final map = JsonUtils.parseMap(await file.readAsString());
      if (map == null) return null;
      if (map['siteKey']?.toString() != siteKey) return null;
      if (map['vodId']?.toString() != vodId) return null;
      final atMs = toIntOrNull(map['fetchedAt']);
      if (atMs == null) return null;
      if (DateTime.now().difference(
              DateTime.fromMillisecondsSinceEpoch(atMs)) >
          _ttl) {
        return null;
      }
      final raw = map['vod'];
      if (raw is! Map) return null;
      final vod = T4Vod.fromJson(Map<String, dynamic>.from(raw));
      if (!vod.isValid) return null;
      _putMemory(siteKey, vodId, vod);
      return vod;
    } catch (_) {
      return null;
    }
  }

  /// 写入内存 + 磁盘（临时文件 + rename；无有效线路的详情不写）；
  /// 任何失败静默。
  static Future<void> put(String siteKey, String vodId, T4Vod vod) async {
    if (vodId.isEmpty || !vod.isValid || vod.playUrl.isEmpty) return;
    _putMemory(siteKey, vodId, vod);
    try {
      final dir = await _dir(create: true);
      final file = await _file(siteKey, vodId);
      final payload = JsonUtils.encode(<String, dynamic>{
        'siteKey': siteKey,
        'vodId': vodId,
        'fetchedAt': DateTime.now().millisecondsSinceEpoch,
        'vod': vod.toJson(),
      });
      final tmpFile = File('${file.path}.tmp');
      await tmpFile.writeAsString(payload);
      await tmpFile.rename(file.path);
      unawaited(_trimDisk(dir));
    } catch (_) {
      // 静默：缓存写失败不影响详情页
    }
  }

  /// 清空磁盘缓存（启动崩溃守卫连续崩溃时调用；缓存可重建）。
  static Future<void> clearDisk() async {
    try {
      final dir = await _dir();
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// 驱逐单条详情缓存（内存 + 磁盘；2.2.57 蜘蛛 finish 流程用：
  /// Config 类蜘蛛的 detailContent 返回值不是真详情，若被缓存
  /// 下次点卡会命中缓存、不再调蜘蛛、配置框永远不弹）。
  static Future<void> evict(String siteKey, String vodId) async {
    _memory.remove(_key(siteKey, vodId));
    try {
      final file = await _file(siteKey, vodId);
      if (file.existsSync()) await file.delete();
    } catch (_) {}
  }

  static void _putMemory(String siteKey, String vodId, T4Vod vod) {
    final key = _key(siteKey, vodId);
    _memory.remove(key);
    _memory[key] = (vod: vod, at: DateTime.now());
    while (_memory.length > _maxMemory) {
      _memory.remove(_memory.keys.first);
    }
  }

  static Future<Directory> _dir({bool create = false}) async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/$_diskDirName');
    if (create && !dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  static Future<File> _file(String siteKey, String vodId) async {
    final dir = await _dir();
    final name = sha256.convert(utf8.encode(_key(siteKey, vodId))).toString();
    return File('${dir.path}/$name.json');
  }

  /// 磁盘文件上限：超了删最旧的（按修改时间）。
  static Future<void> _trimDisk(Directory dir) async {
    try {
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList()
        ..sort((a, b) => a
            .statSync()
            .modified
            .compareTo(b.statSync().modified));
      while (files.length > _maxDiskFiles) {
        final oldest = files.removeAt(0);
        try {
          oldest.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }
}
