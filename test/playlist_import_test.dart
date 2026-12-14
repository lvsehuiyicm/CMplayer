import 'package:ds_player/services/music/lx_chart_service.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/services/music/playlist_import.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pro 0.0.10 歌单导入/导出契约：本应用格式往返、常见外来
/// 形态（LX 导出/备份、裸数组、字段别名）、网络歌单链接解析。
void main() {
  const info = LxMusicInfo(
    source: LxPlatform.wy,
    songmid: '123456',
    name: '晴天',
    singer: '周杰伦',
    albumName: '叶惠美',
    interval: '04:29',
    durationSec: 269,
    img: 'https://example.com/cover.jpg',
    qualitys: ['128k', 'flac'],
  );

  group('导出往返', () {
    test('本应用格式导出再导入字段不丢', () {
      final text = PlaylistImport.exportJson(
        name: '我的歌单',
        description: '睡前听',
        songs: const [info],
      );
      final result = PlaylistImport.parse(text);
      expect(result.playlists.length, 1);
      expect(result.playlists.first.name, '我的歌单');
      expect(result.playlists.first.description, '睡前听');
      expect(result.playlists.first.songs.first.dedupeKey, 'wy:123456');
      expect(result.skipped, 0);
    });

    test('UserPlaylist 描述往返，旧数据无描述回落空串', () {
      final playlist = UserPlaylist(
        id: 'pl_1',
        name: '夜跑',
        description: '节奏强的',
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        songs: const [info],
      );
      final back = UserPlaylist.fromJson(
        JsonUtils.parseMap(JsonUtils.encode(playlist.toJson()))!,
      );
      expect(back.description, '节奏强的');
      final legacy = UserPlaylist.fromJson(const {
        'id': 'pl_2',
        'name': '旧歌单',
        'songs': <Object?>[],
      });
      expect(legacy.description, '');
    });
  });

  group('外来形态', () {
    test('LX 歌单导出 {name, list} + types 音质', () {
      final result = PlaylistImport.parse(
        '{"name":"LX歌单","list":[{"name":"稻香","singer":"周杰伦",'
        '"source":"tx","songmid":"003aAYrm3GE0Ac","albumName":"魔杰座",'
        '"interval":"03:43","img":"https://example.com/a.jpg",'
        '"types":[{"type":"128k"},{"type":"flac"}],'
        '"strMediaMid":"003aAYrm3GE0Ac"}]}',
      );
      final song = result.playlists.first.songs.first;
      expect(result.playlists.first.name, 'LX歌单');
      expect(song.source, LxPlatform.tx);
      expect(song.qualitys, ['128k', 'flac']);
      expect(song.raw['strMediaMid'], '003aAYrm3GE0Ac');
    });

    test('LX 备份 {playList:[...]} 多歌单全导', () {
      final result = PlaylistImport.parse(
        '{"playList":['
        '{"name":"一","list":[{"name":"a","singer":"x","source":"kw",'
        '"songmid":"111"}]},'
        '{"name":"二","list":[{"name":"b","singer":"y","source":"kg",'
        '"songmid":"ABC"}]}]}',
      );
      expect(result.playlists.length, 2);
      expect(result.playlists[1].songs.first.raw['hash'], 'ABC');
    });

    test('裸歌曲数组 + 字段别名 + 无平台条目跳过计数', () {
      final result = PlaylistImport.parse(
        '[{"title":"夜曲","artist":"周杰伦","platform":"netease",'
        '"id":185811,"cover":"https://example.com/b.jpg","duration":226},'
        '{"title":"本地歌","artist":"佚名","id":"file1"}]',
        fallbackName: '文件歌单',
      );
      expect(result.playlists.first.name, '文件歌单');
      expect(result.playlists.first.songs.length, 1);
      expect(result.playlists.first.songs.first.source, LxPlatform.wy);
      expect(result.playlists.first.songs.first.durationSec, 226);
      expect(result.skipped, 1);
    });

    test('认不出内容抛中文错误', () {
      expect(
        () => PlaylistImport.parse('{"foo":1}'),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => PlaylistImport.parse('不是 json'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('网络歌单链接解析', () {
    test('纯 id 与各平台链接', () {
      expect(LxChartService.parsePlaylistId(LxPlatform.wy, '12345'), '12345');
      expect(
        LxChartService.parsePlaylistId(
          LxPlatform.wy,
          'https://music.163.com/#/playlist?id=987654321',
        ),
        '987654321',
      );
      expect(
        LxChartService.parsePlaylistId(
          LxPlatform.tx,
          'https://y.qq.com/n/ryqq/playlist/8765432101',
        ),
        '8765432101',
      );
      expect(
        LxChartService.parsePlaylistId(
          LxPlatform.kw,
          'https://www.kuwo.cn/playlist_detail/3456789012',
        ),
        '3456789012',
      );
      expect(
        LxChartService.parsePlaylistId(
          LxPlatform.kg,
          'https://www.kugou.com/yy/special/single/123456.html',
        ),
        '123456',
      );
      expect(LxChartService.parsePlaylistId(LxPlatform.wy, '没有数字'), '');
    });
  });
}
