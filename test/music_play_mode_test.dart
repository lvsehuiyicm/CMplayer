import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/services/music/music_queue.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pro 0.0.3：音乐播放方式四种（顺序/列表循环/单曲循环/随机），
/// xu 2026-12-14 实锤「只能随机播放」后的契约锁定。
MusicTrack _t(String id) => MusicTrack(id: id, url: 'file:///$id.mp3', title: id);

void main() {
  group('musicCycleMode 四档环', () {
    test('顺序→列表循环→单曲循环→随机→顺序', () {
      var s = musicCycleMode(PlayRepeatMode.sequence, false);
      expect(s.mode, PlayRepeatMode.listLoop);
      expect(s.shuffle, isFalse);
      s = musicCycleMode(s.mode, s.shuffle);
      expect(s.mode, PlayRepeatMode.oneLoop);
      expect(s.shuffle, isFalse);
      s = musicCycleMode(s.mode, s.shuffle);
      expect(s.shuffle, isTrue);
      s = musicCycleMode(s.mode, s.shuffle);
      expect(s.mode, PlayRepeatMode.sequence);
      expect(s.shuffle, isFalse);
    });

    test('旧持久化 stop 按顺序起环', () {
      final s = musicCycleMode(PlayRepeatMode.stop, false);
      expect(s.mode, PlayRepeatMode.listLoop);
      expect(s.shuffle, isFalse);
    });
  });

  group('MusicQueue 播完推进', () {
    final tracks = [_t('a'), _t('b'), _t('c')];

    test('顺序播放到队尾停', () {
      final q = MusicQueue(
          tracks: List.of(tracks), index: 1, mode: PlayRepeatMode.sequence);
      expect(q.nextAfterComplete(), 2);
      q.index = 2;
      expect(q.nextAfterComplete(), isNull);
    });

    test('列表循环回绕', () {
      final q = MusicQueue(
          tracks: List.of(tracks), index: 2, mode: PlayRepeatMode.listLoop);
      expect(q.nextAfterComplete(), 0);
    });

    test('单曲循环停在当前', () {
      final q = MusicQueue(
          tracks: List.of(tracks), index: 1, mode: PlayRepeatMode.oneLoop);
      expect(q.nextAfterComplete(), 1);
    });

    test('随机推进不越界且手动上下首走随机序', () {
      final q = MusicQueue(tracks: List.of(tracks), index: 0, shuffle: true);
      for (var i = 0; i < 6; i++) {
        final n = q.nextAfterComplete();
        expect(n, inInclusiveRange(0, 2));
        q.index = n!;
      }
      expect(q.nextManual(), inInclusiveRange(0, 2));
      expect(q.prevManual(), inInclusiveRange(0, 2));
    });
  });
}
