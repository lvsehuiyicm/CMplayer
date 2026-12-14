import 'dart:async' show unawaited;

import 'package:audio_service/audio_service.dart' as mas;

import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_track.dart';

/// audio_service BaseAudioHandler（docs/music/MUSIC-PLAYER-DESIGN.md §四）：
/// 发布 MediaItem/queue/playbackState → 系统渲染通知栏 MediaStyle 与锁屏
/// MediaSession；系统控键（通知栏/锁屏/耳机线控/蓝牙）回调转发
/// MusicController。UI 状态只经 [publishTrack]/[publishProgress] 推入。
class MusicMediaHandler extends mas.BaseAudioHandler with mas.SeekHandler {
  MusicMediaHandler();

  static MusicMediaHandler? instance;

  /// main() AudioService.init 创建后回填（锁屏/通知只对 Android 生效）
  static void attach(MusicMediaHandler handler) => instance = handler;

  @override
  Future<void> play() async =>
      unawaited(MusicController.to.resumeFromSystem());

  @override
  Future<void> pause() async => unawaited(MusicController.to.pause());

  @override
  Future<void> skipToNext() async =>
      unawaited(MusicController.to.playNext(fromSystem: true));

  @override
  Future<void> skipToPrevious() async =>
      unawaited(MusicController.to.playPrev(fromSystem: true));

  @override
  Future<void> seek(Duration position) async =>
      unawaited(MusicController.to.seek(position));

  @override
  Future<void> stop() async => unawaited(MusicController.to.stopAndClear());

  // ===== 状态发布（MusicController 单向推送）=====

  /// 切轨/播放态变化：重发 MediaItem + playbackState + queue。
  /// [artPath] = 海报本地缓存文件路径（T4ImageCache.fetchFile 落盘，设计 §八：
  /// 系统通知不拉网络图）；null = 无封面
  void publishTrack({
    required MusicTrack? track,
    required bool playing,
    required bool buffering,
    required int positionMs,
    required int durationMs,
    String? artPath,
  }) {
    if (track == null || track.url.isEmpty) return;
    mediaItem.add(mas.MediaItem(
      // id 必填且需 URI 形态：音频直链
      id: track.url,
      title: track.title,
      artist: track.artist.isEmpty ? 'DsPlayer' : track.artist,
      album: 'DsPlayer',
      duration: durationMs > 0 ? Duration(milliseconds: durationMs) : null,
      artUri: (artPath != null && artPath.isNotEmpty)
          ? Uri.tryParse('file://$artPath')
          : null,
    ));
    // queue 元数据：锁屏/穿戴设备队列预览
    queue.add([
      for (final t in MusicController.to.queue)
        mas.MediaItem(
          id: t.url,
          title: t.title,
          artist: t.artist.isEmpty ? 'DsPlayer' : t.artist,
          album: 'DsPlayer',
        ),
    ]);
    publishProgress(
      playing: playing,
      buffering: buffering,
      positionMs: positionMs,
      durationMs: durationMs,
    );
  }

  /// 进度/播放态变化（节流推送）
  void publishProgress({
    required bool playing,
    required bool buffering,
    required int positionMs,
    required int durationMs,
  }) {
    playbackState.add(mas.PlaybackState(
      controls: [
        mas.MediaControl.skipToPrevious,
        playing ? mas.MediaControl.pause : mas.MediaControl.play,
        mas.MediaControl.skipToNext,
        mas.MediaControl.stop,
      ],
      systemActions: const {mas.MediaAction.seek},
      processingState: buffering
          ? mas.AudioProcessingState.buffering
          : mas.AudioProcessingState.ready,
      playing: playing,
      updatePosition: Duration(milliseconds: positionMs),
      bufferedPosition: Duration(milliseconds: positionMs),
      speed: 1.0,
    ));
  }

  /// 队列清空/退出：撤通知
  void publishStopped() {
    mediaItem.add(null);
    queue.add([]);
    playbackState.add(mas.PlaybackState(
      processingState: mas.AudioProcessingState.idle,
      playing: false,
    ));
  }

  /// 停 audio_service 前台服务并撤通知（app 退出/清队列收尾）：前台服务
  /// 会把进程拉住不退——实测连按返回退出后音乐仍在播、通知残留。
  /// 0.18 中静态 stop() 虽标弃用，仍是唯一可靠的服务停止入口：
  /// AudioHandler.stop 已被本类 override 成业务清理（stopAndClear），
  /// 走它会无限递归，不可用
  Future<void> stopService() async {
    try {
      // ignore: deprecated_member_use
      await mas.AudioService.stop();
    } catch (_) {
      // 桌面无插件注册/服务未起：静默
    }
  }
}
