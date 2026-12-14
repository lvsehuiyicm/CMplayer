import 'dart:async' show StreamController, StreamSubscription, Timer, unawaited;

import 'package:audio_session/audio_session.dart';
import 'package:just_audio/just_audio.dart' as ja;
import 'package:ds_player/http/browser_ua.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, defaultTargetPlatform, TargetPlatform;
import 'package:media_kit/media_kit.dart' show Media, Player;

/// 播放核心抽象（docs/music/MUSIC-PLAYER-DESIGN.md §四）：
/// Android = [AndroidMusicCore]（just_audio，audio_service 托管后台）；
/// 桌面 = [DesktopMusicCore]（media_kit 主 isolate 降级，无通知栏/锁屏）。
///
/// core 只负责「装载一条轨道并驱动播放」；队列/循环/懒解析全部在
/// MusicController。引擎事件经 [events] 单通道上抛。
sealed class MusicCoreEvent {
  const MusicCoreEvent();
}

class MusicCorePlaying extends MusicCoreEvent {
  const MusicCorePlaying();
}

class MusicCorePaused extends MusicCoreEvent {
  const MusicCorePaused();
}

class MusicCoreBuffering extends MusicCoreEvent {
  const MusicCoreBuffering();
}

class MusicCoreCompleted extends MusicCoreEvent {
  const MusicCoreCompleted();
}

class MusicCoreError extends MusicCoreEvent {
  final String message;
  const MusicCoreError(this.message);
}

class MusicCoreDuration extends MusicCoreEvent {
  final int ms;
  const MusicCoreDuration(this.ms);
}

/// 进度事件（core 内已节流，controller 直接写 Rx）
class MusicCorePosition extends MusicCoreEvent {
  final int ms;
  const MusicCorePosition(this.ms);
}

abstract class MusicCore {
  final _events = StreamController<MusicCoreEvent>.broadcast();

  /// 引擎事件流（broadcast：controller 与媒体处理器可同时订阅）
  Stream<MusicCoreEvent> get events => _events.stream;

  /// 装载轨道（含 headers）；[initialPosition] 续播起点
  Future<void> load(MusicTrack track,
      {bool autoplay = true, Duration? initialPosition});

  Future<void> play();

  Future<void> pause();

  Future<void> seek(Duration position);

  /// 软音量 0~1（定时关闭淡出用；不碰系统媒体音量）
  Future<void> setVolume(double volume);

  /// 释放当前轨道（清引擎），保留 core 实例
  Future<void> stop();

  Future<void> dispose();

  void emit(MusicCoreEvent e) => _events.add(e);

  /// 进度流节流（Rx 高频写入会让 Obx 重建过频；500ms 足够进度条平滑）
  StreamSubscription<int> listenPosition(
    Stream<int> source,
    void Function(int ms) onData,
  ) {
    var last = 0;
    Timer? timer;
    var pending = 0;
    return source.listen((ms) {
      pending = ms;
      if (timer != null) return;
      timer = Timer(const Duration(milliseconds: 500), () {
        timer = null;
        if (pending != last) {
          last = pending;
          onData(pending);
        }
      });
    });
  }

  static MusicCore create() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return AndroidMusicCore();
    }
    return DesktopMusicCore();
  }
}

/// Android：just_audio（media3 Exo 内核）。audio_service 前台服务保活；
/// 耳机拔出（becomingNoisy）自动暂停；音频焦点为全局 audio_session music()。
class AndroidMusicCore extends MusicCore {
  final ja.AudioPlayer _player = ja.AudioPlayer();
  final List<StreamSubscription> _subs = [];
  // 审计 B：泄漏修复——becomingNoisy 订阅独立保存，dispose 时取消
  StreamSubscription? _noisySub;
  bool _disposed = false;
  // completed 态在 just_audio 会残留到下一次 setAudioSource，期间 playing
  // 任何翻转（焦点中断 begin/end、拔耳机）都会重发 (playing, completed) 组合——
  // 一次播完只许发一次 Completed，否则 controller 连播状态机重入跳歌
  bool _completedFired = false;
  // load 代际：stop() 作废在途轮——弱网 setAudioSource 可能挂死被上层 20s
  // 超时掐引擎后仍在后台飞，完成时不得再触发 play（防串音，2026-10-11）
  int _loadSeq = 0;

  AndroidMusicCore() {
    _subs.addAll([
      _player.playerStateStream.listen((state) {
        if (_disposed) return;
        if (state.processingState == ja.ProcessingState.completed) {
          if (!_completedFired) {
            _completedFired = true;
            emit(const MusicCoreCompleted());
          }
        } else {
          _completedFired = false;
          if (state.playing) {
            emit(state.processingState == ja.ProcessingState.buffering
                ? const MusicCoreBuffering()
                : const MusicCorePlaying());
          } else {
            emit(const MusicCorePaused());
          }
        }
      }),
      _player.durationStream.listen((d) {
        if (!_disposed && d != null) emit(MusicCoreDuration(d.inMilliseconds));
      }),
      listenPosition(_player.positionStream.map((p) => p.inMilliseconds),
          (ms) {
        if (!_disposed) emit(MusicCorePosition(ms));
      }),
      _player.errorStream.listen((e) {
        if (!_disposed) emit(MusicCoreError('(${e.code}) ${e.message}'));
      }),
    ]);
    // 耳机拔出自动暂停（audio_session 全局监听只管视频内核，此处管音乐）
    // 审计 B：泄漏修复——订阅保存到 _noisySub，随 dispose 取消
    unawaited(AudioSession.instance.then((s) {
      _noisySub = s.becomingNoisyEventStream.listen((_) {
        if (!_disposed) unawaited(pause());
      });
    }).catchError((_) {}));
  }

  @override
  Future<void> load(MusicTrack track,
      {bool autoplay = true, Duration? initialPosition}) async {
    final seq = ++_loadSeq;
    // 本地 file:// 轨（升级篇 §4.2）：just_audio 官方本地文件通道，
    // 剥 scheme 得纯路径，无 headers；裸路径（非标准源）直接原串
    final localPath = track.isLocal
        ? (track.url.startsWith('file://')
            ? Uri.parse(track.url).toFilePath()
            : track.url)
        : null;
    final src = localPath != null
        ? ja.AudioSource.file(localPath)
        : ja.AudioSource.uri(Uri.parse(track.url), headers: track.headers);
    await _player.setAudioSource(src, initialPosition: initialPosition);
    if (seq != _loadSeq) return; // 本轮已被 stop/新一轮 load 作废
    if (autoplay) {
      // just_audio 的 play() 返回「播完/暂停/停止」Future 而非「已起播」信号
      //——await 它会让上层 20s 起播超时把任何长过 20s 的歌误判「起播超时」
      //（2026-10-11 实锤：有声音在播仍提示失败）。load 到此即返回（起播期
      // 结束），起播/播放期错误由 errorStream 事件通道上报（_engineReady 已可信）
      unawaited(_player.play().catchError((Object e) {
        debugPrint('[DSDEBUG] music play error: $e');
      }));
    }
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> setVolume(double volume) =>
      _player.setVolume(volume.clamp(0.0, 1.0));

  @override
  Future<void> stop() {
    _loadSeq++; // 作废在途 load 轮：挂着的 setAudioSource 完成后不得再 play
    return _player.stop();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _loadSeq++; // 在途 load 的 play 回调一并作废
    for (final s in _subs) {
      await s.cancel();
    }
    // 审计 B：泄漏修复——异步 then 里才创建的订阅可能尚未存在，可空安全取消
    await _noisySub?.cancel();
    await _player.dispose();
    unawaited(_events.close());
  }
}

/// 桌面（Windows）：media_kit 主 isolate 直接驱动（设计 §三「Windows 冻结项，
/// 只保底」）——可后台出声、应用内控制完整，无系统通知栏/锁屏集成。
class DesktopMusicCore extends MusicCore {
  Player? _player;
  final List<StreamSubscription> _subs = [];
  Timer? _posTimer;
  bool _disposed = false;

  /// fork Player 无无名构造：静态 create 工厂（等初始化完成）
  Future<Player> get _p async => _player ??= await Player.create();

  @override
  Future<void> load(MusicTrack track,
      {bool autoplay = true, Duration? initialPosition}) async {
    final p = await _p;
    // 审计 B：泄漏修复——Player 实例终身唯一（_player ??=），流订阅不随 load
    // 失效；每次切歌重复 addAll 会叠加 4 条旧订阅（事件重复发射），只建一次
    if (_subs.isEmpty) {
      _subs.addAll([
      p.stream.playing.listen((playing) {
        if (!_disposed) {
          emit(playing ? const MusicCorePlaying() : const MusicCorePaused());
        }
      }),
      p.stream.completed.listen((completed) {
        if (!_disposed && completed) emit(const MusicCoreCompleted());
      }),
      p.stream.duration.listen((d) {
        if (!_disposed) emit(MusicCoreDuration(d.inMilliseconds));
      }),
      p.stream.error.listen((msg) {
        if (!_disposed && msg.isNotEmpty) emit(MusicCoreError(msg));
      }),
      ]);
    }
    // fork NativePlayer 无 positionStream，500ms 轮询（听歌精度足够）
    // 审计 B：泄漏修复——load 反复调用不能覆盖旧 timer 不 cancel（漂移泄漏），
    // 首次创建后复用
    _posTimer ??= Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_disposed) return;
      emit(MusicCorePosition(p.state.position.inMilliseconds));
    });
    // 本地 file:// 轨（升级篇 §4.2）：libmpv 原生支持本地路径，剥 scheme
    // 得纯路径（裸路径原样即纯路径），跳过 setMediaHeader 注入
    if (track.isLocal) {
      final path = track.url.startsWith('file://')
          ? Uri.parse(track.url).toFilePath()
          : track.url;
      await p.open(
        Media(path, start: initialPosition),
        play: autoplay,
      );
      return;
    }
    // 本 fork 的 Media 不带 httpHeaders，经 setMediaHeader 注入
    // （同播放内核的做法：UA 剥离合并进单独参数，
    // fork 的 setHeader 断言禁止 headers 携带 user-agent）
    final headers = Map<String, String>.of(track.headers)
      ..remove('user-agent')
      ..remove('User-Agent')
      ..remove('USER-AGENT');
    final ua = track.headers['user-agent'] ??
        track.headers['User-Agent'] ??
        track.headers['USER-AGENT'] ??
        BrowserUa.winShort;
    p.setMediaHeader(
      userAgent: ua,
      headers: headers.isEmpty ? null : headers,
    );
    await p.open(
      Media(track.url, start: initialPosition),
      play: autoplay,
    );
  }

  @override
  Future<void> play() async => (await _p).play();

  @override
  Future<void> pause() async => (await _p).pause();

  @override
  Future<void> seek(Duration position) async => (await _p).seek(position);

  @override
  Future<void> setVolume(double volume) async {
    // media_kit 软音量走 mpv volume 属性（0~100，同 mpv 内核桌面口径）
    (await _p).setProperty(
        'volume', (volume.clamp(0.0, 1.0) * 100).toString());
  }

  @override
  Future<void> stop() async {
    _posTimer?.cancel();
    _posTimer = null;
    await (await _p).stop();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _posTimer?.cancel();
    for (final s in _subs) {
      await s.cancel();
    }
    await (await _p).dispose();
    unawaited(_events.close());
  }
}
