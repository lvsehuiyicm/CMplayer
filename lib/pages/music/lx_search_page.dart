import 'dart:async' show unawaited;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/music/lx_source_manage_page.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_search_service.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐搜索（Pro 二级菜单「搜索」）：酷我/QQ/网易云平台搜索，
/// 点结果经用户导入的洛雪音源解析直链后播放。
/// 无音源时搜索照常可用，点播引导去音源管理导入。
class LxSearchPage extends StatefulWidget {
  const LxSearchPage({super.key});

  @override
  State<LxSearchPage> createState() => _LxSearchPageState();
}

class _LxSearchPageState extends State<LxSearchPage> {
  static const _platforms = [LxPlatform.kw, LxPlatform.tx, LxPlatform.wy];
  static const _qualitys = ['128k', '320k', 'flac'];
  static const _qualityLabels = {
    '128k': '标准 128k',
    '320k': '高品质 320k',
    'flac': '无损 FLAC',
  };

  final _keyword = TextEditingController();
  final _platform = LxPlatform.kw.obs;
  late final _quality = Pref.lxMusicQuality.obs;
  final _results = RxList<LxMusicInfo>();
  final _searching = false.obs;
  final _error = ''.obs;
  final _resolvingKey = ''.obs;
  int _page = 1;
  bool _hasMore = false;
  String _lastKeyword = '';

  @override
  void dispose() {
    _keyword.dispose();
    super.dispose();
  }

  Future<void> _search({bool more = false}) async {
    final kw = _keyword.text.trim();
    if (kw.isEmpty || _searching.value) return;
    _searching.value = true;
    _error.value = '';
    try {
      final page = more ? _page + 1 : 1;
      final list = await LxSearchService.search(_platform.value, kw,
          page: page);
      _page = page;
      _lastKeyword = kw;
      _hasMore = list.length >= LxSearchService.pageSize;
      if (more) {
        _results.addAll(list);
      } else {
        _results.assignAll(list);
      }
      _results.refresh();
      if (!more && list.isEmpty) _error.value = '没有搜到相关歌曲';
    } catch (e) {
      _error.value = '$e';
    } finally {
      _searching.value = false;
    }
  }

  /// 点歌起播：**整列搜索结果入队**（2026-12-14 xu：播放方式要能
  /// 用）——旧实现只入队点中这一首，顺序/列表循环/随机全无从生效，
  /// 播完只能重播同一首。点中曲先实解析（失败当场报错不换队），
  /// 其余为洛雪占位轨，播到才懒解析（MusicController 分流）。
  Future<void> _play(LxMusicInfo info) async {
    final key = '${info.source}:${info.songmid}';
    if (_resolvingKey.value.isNotEmpty) return;
    _resolvingKey.value = key;
    try {
      final svc = LxSourceService.to;
      // 音质降级：所选音质该曲不支持时取其最高可用档
      var quality = _quality.value;
      if (info.qualitys.isNotEmpty && !info.qualitys.contains(quality)) {
        quality = info.qualitys.last;
      }
      final resolved = await svc.resolveMusicUrl(info, quality);
      final results = List<LxMusicInfo>.of(_results);
      var startIndex = results.indexWhere(
          (e) => e.source == info.source && e.songmid == info.songmid);
      if (startIndex < 0) {
        results.insert(0, info);
        startIndex = 0;
      }
      final tracks = [
        for (var i = 0; i < results.length; i++)
          _trackOf(results[i],
              resolved: i == startIndex ? resolved : null),
      ];
      await MusicController.to
          .openFromTracks(tracks, startIndex: startIndex);
      SmartDialog.showToast('正在播放：${info.name}');
      if (tracks[startIndex].lrc.isEmpty) {
        unawaited(_backfillLyric(info, tracks[startIndex]));
      }
    } catch (e) {
      SmartDialog.showToast('$e');
    } finally {
      _resolvingKey.value = '';
    }
  }

  /// 搜索结果 → 轨道：[resolved] 非空为已解析直链轨，否则洛雪
  /// 占位轨（pending + lxInfo，播到才解析；url 存平台标识仅作 id 种子）
  MusicTrack _trackOf(LxMusicInfo info, {LxMusicUrlResult? resolved}) {
    var cover = info.img;
    if (cover.isEmpty && (resolved?.pic?.isNotEmpty ?? false)) {
      cover = resolved!.pic!;
    }
    if (resolved != null) {
      return MusicTrack(
        id: musicTrackId(resolved.url),
        url: resolved.url,
        title: info.name,
        artist: info.singer,
        cover: cover.isEmpty ? null : cover,
        durationMs: info.durationSec * 1000,
        audioExt: musicAudioExtOf(resolved.url) ?? '',
        siteName: LxPlatform.nameOf(info.source),
        lrc: resolved.lyric ?? '',
        lxInfo: info,
        lxQuality: _quality.value,
      );
    }
    final seed = 'lx://${info.source}/${info.songmid}';
    return MusicTrack(
      id: musicTrackId(seed),
      url: seed,
      title: info.name,
      artist: info.singer,
      cover: cover.isEmpty ? null : cover,
      durationMs: info.durationSec * 1000,
      siteName: LxPlatform.nameOf(info.source),
      pending: PendingResolve(url: seed),
      lxInfo: info,
      lxQuality: _quality.value,
    );
  }

  /// 歌词后补：不挡起播，拿到后若仍是当前轨则回填队列条目
  /// （播放页读 current.lrc）。
  Future<void> _backfillLyric(LxMusicInfo info, MusicTrack track) async {
    final lyric = await LxSourceService.to.fetchLyric(info);
    if (lyric == null || lyric.isEmpty) return;
    final c = MusicController.to;
    final idx = c.index.value;
    if (idx < 0 || idx >= c.queue.length) return;
    if (c.queue[idx].id != track.id) return;
    c.queue[idx] = track.resolved(
      url: track.url,
      headers: track.headers,
      audioExt: track.audioExt,
      durationMs: track.durationMs,
      lrc: lyric.lyric,
    );
    c.queue.refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(
        toolbarHeight: 48,
        title: const Text('搜索音乐'),
        actions: [
          IconButton(
            icon: const Icon(Icons.library_music_outlined, size: 22),
            tooltip: '音源管理',
            onPressed: () =>
                Get.to<void>(() => const LxSourceManagePage()),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Row(
              children: [
                Expanded(
                  child: ClearableTextField(
                    controller: _keyword,
                    decoration: const InputDecoration(
                      hintText: '歌名 / 歌手 / 专辑',
                      prefixIcon: Icon(Icons.search, size: 20),
                    ),
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => unawaited(_search()),
                  ),
                ),
                const SizedBox(width: 10),
                Obx(() {
                  final searching = _searching.value;
                  return FilledButton(
                    onPressed:
                        searching ? null : () => unawaited(_search()),
                    child: Text(searching ? '搜索中…' : '搜索'),
                  );
                }),
              ],
            ),
          ),
          _chipRow(),
          _sourceHint(),
          Expanded(child: _body()),
        ],
      ),
    );
  }

  Widget _chipRow() {
    return Obx(() {
      final platform = _platform.value;
      final quality = _quality.value;
      Widget chip(String label, bool on, VoidCallback onTap) {
        return Padding(
          padding: const EdgeInsets.only(right: 8),
          child: DsFocusable(
            showBadge: false,
            borderRadius: 999,
            focusFill: true,
            onActivate: onTap,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                decoration: BoxDecoration(
                  color: on ? AppColors.primary : AppColors.bgHover,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                    color: on ? AppColors.bgSurface : AppColors.text2,
                  ),
                ),
              ),
            ),
          ),
        );
      }

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Row(
          children: [
            for (final p in _platforms)
              chip(LxPlatform.nameOf(p), platform == p, () {
                if (_platform.value == p) return;
                _platform.value = p;
                if (_lastKeyword.isNotEmpty) unawaited(_search());
              }),
            const Spacer(),
            PopupMenuButton<String>(
              tooltip: '音质',
              initialValue: quality,
              onSelected: (q) {
                _quality.value = q;
                Pref.lxMusicQuality = q;
              },
              itemBuilder: (_) => [
                for (final q in _qualitys)
                  PopupMenuItem(value: q, child: Text(_qualityLabels[q]!)),
              ],
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: AppColors.bgHover,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.high_quality_outlined,
                        size: 15, color: AppColors.text2),
                    const SizedBox(width: 4),
                    Text(_qualityLabels[quality] ?? quality,
                        style: TextStyle(
                            fontSize: 12.5, color: AppColors.text2)),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget _sourceHint() {
    return Obx(() {
      final svc = LxSourceService.to;
      final has = svc.sources.any((e) => e.enabled);
      if (has) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => Get.to<void>(() => const LxSourceManagePage()),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: AppColors.bgHover.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline, size: 17, color: AppColors.text2),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '还没有可用的洛雪音源，点这里导入后才能播放',
                    style: TextStyle(fontSize: 12.5, color: AppColors.text2),
                  ),
                ),
                Icon(Icons.chevron_right, size: 18, color: AppColors.text3),
              ],
            ),
          ),
        ),
      );
    });
  }

  Widget _body() {
    return Obx(() {
      final searching = _searching.value;
      final error = _error.value;
      final results = List<LxMusicInfo>.of(_results);
      final resolvingKey = _resolvingKey.value;
      if (searching && results.isEmpty) {
        return const Center(child: CircularProgressIndicator());
      }
      if (results.isEmpty) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              error.isNotEmpty ? error : '输入歌名或歌手，点搜索',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: AppColors.text3),
            ),
          ),
        );
      }
      return ListView.builder(
        padding: EdgeInsets.fromLTRB(
            12, 8, 12, 90 + MediaQuery.paddingOf(context).bottom),
        itemCount: results.length + 1,
        itemBuilder: (context, i) {
          if (i == results.length) {
            if (!_hasMore) return const SizedBox(height: 8);
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Center(
                child: TextButton(
                  onPressed:
                      searching ? null : () => unawaited(_search(more: true)),
                  child: Text(searching ? '加载中…' : '加载更多'),
                ),
              ),
            );
          }
          final info = results[i];
          final key = '${info.source}:${info.songmid}';
          return _resultCard(info, resolvingKey == key);
        },
      );
    });
  }

  Widget _resultCard(LxMusicInfo info, bool resolving) {
    final subtitle = [
      if (info.singer.isNotEmpty) info.singer,
      if (info.albumName.isNotEmpty) info.albumName,
      if (info.interval.isNotEmpty) info.interval,
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 12,
        onActivate: () => unawaited(_play(info)),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => unawaited(_play(info)),
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppColors.bgSurface,
              borderRadius: BorderRadius.circular(12),
              border: AppColors.cardBorder,
              boxShadow: AppColors.cardShadow,
            ),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: info.img.isEmpty
                        ? ColoredBox(
                            color: AppColors.bgHover,
                            child: Icon(Icons.music_note_outlined,
                                color: AppColors.text3),
                          )
                        : T4Image(info.img,
                            width: 48, height: 48, cacheWidth: 144),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        info.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text1,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            TextStyle(fontSize: 12, color: AppColors.text2),
                      ),
                    ],
                  ),
                ),
                if (info.qualitys.contains('flac'))
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text('无损',
                        style: TextStyle(
                            fontSize: 11, color: AppColors.gold)),
                  ),
                resolving
                    ? const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(Icons.play_circle_outline_rounded,
                        size: 26, color: AppColors.text2),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
