import 'dart:convert' show base64, utf8;

import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/services/music/lx_host.dart' show LxException;
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/utils/json_utils.dart';

/// 平台榜单/歌单引用（推荐页与歌单页共用）：点开后按
/// [platform] + [id] + [isChart] 拉歌曲列表。
class LxPlaylistRef {
  const LxPlaylistRef({
    required this.platform,
    required this.id,
    required this.name,
    this.cover = '',
    this.desc = '',
    this.playCount = 0,
    this.trackCount = 0,
    this.isChart = false,
    this.preview = const [],
  });

  /// 平台键 kw/tx/wy
  final String platform;

  /// 平台榜单/歌单 id（酷我榜单为 bang id）
  final String id;
  final String name;
  final String cover;
  final String desc;
  final int playCount;
  final int trackCount;

  /// true=排行榜，false=推荐歌单（详情端点不同）
  final bool isChart;

  /// 榜单前几名预览文案（「歌名 - 歌手」），无则空
  final List<String> preview;

  String get platformName => LxPlatform.nameOf(platform);
}

/// 平台排行榜/推荐歌单/歌词直连（LX Music 本体同款公开端点，
/// 与 lx_search_service 同口径：搜索/榜单/歌单/歌词不走音源，
/// 由宿主直连平台；只有播放直链走用户导入的洛雪音源）。
///
/// 三平台端点均已实测可通（2026-12-14，普通 UA + Referer）：
/// 酷我 kbangserver 榜单 + wapi 推荐歌单 + nplserver 歌单详情；
/// QQ fcg_myqq_toplist + fcg_get_diss_by_tag + 旧版 songlist 形态详情；
/// 网易云 api/toplist/detail + api/personalized/playlist +
/// api/v6/playlist/detail。任一平台挂了只影响该平台分区，
/// 调用方按平台降级 + 重试。
abstract final class LxChartService {
  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  /// 榜单歌曲上限（整列入队懒解析，不怕多；酷我榜 300 首全取）
  static const _songLimit = 300;

  static Future<String> _getText(
    String url, {
    Map<String, String> headers = const {},
  }) async {
    final client = AppHttpClient.create();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('user-agent', _ua);
      headers.forEach(req.headers.set);
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final bytes = <int>[];
      await for (final chunk in resp) {
        bytes.addAll(chunk);
      }
      if (resp.statusCode != 200) {
        throw LxException('加载失败（HTTP ${resp.statusCode}）');
      }
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      client.close(force: true);
    }
  }

  static String _interval(int sec) {
    if (sec <= 0) return '';
    final m = sec ~/ 60;
    final s = sec % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static String _unescapeHtml(String s) => s
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');

  static int _intOf(Object? v) =>
      v is num ? v.toInt() : int.tryParse(v?.toString() ?? '') ?? 0;

  // ===== 对外入口 =====

  /// 某平台排行榜列表
  static Future<List<LxPlaylistRef>> fetchCharts(String platform) {
    return switch (platform) {
      LxPlatform.kw => _kwCharts(),
      LxPlatform.tx => _txCharts(),
      LxPlatform.wy => _wyCharts(),
      _ => throw LxException('暂不支持${LxPlatform.nameOf(platform)}榜单'),
    };
  }

  /// 某平台推荐歌单列表
  static Future<List<LxPlaylistRef>> fetchRecommendPlaylists(String platform) {
    return switch (platform) {
      LxPlatform.kw => _kwPlaylists(),
      LxPlatform.tx => _txPlaylists(),
      LxPlatform.wy => _wyPlaylists(),
      _ => throw LxException('暂不支持${LxPlatform.nameOf(platform)}歌单'),
    };
  }

  /// 榜单/歌单歌曲列表（归一为 LxMusicInfo，点播走洛雪懒解析队列）
  static Future<List<LxMusicInfo>> fetchSongs(LxPlaylistRef ref) {
    return switch (ref.platform) {
      LxPlatform.kw => ref.isChart ? _kwBangSongs(ref.id) : _kwPlaylistSongs(ref.id),
      LxPlatform.tx => ref.isChart ? _txTopSongs(ref.id) : _txDissSongs(ref.id),
      LxPlatform.wy => _wyPlaylistSongs(ref.id),
      _ => throw LxException('暂不支持${ref.platformName}歌单'),
    };
  }

  /// 平台歌词兜底：音源 lyric action 拿不到时直连平台歌词接口。
  /// 失败/无歌词返回 null，不挡播放。
  static Future<LxLyric?> fetchPlatformLyric(LxMusicInfo info) async {
    try {
      return switch (info.source) {
        LxPlatform.kw => await _kwLyric(info.songmid),
        LxPlatform.tx => await _txLyric(info.songmid),
        LxPlatform.wy => await _wyLyric(info.songmid),
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }

  // ===== 酷我 kw =====
  // 榜单目录无公开列表端点，LX 本体亦是写死 bang id 目录；
  // 以下 id 均实测有榜（2026-12-14）。封面/歌数在详情里，
  // 目录先给名字，点开拉详情时歌曲自带封面。

  static const _kwBangCatalog = <(String, String)>[
    ('93', '酷我飙升榜'),
    ('16', '酷我热歌榜'),
    ('17', '酷我新歌榜'),
    ('158', '短视频热歌榜'),
    ('284', '酷我热评榜'),
    ('104', '酷我先锋榜'),
    ('145', '酷我畅销榜'),
    ('26', '酷我经典榜'),
  ];

  static Future<List<LxPlaylistRef>> _kwCharts() async => [
        for (final (id, name) in _kwBangCatalog)
          LxPlaylistRef(
            platform: LxPlatform.kw,
            id: id,
            name: name,
            isChart: true,
          ),
      ];

  static Future<List<LxMusicInfo>> _kwBangSongs(String bangId) async {
    final url = 'http://kbangserver.kuwo.cn/ksong.s?from=pc&fmt=json'
        '&pn=0&rn=$_songLimit&type=bang&data=content&id=$bangId'
        '&show_copyright_off=0&pcmp4=1&isbang=1';
    final json = JsonUtils.parseMap(await _getText(url));
    final list = json?['musiclist'];
    if (list is! List) throw const LxException('榜单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty) _kwBangSong(item),
    ];
  }

  static LxMusicInfo _kwBangSong(Map item) {
    final duration = _intOf(item['duration']);
    return LxMusicInfo(
      source: LxPlatform.kw,
      songmid: item['id'].toString(),
      name: _unescapeHtml(item['name']?.toString() ?? ''),
      singer: _unescapeHtml(item['artist']?.toString() ?? ''),
      albumName: _unescapeHtml(item['album']?.toString() ?? ''),
      albumId: item['albumid']?.toString() ?? '',
      interval: _interval(duration),
      durationSec: duration,
      qualitys: _kwFormatsQualitys(item['formats']?.toString() ?? ''),
      raw: {'hash': item['id'].toString()},
    );
  }

  /// formats 形如 AAC48|ALFLAC|MP3128|MP3H|OGG192 —— 归一音质档
  static List<String> _kwFormatsQualitys(String formats) {
    final found = <String>{'128k'};
    if (formats.contains('MP3H')) found.add('320k');
    if (formats.contains('ALFLAC')) found.add('flac');
    return _sortQualitys(found);
  }

  static Future<List<LxPlaylistRef>> _kwPlaylists() async {
    const url = 'http://wapi.kuwo.cn/api/pc/classify/playlist/'
        'getRcmPlayList?loginUid=0&loginSid=0&appUid=76039576'
        '&pn=1&rn=30&order=hot';
    final json = JsonUtils.parseMap(await _getText(url));
    final data = json?['data'];
    final list = data is Map ? data['data'] : null;
    if (list is! List) throw const LxException('推荐歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty)
          LxPlaylistRef(
            platform: LxPlatform.kw,
            id: item['id'].toString(),
            name: _unescapeHtml(item['name']?.toString() ?? ''),
            cover: item['img']?.toString() ?? '',
            desc: _unescapeHtml(item['uname']?.toString() ?? ''),
            playCount: _intOf(item['listencnt']),
            trackCount: _intOf(item['total']),
          ),
    ];
  }

  static Future<List<LxMusicInfo>> _kwPlaylistSongs(String pid) async {
    final url = 'http://nplserver.kuwo.cn/pl.svc?op=getlistinfo'
        '&pid=$pid&pn=0&rn=1000&encode=utf8&keyset=pl2012'
        '&identity=kuwo&pcmp4=1&vipver=MUSIC_9.0.5.0_W1&newver=1';
    final json = JsonUtils.parseMap(await _getText(url));
    final list = json?['musiclist'];
    if (list is! List) throw const LxException('歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty) _kwPlaylistSong(item),
    ];
  }

  static LxMusicInfo _kwPlaylistSong(Map item) {
    final duration = _intOf(item['duration']);
    return LxMusicInfo(
      source: LxPlatform.kw,
      songmid: item['id'].toString(),
      name: _unescapeHtml(item['name']?.toString() ?? ''),
      singer: _unescapeHtml(item['artist']?.toString() ?? ''),
      albumName: _unescapeHtml(item['album']?.toString() ?? ''),
      albumId: item['albumid']?.toString() ?? '',
      interval: _interval(duration),
      durationSec: duration,
      img: item['albumpic']?.toString() ?? '',
      qualitys: _kwMinfoQualitys(item['N_MINFO']?.toString() ?? ''),
      raw: {'hash': item['id'].toString()},
    );
  }

  /// N_MINFO 同搜索侧口径（level/bitrate/format 串）
  static List<String> _kwMinfoQualitys(String nMinfo) {
    final found = <String>{};
    for (final seg in nMinfo.split(';')) {
      final bitrate = RegExp(r'bitrate:(\d+)').firstMatch(seg)?.group(1);
      final format =
          RegExp(r'format:(\w+)').firstMatch(seg)?.group(1)?.toLowerCase();
      if (format == 'flac') {
        found.add(bitrate == '4000' ? 'flac24bit' : 'flac');
      } else if (bitrate == '320') {
        found.add('320k');
      } else if (bitrate == '192') {
        found.add('192k');
      } else if (bitrate == '128') {
        found.add('128k');
      }
    }
    if (found.isEmpty) found.add('128k');
    return _sortQualitys(found);
  }

  static Future<LxLyric?> _kwLyric(String musicId) async {
    final url =
        'http://m.kuwo.cn/newh5/singles/songinfoandlrc?musicId=$musicId';
    final json = JsonUtils.parseMap(await _getText(url));
    final data = json?['data'];
    final list = data is Map ? data['lrclist'] : null;
    if (list is! List || list.isEmpty) return null;
    final buf = StringBuffer();
    for (final line in list.whereType<Map>()) {
      final time = double.tryParse(line['time']?.toString() ?? '') ?? -1;
      final text = line['lineLyric']?.toString() ?? '';
      if (time < 0 || text.isEmpty) continue;
      final m = time ~/ 60;
      final s = time - m * 60;
      buf.writeln('[${m.toString().padLeft(2, '0')}:'
          '${s.toStringAsFixed(2).padLeft(5, '0')}]$text');
    }
    final lyric = buf.toString().trim();
    return lyric.isEmpty ? null : LxLyric(lyric: lyric);
  }

  // ===== QQ tx =====

  static const _txHeaders = {'referer': 'https://y.qq.com/'};

  static Future<List<LxPlaylistRef>> _txCharts() async {
    const url = 'https://c.y.qq.com/v8/fcg-bin/fcg_myqq_toplist.fcg'
        '?format=json&inCharset=utf8&outCharset=utf-8';
    final json = JsonUtils.parseMap(await _getText(url, headers: _txHeaders));
    final data = json?['data'];
    final list = data is Map ? data['topList'] : null;
    if (list is! List) throw const LxException('排行榜加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        LxPlaylistRef(
          platform: LxPlatform.tx,
          id: item['id'].toString(),
          name: item['topTitle']?.toString() ?? '',
          cover: item['picUrl']?.toString() ?? '',
          playCount: _intOf(item['listenCount']),
          isChart: true,
          preview: [
            for (final s in (item['songList'] is List
                ? (item['songList'] as List).whereType<Map>()
                : const <Map>[]))
              '${s['songname'] ?? ''} - ${s['singername'] ?? ''}',
          ],
        ),
    ];
  }

  static Future<List<LxMusicInfo>> _txTopSongs(String topId) async {
    final url = 'https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg'
        '?tpl=3&page=detail&date=&topid=$topId&type=top'
        '&song_begin=0&song_num=$_songLimit&g_tk=5381&loginUin=0&hostUin=0'
        '&format=json&inCharset=utf8&outCharset=utf-8&notice=0'
        '&platform=yqq.json&needNewCode=0';
    final json = JsonUtils.parseMap(await _getText(url, headers: _txHeaders));
    final list = json?['songlist'];
    if (list is! List) throw const LxException('榜单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if (item['data'] is Map) _txOldSong(item['data'] as Map),
    ].where((e) => e.songmid.isNotEmpty).toList();
  }

  static Future<List<LxPlaylistRef>> _txPlaylists() async {
    const url = 'https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_by_tag.fcg'
        '?picmid=1&g_tk=5381&loginUin=0&hostUin=0&format=json'
        '&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json'
        '&needNewCode=0&categoryId=10000000&sortId=5&sin=0&ein=29';
    final json = JsonUtils.parseMap(await _getText(url, headers: _txHeaders));
    final data = json?['data'];
    final list = data is Map ? data['list'] : null;
    if (list is! List) throw const LxException('推荐歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['dissid']?.toString() ?? '').isNotEmpty)
          LxPlaylistRef(
            platform: LxPlatform.tx,
            id: item['dissid'].toString(),
            name: _unescapeHtml(item['dissname']?.toString() ?? ''),
            cover: item['imgurl']?.toString() ?? '',
            desc: item['creator'] is Map
                ? (item['creator'] as Map)['name']?.toString() ?? ''
                : '',
            playCount: _intOf(item['listennum']),
          ),
    ];
  }

  static Future<List<LxMusicInfo>> _txDissSongs(String dissId) async {
    final url = 'https://c.y.qq.com/qzone/fcg-bin/'
        'fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0'
        '&disstid=$dissId&format=json&g_tk=5381&loginUin=0&hostUin=0'
        '&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json'
        '&needNewCode=0';
    final json = JsonUtils.parseMap(await _getText(url, headers: const {
      'referer': 'https://y.qq.com/n/yqq/playlist',
    }));
    final cdlist = json?['cdlist'];
    final first =
        cdlist is List && cdlist.isNotEmpty ? cdlist.first : null;
    final list = first is Map ? first['songlist'] : null;
    if (list is! List) throw const LxException('歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>()) _txOldSong(item),
    ].where((e) => e.songmid.isNotEmpty).toList();
  }

  /// QQ 旧版 songlist 单曲形态（榜单详情/歌单详情同构）：
  /// songmid/songid/songname/singer/albumname/albummid/interval/
  /// strMediaMid/size128/size320/sizeflac。
  static LxMusicInfo _txOldSong(Map item) {
    final mid = item['songmid']?.toString() ?? '';
    final singers = item['singer'];
    final singer = singers is List
        ? singers
            .whereType<Map>()
            .map((s) => s['name']?.toString() ?? '')
            .where((s) => s.isNotEmpty)
            .join('、')
        : '';
    final albumMid = item['albummid']?.toString() ?? '';
    final duration = _intOf(item['interval']);
    final found = <String>{'128k'};
    if (_intOf(item['size320']) > 0) found.add('320k');
    if (_intOf(item['sizeflac']) > 0) found.add('flac');
    return LxMusicInfo(
      source: LxPlatform.tx,
      songmid: mid,
      name: _unescapeHtml(item['songname']?.toString() ?? ''),
      singer: _unescapeHtml(singer),
      albumName: _unescapeHtml(item['albumname']?.toString() ?? ''),
      albumId: item['albumid']?.toString() ?? '',
      albumMid: albumMid,
      interval: _interval(duration),
      durationSec: duration,
      img: albumMid.isEmpty
          ? ''
          : 'https://y.gtimg.cn/music/photo_new/'
              'T002R500x500M000$albumMid.jpg',
      qualitys: _sortQualitys(found),
      raw: {
        'songId': item['songid'],
        'strMediaMid': item['strMediaMid']?.toString() ?? mid,
        'albumMid': albumMid,
      },
    );
  }

  static Future<LxLyric?> _txLyric(String songmid) async {
    final url = 'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg'
        '?songmid=$songmid&g_tk=5381&format=json&inCharset=utf8'
        '&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0';
    final json = JsonUtils.parseMap(await _getText(url, headers: const {
      'referer': 'https://y.qq.com/portal/player.html',
    }));
    final lyric = _decodeBase64(json?['lyric']?.toString() ?? '');
    if (lyric.trim().isEmpty) return null;
    final trans = _decodeBase64(json?['trans']?.toString() ?? '');
    return LxLyric(lyric: lyric, tlyric: trans.isEmpty ? null : trans);
  }

  static String _decodeBase64(String s) {
    if (s.isEmpty) return '';
    try {
      return utf8.decode(base64.decode(s), allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  // ===== 网易云 wy =====

  static const _wyHeaders = {'referer': 'https://music.163.com/'};

  static Future<List<LxPlaylistRef>> _wyCharts() async {
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/toplist/detail',
      headers: _wyHeaders,
    ));
    final list = json?['list'];
    if (list is! List) throw const LxException('排行榜加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        LxPlaylistRef(
          platform: LxPlatform.wy,
          id: item['id'].toString(),
          name: item['name']?.toString() ?? '',
          cover: item['coverImgUrl']?.toString() ?? '',
          desc: item['updateFrequency']?.toString() ?? '',
          playCount: _intOf(item['playCount']),
          trackCount: _intOf(item['trackCount']),
          isChart: true,
        ),
    ];
  }

  static Future<List<LxPlaylistRef>> _wyPlaylists() async {
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/personalized/playlist?limit=30',
      headers: _wyHeaders,
    ));
    final list = json?['result'];
    if (list is! List) throw const LxException('推荐歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        LxPlaylistRef(
          platform: LxPlatform.wy,
          id: item['id'].toString(),
          name: item['name']?.toString() ?? '',
          cover: item['picUrl']?.toString() ?? '',
          desc: item['copywriter']?.toString() ?? '',
          playCount: _intOf(item['playCount']),
          trackCount: _intOf(item['trackCount']),
        ),
    ];
  }

  static Future<List<LxMusicInfo>> _wyPlaylistSongs(String id) async {
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/v6/playlist/detail?id=$id&n=1000',
      headers: _wyHeaders,
    ));
    final playlist = json?['playlist'];
    final tracks = playlist is Map ? playlist['tracks'] : null;
    if (tracks is! List) throw const LxException('歌单加载失败，请重试');
    return [
      for (final item in tracks.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty) _wySong(item),
    ];
  }

  static LxMusicInfo _wySong(Map item) {
    final ar = item['ar'];
    final singer = ar is List
        ? ar
            .whereType<Map>()
            .map((a) => a['name']?.toString() ?? '')
            .where((s) => s.isNotEmpty)
            .join('、')
        : '';
    final al = item['al'];
    final durationMs = _intOf(item['dt']);
    final found = <String>{'128k'};
    if (item['m'] != null) found.add('192k');
    if (item['h'] != null) found.add('320k');
    if (item['sq'] != null) found.add('flac');
    if (item['hr'] != null) found.add('flac24bit');
    return LxMusicInfo(
      source: LxPlatform.wy,
      songmid: item['id'].toString(),
      name: item['name']?.toString() ?? '',
      singer: singer,
      albumName: al is Map ? al['name']?.toString() ?? '' : '',
      albumId: al is Map ? al['id']?.toString() ?? '' : '',
      interval: _interval(durationMs ~/ 1000),
      durationSec: durationMs ~/ 1000,
      img: al is Map ? al['picUrl']?.toString() ?? '' : '',
      qualitys: _sortQualitys(found),
    );
  }

  static Future<LxLyric?> _wyLyric(String id) async {
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/song/lyric?id=$id&lv=1&kv=1&tv=-1',
      headers: _wyHeaders,
    ));
    final lrc = json?['lrc'];
    final lyric = lrc is Map ? lrc['lyric']?.toString() ?? '' : '';
    if (lyric.trim().isEmpty) return null;
    final tlyric = json?['tlyric'];
    final trans =
        tlyric is Map ? tlyric['lyric']?.toString() ?? '' : '';
    return LxLyric(lyric: lyric, tlyric: trans.isEmpty ? null : trans);
  }

  static const _qualityOrder = [
    '128k', '192k', '320k', 'flac', 'flac24bit', 'hires', 'master',
  ];

  static List<String> _sortQualitys(Set<String> found) {
    final list = found.toList()
      ..sort((a, b) {
        final ia = _qualityOrder.indexOf(a);
        final ib = _qualityOrder.indexOf(b);
        return (ia < 0 ? 99 : ia).compareTo(ib < 0 ? 99 : ib);
      });
    return list;
  }
}
