import 'dart:async' show unawaited;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/pages/music/widgets/queue_sheet.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐迷你播放条（xu 2026-12-14 录屏样式）：点歌播放后出现在
/// 音乐底栏菜单上方，跨推荐/搜索/歌单/本地/我的常驻——封面小图 +
/// 歌名/歌手 + 暂停播放 + 播放列表钮；点条身进全屏播放页。
class MusicMiniBar extends StatelessWidget {
  const MusicMiniBar({super.key});

  @override
  Widget build(BuildContext context) {
    final c = MusicController.to;
    return Obx(() {
      final q = c.queue;
      final idx = c.index.value;
      final state = c.playState.value;
      final track = (idx >= 0 && idx < q.length) ? q[idx] : null;
      if (track == null || state == MusicPlayState.stopped) {
        return const SizedBox.shrink();
      }
      final playing = state == MusicPlayState.playing;
      final buffering =
          state == MusicPlayState.buffering || c.resolving.value;
      return Material(
        color: AppColors.bgSurface,
        child: InkWell(
          onTap: c.openPlayerPage,
          child: Container(
            height: 58,
            padding: const EdgeInsets.fromLTRB(12, 7, 4, 7),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: AppColors.border, width: 0.6),
              ),
            ),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: SizedBox(
                    width: 44,
                    height: 44,
                    child: track.cover != null && track.cover!.isNotEmpty
                        ? T4Image(
                            track.cover!,
                            fit: BoxFit.cover,
                            cacheWidth: 132,
                          )
                        : ColoredBox(
                            color: AppColors.bgHover,
                            child: Icon(
                              Icons.music_note_rounded,
                              size: 22,
                              color: AppColors.text3,
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text1,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        track.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text3,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: playing ? '暂停' : '播放',
                  iconSize: 30,
                  icon: buffering
                      ? SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: AppColors.text1,
                          ),
                        )
                      : Icon(
                          playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: AppColors.text1,
                        ),
                  onPressed: () => unawaited(c.playPause()),
                ),
                IconButton(
                  tooltip: '播放列表',
                  iconSize: 26,
                  icon: Icon(
                    Icons.queue_music_rounded,
                    color: AppColors.text1,
                  ),
                  onPressed: () => unawaited(showQueueSheet(context)),
                ),
              ],
            ),
          ),
        ),
      );
    });
  }
}
