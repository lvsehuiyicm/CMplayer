import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pro 0.0.5 音乐补齐：自建歌单/播放历史持久化契约——
/// LxMusicInfo 全量往返（含 raw 解析素材），回来即可再解析重播。
void main() {
  const info = LxMusicInfo(
    source: LxPlatform.tx,
    songmid: '0039MnYb0qxYhV',
    name: '晴天',
    singer: '周杰伦',
    albumName: '叶惠美',
    albumId: '123',
    albumMid: '000MkMni19ClKG',
    interval: '04:29',
    durationSec: 269,
    img: 'https://example.com/cover.jpg',
    qualitys: ['128k', '320k', 'flac'],
    raw: {
      'songId': 97773,
      'strMediaMid': '003OUlho2HcRHC',
      'albumMid': '000MkMni19ClKG',
    },
  );

  group('LxMusicInfo 持久化往返', () {
    test('JSON 编解码后字段与 raw 不丢', () {
      final encoded = JsonUtils.encode(info.toJson());
      final decoded = JsonUtils.parseMap(encoded)!;
      final back = LxMusicInfo.fromJson(decoded);
      expect(back.source, info.source);
      expect(back.songmid, info.songmid);
      expect(back.name, info.name);
      expect(back.singer, info.singer);
      expect(back.albumName, info.albumName);
      expect(back.albumMid, info.albumMid);
      expect(back.durationSec, info.durationSec);
      expect(back.img, info.img);
      expect(back.qualitys, info.qualitys);
      expect(back.raw['strMediaMid'], '003OUlho2HcRHC');
      expect(back.raw['songId'], 97773);
      expect(back.dedupeKey, 'tx:0039MnYb0qxYhV');
    });

    test('缺字段容忍（旧数据/手改 JSON 不崩）', () {
      final back = LxMusicInfo.fromJson(const {'source': 'kw'});
      expect(back.songmid, '');
      expect(back.qualitys, isEmpty);
      expect(back.raw, isEmpty);
    });
  });

  group('UserPlaylist 往返', () {
    test('歌单名与歌曲列表不丢，封面取首首有图歌', () {
      final playlist = UserPlaylist(
        id: 'pl_1',
        name: '我喜欢的',
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        songs: const [info],
      );
      final back = UserPlaylist.fromJson(
          JsonUtils.parseMap(JsonUtils.encode(playlist.toJson()))!);
      expect(back.id, 'pl_1');
      expect(back.name, '我喜欢的');
      expect(back.songs.length, 1);
      expect(back.songs.first.dedupeKey, info.dedupeKey);
      expect(back.cover, info.img);
    });
  });

  group('MusicHistoryEntry 往返', () {
    test('洛雪轨只存 lx（重播重新解析，不存易失效直链）', () {
      final entry = MusicHistoryEntry(
        key: 'lx:${info.dedupeKey}',
        title: info.name,
        artist: info.singer,
        cover: info.img,
        playedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        lx: info,
      );
      final back = MusicHistoryEntry.fromJson(
          JsonUtils.parseMap(JsonUtils.encode(entry.toJson()))!);
      expect(back.isLx, isTrue);
      expect(back.lx!.songmid, info.songmid);
      expect(back.track, isNull);
    });

    test('本地轨存轨道本体（file 路径原样重播）', () {
      final track = MusicTrack(
        id: 'local1',
        url: 'file:///storage/emulated/0/Music/a.mp3',
        title: '本地歌',
        artist: '本地音乐',
        audioExt: 'mp3',
      );
      final entry = MusicHistoryEntry(
        key: 'url:local1',
        title: track.title,
        artist: track.artist,
        playedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        track: track,
      );
      final back = MusicHistoryEntry.fromJson(
          JsonUtils.parseMap(JsonUtils.encode(entry.toJson()))!);
      expect(back.isLx, isFalse);
      expect(back.track!.url, track.url);
      expect(back.track!.isLocal, isTrue);
    });
  });
}
