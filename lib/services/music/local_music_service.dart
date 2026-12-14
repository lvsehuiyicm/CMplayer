import 'dart:io' show Directory, File, Platform;

import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 本地音乐（我的音乐升级 §四 + §9.6 v2 对账模型）：Hive 盒 `musicLocal`
/// 为权威（key = 路径 md5），对账 = 存量逐条 existsSync 存活校验 + 主目录
/// （= 下载目录）浅扫补录新文件；全盘新发现只经雷达按需导入，不进常规
/// scan 路径。写路径遵守「put/delete 同步、写后 await + 重载 Rx」范式
/// （MusicFavoriteService 同款）。
class LocalMusicService extends GetxService {
  static LocalMusicService get to => Get.find();

  /// 本地轨（标题排序，Rx：本地分区列表直接订阅）
  final tracks = RxList<MusicTrack>();

  final scanning = false.obs;

  /// 生效目录（Pref 未设置时 onInit 异步解析平台默认；UI 空态说明用）
  final dir = ''.obs;

  DateTime? lastScanAt;

  @override
  void onInit() {
    super.onInit();
    _resolveDir();
    _load();
  }

  Future<void> _resolveDir() async {
    final stored = Pref.musicLocalDir;
    if (stored.isNotEmpty) {
      dir.value = stored;
      return;
    }
    dir.value = Platform.isAndroid
        ? '/storage/emulated/0/cmplayer/music'
        : p.join((await getApplicationSupportDirectory()).path, 'music');
  }

  /// 本地文件引用（file:// 或裸路径）→ 纯路径（入库与存活校验共用）
  static String pathOf(MusicTrack t) => t.isLocal
      ? (t.url.startsWith('file://') ? Uri.parse(t.url).toFilePath() : t.url)
      : t.url;

  void _load() {
    // 显式 clear+addAll+refresh（clear 非同步实锤，assignAll 清空场景不可靠）
    final entries = GStorage.musicLocal.toMap().values
        .whereType<Map>()
        .map(MusicTrack.fromJson)
        .toList()
      ..sort((a, b) =>
          a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    tracks
      ..clear()
      ..addAll(entries)
      ..refresh();
  }

  /// 写入单轨（导入/下载落盘登记共用），已存在覆盖更新
  Future<void> put(MusicTrack track) async {
    await GStorage.musicLocal.put(track.id, track.toJson());
    _load();
  }

  /// 批量导入（雷达勾选导入用），返回实际写入条数
  Future<int> putAll(List<MusicTrack> list) async {
    for (final t in list) {
      await GStorage.musicLocal.put(t.id, t.toJson());
    }
    if (list.isNotEmpty) _load();
    return list.length;
  }

  Future<void> removeById(String id) async {
    if (!GStorage.musicLocal.containsKey(id)) return;
    await GStorage.musicLocal.delete(id);
    _load();
  }

  /// 是否已入库（雷达去重与结果页过滤用）
  bool has(String id) => GStorage.musicLocal.containsKey(id);

  /// v2 对账扫描（升级篇 §9.6）：①盒权威——存量逐条 existsSync 剔除失效
  /// （雷达轨与下载轨一视同仁）；②主目录浅扫（不递归）补录新文件，同目录
  /// 同名 .lrc 随轨读入（验收清单 4）。返回 (剔除数, 补录数)。
  /// 权限缺失 → toast + 不动盒（扫描零写入原则）。
  Future<(int, int)> scan() async {
    if (scanning.value) return (0, 0);
    scanning.value = true;
    try {
      final err = await StoragePermission.ensureCompatible();
      if (err != null) {
        SmartDialog.showToast(err);
        return (0, 0);
      }
      var removed = 0;
      for (final t in List<MusicTrack>.of(tracks)) {
        if (!File(pathOf(t)).existsSync()) {
          await GStorage.musicLocal.delete(t.id);
          removed++;
        }
      }
      if (removed > 0) _load();

      final dirPath = dir.value;
      var added = 0;
      if (dirPath.isNotEmpty) {
        final d = Directory(dirPath);
        if (!d.existsSync()) d.createSync(recursive: true);
        // 强杀残留的 .part 半截孤儿清理（升级篇 §5.5「半截文件删除」：
        // .part 本就不入白名单，这里兜底删除不堆积）
        for (final e in d.listSync()) {
          if (e is File && e.path.endsWith('.part')) {
            try {
              e.deleteSync();
            } catch (_) {}
          }
        }
        for (final e in d.listSync()) {
          if (e is! File) continue;
          final ext = p.extension(e.path).replaceFirst('.', '').toLowerCase();
          if (!kMusicAudioExt.contains(ext)) continue;
          final url = Uri.file(e.path).toString();
          final id = musicTrackId(url);
          if (GStorage.musicLocal.containsKey(id)) continue;
          final (title, artist) = parseLocalMusicName(p.basename(e.path));
          await GStorage.musicLocal.put(
            id,
            MusicTrack(
              id: id,
              url: url,
              title: title,
              artist: artist,
              audioExt: ext,
              siteName: '本地',
              lrc: _readSiblingLrc(e.path),
            ).toJson(),
          );
          added++;
        }
        if (added > 0) _load();
      }
      lastScanAt = DateTime.now();
      debugPrint('[DSDEBUG] local_music scan: -$removed +$added '
          'dir=$dirPath total=${tracks.length}');
      return (removed, added);
    } catch (e) {
      debugPrint('[DSDEBUG] local_music scan error: $e');
      SmartDialog.showToast('本地扫描失败：$e');
      return (0, 0);
    } finally {
      scanning.value = false;
    }
  }

  /// 同目录同名 .lrc 歌词随轨恢复（下载服务同写约定）；读失败忽略
  static String _readSiblingLrc(String audioPath) {
    final lrcPath = '${p.withoutExtension(audioPath)}.lrc';
    try {
      final f = File(lrcPath);
      return f.existsSync() ? f.readAsStringSync() : '';
    } catch (_) {
      return '';
    }
  }
}
