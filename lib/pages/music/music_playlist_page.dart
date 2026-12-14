import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/music/lx_song_list_page.dart';
import 'package:ds_player/pages/music/widgets/lx_playlist_widgets.dart';
import 'package:ds_player/pages/music/widgets/lx_song_actions.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐歌单（Pro 二级菜单「歌单」）：我的歌单（新建/重命名/
/// 删除，歌曲在搜索/榜单/播放页经「加入歌单」添加）+
/// 平台排行榜/推荐歌单浏览（与推荐页共用数据源，行式呈现）。
class MusicPlaylistPage extends StatefulWidget {
  const MusicPlaylistPage({super.key});

  @override
  State<MusicPlaylistPage> createState() => _MusicPlaylistPageState();
}

class _MusicPlaylistPageState extends State<MusicPlaylistPage> {
  String _platform = LxPlatform.kw;
  final _browseKey = GlobalKey<LxBrowseSectionsState>();

  Future<void> _create() async {
    final name = await showPlaylistNameDialog(context, title: '新建歌单');
    if (name == null || name.isEmpty) return;
    MusicUserLibraryService.to.createPlaylist(name);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(
        toolbarHeight: 48,
        title: const Text('歌单'),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_rounded, size: 22),
            tooltip: '新建歌单',
            onPressed: () => unawaited(_create()),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () =>
            _browseKey.currentState?.reload() ?? Future.value(),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.only(
              bottom: 90 + MediaQuery.paddingOf(context).bottom),
          children: [
            MusicSectionTitle(
              title: '我的歌单',
              trailing: TextButton.icon(
                onPressed: () => unawaited(_create()),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('新建'),
              ),
            ),
            _myPlaylists(),
            LxPlatformChips(
              selected: _platform,
              onSelected: (p) => setState(() => _platform = p),
            ),
            LxBrowseSections(
              key: _browseKey,
              platform: _platform,
              chartsAsRows: true,
              onOpen: (ref) => unawaited(
                  Get.to<void>(() => LxSongListPage.fromRef(ref: ref))),
            ),
          ],
        ),
      ),
    );
  }

  Widget _myPlaylists() {
    return Obx(() {
      final lists = List<UserPlaylist>.of(
          MusicUserLibraryService.to.playlists);
      if (lists.isEmpty) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              color: AppColors.bgHover.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              '还没有自建歌单，点右上「新建」，再到搜索/榜单/播放页把歌加进来',
              style: TextStyle(fontSize: 12.5, color: AppColors.text2),
            ),
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(
          children: [for (final entry in lists) _myRow(entry)],
        ),
      );
    });
  }

  Widget _myRow(UserPlaylist entry) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 12,
        descendantsFocusable: true,
        onActivate: () => unawaited(Get.to<void>(
            () => LxSongListPage.fromCustom(customId: entry.id))),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => unawaited(Get.to<void>(
              () => LxSongListPage.fromCustom(customId: entry.id))),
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
                LxCoverBox(cover: entry.cover, size: 52),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.name,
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
                        '${entry.songs.length} 首',
                        style:
                            TextStyle(fontSize: 12, color: AppColors.text2),
                      ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: '歌单管理',
                  icon: Icon(Icons.more_vert_rounded,
                      size: 20, color: AppColors.text2),
                  onSelected: (action) =>
                      unawaited(_onAction(entry, action)),
                  itemBuilder: (menuContext) => const [
                    PopupMenuItem(value: 'rename', child: Text('重命名')),
                    PopupMenuItem(value: 'delete', child: Text('删除歌单')),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _onAction(UserPlaylist entry, String action) async {
    final svc = MusicUserLibraryService.to;
    if (action == 'rename') {
      final name = await showPlaylistNameDialog(
        context,
        title: '重命名歌单',
        initial: entry.name,
      );
      if (name != null && name.isNotEmpty) {
        svc.renamePlaylist(entry.id, name);
      }
      return;
    }
    if (action != 'delete') return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除歌单', style: TextStyle(fontSize: 16)),
        content: Text('「${entry.name}」将被删除。'),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('删除'),
            ),
          ]),
        ],
      ),
    );
    if (confirmed == true) svc.deletePlaylist(entry.id);
  }
}
