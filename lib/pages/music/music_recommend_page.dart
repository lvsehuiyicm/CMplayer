import 'dart:async' show unawaited;

import 'package:ds_player/pages/music/lx_song_list_page.dart';
import 'package:ds_player/pages/music/widgets/lx_playlist_widgets.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐推荐（Pro 二级菜单「推荐」）：酷我/QQ/网易云排行榜 +
/// 推荐歌单，点榜单/歌单进歌曲列表，点歌整列入队播放
/// （播放直链经用户导入的洛雪音源解析）。平台分区独立降级。
class MusicRecommendPage extends StatefulWidget {
  const MusicRecommendPage({super.key});

  @override
  State<MusicRecommendPage> createState() => _MusicRecommendPageState();
}

class _MusicRecommendPageState extends State<MusicRecommendPage> {
  String _platform = LxPlatform.kw;
  final _browseKey = GlobalKey<LxBrowseSectionsState>();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(toolbarHeight: 48, title: const Text('推荐')),
      body: Column(
        children: [
          LxPlatformChips(
            selected: _platform,
            onSelected: (p) => setState(() => _platform = p),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '榜单与歌单来自${LxPlatform.nameOf(_platform)}，播放经你导入的洛雪音源解析',
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () =>
                  _browseKey.currentState?.reload() ?? Future.value(),
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: EdgeInsets.only(
                    bottom: 90 + MediaQuery.paddingOf(context).bottom),
                children: [
                  LxBrowseSections(
                    key: _browseKey,
                    platform: _platform,
                    onOpen: (ref) => unawaited(
                        Get.to<void>(() => LxSongListPage.fromRef(ref: ref))),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
