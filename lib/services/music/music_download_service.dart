import 'dart:async' show unawaited;
import 'dart:io' show Directory, File;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;

/// 下载任务态（会话态不持久化：done/failed 重启即弃，事实源=目录）
enum MusicDownloadStatus { queued, downloading, done, failed }

/// 单曲下载任务（升级篇 §5.1；不可变，变更经 [_mutate] 整体替换触发 Rx 刷新）
class MusicDownloadTask {
  /// = track.id（url md5，入队幂等键）
  final String key;
  final String title;
  final String artist;
  final String url;
  final Map<String, String> headers;

  /// 音频后缀（落盘扩展名）
  final String ext;

  /// 歌词原文（非空时落盘 <同名>.lrc）
  final String lrc;
  final MusicDownloadStatus status;

  /// 字节计数；total<=0 = 未知大小（进度条转圈态）
  final int received;
  final int total;
  final String error;
  final CancelToken? cancelToken;

  const MusicDownloadTask({
    required this.key,
    required this.title,
    required this.artist,
    required this.url,
    this.headers = const {},
    required this.ext,
    this.lrc = '',
    this.status = MusicDownloadStatus.queued,
    this.received = 0,
    this.total = 0,
    this.error = '',
    this.cancelToken,
  });

  MusicDownloadTask copyWith({
    MusicDownloadStatus? status,
    int? received,
    int? total,
    String? error,
    CancelToken? cancelToken,
  }) =>
      MusicDownloadTask(
        key: key,
        title: title,
        artist: artist,
        url: url,
        headers: headers,
        ext: ext,
        lrc: lrc,
        status: status ?? this.status,
        received: received ?? this.received,
        total: total ?? this.total,
        error: error ?? this.error,
        cancelToken: cancelToken ?? this.cancelToken,
      );
}

/// 下载文件名（升级篇 §5.2，纯函数）：artist 非空 →「artist - title」，
/// 非法字符 `\/:*?"<>|` 与控制符 → `_`，尾空白/点去净（Windows 目录语义）。
/// 重名不同后缀天然共存（文件名含 .ext）。
String downloadFileName({
  required String title,
  required String artist,
  required String ext,
}) {
  final a = artist.trim();
  final t = title.trim();
  final base = a.isNotEmpty ? '$a - $t' : t;
  final sanitized =
      base.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
  final clean = sanitized.replaceAll(RegExp(r'[\s.]+$'), '');
  return '$clean.$ext';
}

/// 任务进度派生（UI 图标与 sheet 进度条共用）：null = 未知大小（转圈态）
double? downloadProgressOf(MusicDownloadTask t) =>
    t.total > 0 ? (t.received / t.total).clamp(0.0, 1.0) : null;

/// 收藏直链下载落盘（升级篇 §五）：串行队列并发 1（NovelDownloadService 模式
/// 裁剪版），dio.download 整文件下载（无断点续传，音频 3-10MB 级）。
/// 落盘目录 = LocalMusicService 主目录（Pref.musicLocalDir 同键双义）；
/// 完成后自动触发一次本地扫描（下载 → 本地分区可见闭环）。
class MusicDownloadService extends GetxService {
  static MusicDownloadService get to => Get.find();

  /// UI 订阅源（key = track.id）
  final tasks = RxMap<String, MusicDownloadTask>();

  final List<String> _queue = [];
  int _running = 0;

  /// 独立 Dio：T4Request 全局实例带 responseDecoder（utf8 化响应体），
  /// 二进制音频落盘禁走（py 源下载同坑）
  final _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(minutes: 10),
  ));

  MusicDownloadTask? taskOf(String trackId) => tasks[trackId];

  /// 入队（已存在任务任意态幂等静默跳过——批量下载链防 toast 刷屏）；
  /// 权限缺失 toast + 终止
  Future<void> enqueue(MusicTrack track) async {
    if (tasks.containsKey(track.id)) return;
    if (!track.canFavorite) {
      SmartDialog.showToast('仅已解析音频直链可下载');
      return;
    }
    // 仅 WiFi 下载：移动数据下不入队（设置页开关，Pref 持久化）
    if (Pref.musicDownloadWifiOnly) {
      final net = await Connectivity().checkConnectivity();
      if (!net.contains(ConnectivityResult.wifi) &&
          !net.contains(ConnectivityResult.ethernet)) {
        SmartDialog.showToast('已开启仅 WiFi 下载，当前不是 WiFi，未加入下载');
        return;
      }
    }
    final err = await StoragePermission.ensureCompatible();
    if (err != null) {
      SmartDialog.showToast(err);
      return;
    }
    tasks[track.id] = MusicDownloadTask(
      key: track.id,
      title: track.title,
      artist: track.artist,
      url: track.url,
      headers: track.headers,
      ext: track.audioExt,
      lrc: track.lrc,
    );
    _queue.add(track.id);
    unawaited(_pump());
  }

  /// 取消（下载中）/移除（任意态）；下载中先 cancelToken 中断
  void cancel(String key) {
    final task = tasks[key];
    if (task == null) return;
    final token = task.cancelToken;
    if (task.status == MusicDownloadStatus.downloading && token != null) {
      token.cancel();
      // _run 的 cancel 分支负责移除任务与半截文件清理
      return;
    }
    _queue.remove(key);
    tasks.remove(key);
  }

  /// 失败重试（移除旧任务后重新入队原参数）
  Future<void> retry(String key) async {
    final task = tasks[key];
    if (task == null || task.status != MusicDownloadStatus.failed) return;
    tasks.remove(key);
    await enqueue(MusicTrack(
      id: task.key,
      url: task.url,
      headers: task.headers,
      title: task.title,
      artist: task.artist,
      audioExt: task.ext,
      lrc: task.lrc,
    ));
  }

  void clearFinished() {
    tasks.removeWhere((_, t) =>
        t.status == MusicDownloadStatus.done ||
        t.status == MusicDownloadStatus.failed);
  }

  void _mutate(String key, MusicDownloadTask task) => tasks[key] = task;

  /// 下载泵：同时任务数取设置页 Pref.musicDownloadConcurrency（1~3，
  /// 默认 1 = 旧串行语义）；改大后下次入队即按新并发补位
  Future<void> _pump() async {
    while (_queue.isNotEmpty &&
        _running < Pref.musicDownloadConcurrency) {
      final key = _queue.removeAt(0);
      final task = tasks[key];
      if (task == null) continue; // 已被取消/移除
      _running++;
      unawaited(_run(task).whenComplete(() {
        _running--;
        unawaited(_pump());
      }));
    }
  }

  Future<void> _run(MusicDownloadTask task) async {
    final dirPath = LocalMusicService.to.dir.value;
    if (dirPath.isEmpty) {
      _mutate(task.key,
          task.copyWith(status: MusicDownloadStatus.failed, error: '下载目录未就绪'));
      return;
    }
    final dir = Directory(dirPath);
    if (!dir.existsSync()) {
      try {
        dir.createSync(recursive: true);
      } catch (e) {
        _mutate(task.key,
            task.copyWith(status: MusicDownloadStatus.failed, error: '$e'));
        return;
      }
    }
    final savePath = p.join(
        dirPath,
        downloadFileName(
            title: task.title, artist: task.artist, ext: task.ext));
    // 半截文件防护（升级篇 §5.5「重启无半截文件」）：先落 .part 中转——
    // .part 不在 kMusicAudioExt 白名单，强杀残留永远不会被 scan 收录成
    // 损坏轨；下载完成后冲突复查再 rename 成真名
    final tmpPath = '$savePath.part';
    // 冲突策略（升级篇 §5.2）：存在即跳过并直接标 done（同 url md5 幂等层
    // 的第二道保险；同名不同源以先到者为准，不造 (1) 副本）
    final existing = File(savePath);
    if (existing.existsSync()) {
      _mutate(task.key, task.copyWith(
        status: MusicDownloadStatus.done,
        received: existing.lengthSync(),
        total: existing.lengthSync(),
      ));
      return;
    }
    final token = CancelToken();
    _mutate(task.key, task.copyWith(
      status: MusicDownloadStatus.downloading,
      cancelToken: token,
    ));
    try {
      await _dio.download(
        task.url,
        tmpPath,
        options: Options(headers: task.headers.isEmpty ? null : task.headers),
        onReceiveProgress: (received, total) {
          final cur = tasks[task.key];
          if (cur != null) {
            _mutate(task.key, cur.copyWith(received: received, total: total));
          }
        },
        cancelToken: token,
      );
      // 歌词同写（utf8）
      final lrc = task.lrc;
      if (lrc.isNotEmpty) {
        try {
          File('${p.withoutExtension(savePath)}.lrc').writeAsStringSync(lrc);
        } catch (_) {}
      }
      File(tmpPath).renameSync(savePath);
      _mutate(task.key, task.copyWith(status: MusicDownloadStatus.done));
      // 闭环：落盘即入库 + 自动触发一次扫描（§5.1 完成语义）
      unawaited(LocalMusicService.to.scan());
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) {
        _deletePartial(tmpPath);
        tasks.remove(task.key);
        return;
      }
      _deletePartial(tmpPath);
      _mutate(task.key, task.copyWith(
        status: MusicDownloadStatus.failed,
        error: e.message ?? e.type.name,
      ));
    } catch (e) {
      _deletePartial(tmpPath);
      _mutate(task.key,
          task.copyWith(status: MusicDownloadStatus.failed, error: '$e'));
    }
  }

  void _deletePartial(String savePath) {
    try {
      final f = File(savePath);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  @override
  void onClose() {
    // 下载随进程死（无前台服务，§5.5）：中断全部在途任务并清半截文件
    for (final t in tasks.values) {
      if (t.status == MusicDownloadStatus.downloading) {
        t.cancelToken?.cancel();
      }
    }
    _dio.close();
    super.onClose();
  }

  static void logSummary() {
    final s = MusicDownloadService.to;
    debugPrint('[DSDEBUG] music_download: tasks=${s.tasks.length} '
        'queued=${s.tasks.values.where((t) => t.status == MusicDownloadStatus.queued).length} '
        'downloading=${s.tasks.values.where((t) => t.status == MusicDownloadStatus.downloading).length} '
        'done=${s.tasks.values.where((t) => t.status == MusicDownloadStatus.done).length} '
        'failed=${s.tasks.values.where((t) => t.status == MusicDownloadStatus.failed).length}');
  }
}
