import 'package:ds_player/pages/common/focus/tv_slider.dart';
import 'dart:async' show unawaited;
import 'dart:ui' show ImageFilter;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/music/music_library_page.dart';
import 'package:ds_player/pages/music/widgets/download_sheet.dart';
import 'package:ds_player/pages/music/widgets/lx_song_actions.dart';
import 'package:ds_player/pages/music/widgets/lrc_view.dart';
import 'package:ds_player/pages/music/widgets/queue_sheet.dart';
import 'package:ds_player/pages/music/widgets/rotating_disc.dart';
import 'package:ds_player/services/music/lrc.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_download_service.dart';
import 'package:ds_player/services/music/music_favorite_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/duration_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 全屏音乐播放页（docs/music/MUSIC-PLAYER-DESIGN.md §七，原型屏2）：
/// 封面高斯模糊垫底 + 大旋转唱片（唱针）+ 循环模式/播放列表 chips +
/// 进度条（拖动）+ 控制排（上一首/播放暂停/下一首）+ 收藏（暗金，置灰态）。
/// 日/夜场走令牌双轨，禁硬编码暗色。
class MusicPlayerPage extends StatefulWidget {
  const MusicPlayerPage({super.key});

  @override
  State<MusicPlayerPage> createState() => _MusicPlayerPageState();
}

class _MusicPlayerPageState extends State<MusicPlayerPage> {
  /// 顶部渐隐蒙层浓度缩放（升级篇 §三）：背景启用时压到 0.4 让背景图透出；
  /// 未启用 = 1.0 与旧版逐像素一致
  double get _veilScale => AppBackground.enabled ? 0.4 : 1.0;

  /// 返回钮不参与 D-pad 焦点（外层 DsFocusable 持焦点 + autofocus，进页
  /// 焦点即落在返回钮——遥控器 OK 直接返回详情，不依赖系统 BACK）
  final _noFocus = FocusNode(canRequestFocus: false, skipTraversal: true);

  /// 唱片 ↔ 歌词切换（点按；仅当前轨带 lrc 时可切，切到无歌词轨自动回唱片）
  bool _showLrc = Pref.musicLyricDefaultShow;

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('music_player', {
      'music.play_pause': () => MusicController.to.playPause(),
      'music.next': () => MusicController.to.playNext(),
      'music.prev': () => MusicController.to.playPrev(),
      'music.mode': () => MusicController.to.cycleMode(),
      'music.queue': () => showQueueSheet(context),
      'music.fav': MusicController.to.toggleFav,
      'music.lrc': () => setState(() => _showLrc = !_showLrc),
      'music.download': () => unawaited(showDownloadSheet(context)),
      'music.download.current': () {
        final cur = MusicController.to.current;
        if (cur != null) {
          unawaited(MusicDownloadService.to.enqueue(cur));
        }
      },
      'music.library': () => Get.to<void>(MusicLibraryPage.new),
      'music.close': Get.back,
    });
  }

  @override
  void dispose() {
    _noFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = MusicController.to;
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      body: Obx(() {
        // 读 Rx 链（queue[index]）而非 current：current 的 _q 非 Rx 不注册
        // 依赖，外层 Obx 零依赖触发 GetX improper use 断言（红屏实锤）
        final q = c.queue;
        final idx = c.index.value;
        final track = (idx >= 0 && idx < q.length) ? q[idx] : c.current;
        final cover = track?.cover;
        return Stack(
          fit: StackFit.expand,
          children: [
            // 封面高斯模糊垫底（设计 §七）。重绘隔离（PERF B0-1）：模糊只算一次
            if (cover != null && cover.isNotEmpty)
              RepaintBoundary(
                child: ImageFiltered(
                  imageFilter: ImageFilter.blur(sigmaX: 46, sigmaY: 46),
                  child: Opacity(
                    opacity: AppColors.isDark ? 0.30 : 0.55,
                    child: Transform.scale(
                      scale: 1.4,
                      child: T4Image(cover, fit: BoxFit.cover),
                    ),
                  ),
                ),
              )
            // 无封面：Scaffold 底透壳子背景层（未启用背景时主题纸白兜底）
            else
              const SizedBox.expand(),
            // 顶部渐隐回底色（背景启用时蒙层变薄让图透出，§三）
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0, 0.28, 1],
                  colors: [
                    AppColors.bgApp.withValues(alpha: 0.92 * _veilScale),
                    AppColors.bgApp.withValues(alpha: 0.35 * _veilScale),
                    AppColors.bgApp.withValues(alpha: 0.86 * _veilScale),
                  ],
                ),
              ),
            ),
            SafeArea(
              child: Column(
                children: [
                  _topBar(context, c, track),
                  Expanded(child: _discArea(c, track)),
                  _meta(c, track),
                  _chips(context, c, track),
                  _progress(c),
                  _controls(c),
                ],
              ),
            ),
          ],
        );
      }),
    );
  }

  Widget _topBar(BuildContext context, MusicController c, MusicTrack? track) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      child: Row(
        children: [
          DsFocusable(
            borderRadius: 999,
            autofocus: true,
            showBadge: false,
            onActivate: Get.back,
            child: IconButton(
              focusNode: _noFocus,
              icon: Icon(
                Icons.keyboard_arrow_down_rounded,
                color: AppColors.text2,
              ),
              onPressed: Get.back,
            ),
          ),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  track?.vodName ?? 'DsPlayer 音乐',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: AppColors.text1,
                  ),
                ),
                Text(
                  track?.artist ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: AppColors.text3),
                ),
              ],
            ),
          ),
          // 下载（升级篇 §5.4 入口2）：当前曲已解析音频直链可用；本地轨隐藏
          if (track != null && track.canFavorite) ...[
            DownloadBadge(track: track, size: 20),
            const SizedBox(width: 2),
          ],
          // 收藏（暗金点亮 / 置灰）：判定链 §六——已解析音频直链才可用
          Obx(() {
            final favs = MusicFavoriteService.to.favorites;
            final cur = c.current;
            final faved = cur != null && cur.url.isNotEmpty && favs.isNotEmpty
                ? MusicFavoriteService.to.isFav(cur.url)
                : false;
            final canFav = c.canFavorite;
            return IconButton(
              // 置灰态给提示（原型 08 改进项：不可收藏原因直给；本地轨
              // 单独文案——升级篇 §4.1，已在本地分区无需收藏）
              tooltip: canFav
                  ? (faved ? '取消收藏' : '收藏到我的音乐')
                  : (cur?.isLocal ?? false)
                  ? '本地文件无需收藏'
                  : '仅音频直链可收藏',
              icon: Icon(
                faved ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                size: 20,
                color: faved
                    ? AppColors.gold
                    : canFav
                    ? AppColors.gold.withValues(alpha: 0.55)
                    : AppColors.text3.withValues(alpha: 0.5),
              ),
              onPressed: c.canFavorite ? c.toggleFav : null,
            );
          }),
        ],
      ),
    );
  }

  Widget _discArea(MusicController c, MusicTrack? track) {
    // 歌词适配（drpyS 音乐源 lazy 直链附带 lrc）：有歌词可点按唱片区域
    // 切换唱片↔歌词滚动视图；无歌词维持纯唱片
    final lines = (track != null && track.lrc.isNotEmpty)
        ? parseLrc(track.lrc)
        : null;
    if (lines == null || lines.isEmpty) {
      return _discStack(c, track);
    }
    final showLrc = _showLrc;
    // TV：唱片↔歌词切换（DsFocusable OK 激活，2026-10-07 审计）
    return DsFocusable(
      showBadge: false,
      onActivate: () => setState(() => _showLrc = !showLrc),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _showLrc = !showLrc),
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 300),
          child: showLrc
              ? Stack(
                  key: ValueKey('lrc:${track!.id}'),
                  children: [
                    LrcView(lines: lines),
                    // 切回提示（不挡点击）
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 4,
                      child: IgnorePointer(
                        child: Text(
                          '点按切回唱片',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 10.5,
                            color: AppColors.text3.withValues(alpha: 0.7),
                          ),
                        ),
                      ),
                    ),
                  ],
                )
              : _discStack(c, track, key: const ValueKey('disc')),
        ),
      ),
    );
  }

  Widget _discStack(MusicController c, MusicTrack? track, {Key? key}) {
    return Center(
      key: key,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Obx(() {
            final playing = c.playState.value == MusicPlayState.playing;
            final resolving = c.resolving.value;
            return Stack(
              alignment: Alignment.center,
              children: [
                RotatingDisc(
                  coverUrl: track?.cover,
                  size: 236,
                  spinning: playing && !resolving,
                ),
                if (resolving)
                  const SizedBox(
                    width: 36,
                    height: 36,
                    child: CircularProgressIndicator(strokeWidth: 2.4),
                  ),
              ],
            );
          }),
          // 唱针（顶部右侧，播放落下/暂停抬起）
          Positioned(
            right: -34,
            top: -18,
            child: Obx(
              () => DiscNeedle(
                playing: c.playState.value == MusicPlayState.playing,
                height: 120,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _meta(MusicController c, MusicTrack? track) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 26),
      child: Column(
        children: [
          Text(
            track?.title ?? '未在播放',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w700,
              color: AppColors.text1,
            ),
          ),
          const SizedBox(height: 6),
          Obx(() {
            final d = Duration(milliseconds: c.durationMs.value);
            final sub = track?.artist ?? '';
            final dur = d.inMilliseconds > 0
                ? ' · ${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}'
                : '';
            return Text(
              '$sub$dur',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: AppColors.text2),
            );
          }),
        ],
      ),
    );
  }

  Widget _chips(BuildContext context, MusicController c, MusicTrack? track) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: ConstrainedBox(
          constraints: BoxConstraints(
              minWidth: MediaQuery.sizeOf(context).width - 32),
          child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
          // 播放方式 chip（点按四档循环切：顺序/列表循环/单曲循环/
          // 随机；长按弹菜单直选，图标文案与当前方式同源）
          Obx(() {
            final icon = c.modeIcon;
            final title = c.modeTitle;
            return _chip(
              icon,
              title,
              () => c.cycleMode(),
              onLongPress: () => _showModeMenu(context, c),
            );
          }),
          const SizedBox(width: 10),
          _chip(
            Icons.queue_music_rounded,
            '播放列表',
            () => showQueueSheet(context),
          ),
          const SizedBox(width: 10),
          _chip(
            Icons.download_outlined,
            '下载',
            () => showDownloadSheet(context),
          ),
          const SizedBox(width: 10),
          _chip(
            Icons.library_music_rounded,
            '我的音乐',
            () => Get.to<void>(() => const MusicLibraryPage()),
          ),
          const SizedBox(width: 10),
          // 定时关闭：倒计时/播完当前直接显在 chip 上
          Obx(() {
            final remain = c.sleepRemainingSec.value;
            final afterCurrent = c.sleepAfterCurrent.value;
            final label = remain > 0
                ? '定时 ${_clockText(remain)}'
                : afterCurrent
                    ? '播完当前停'
                    : '定时关闭';
            return _chip(
              Icons.timer_outlined,
              label,
              () => unawaited(_showSleepMenu(context, c)),
            );
          }),
          // 加入自建歌单（洛雪轨存平台信息可再解析重播；
          // 本地/影视轨不在此入口，见歌单页说明）
          if (track?.lxInfo != null) ...[
            const SizedBox(width: 10),
            _chip(
              Icons.playlist_add_rounded,
              '加入歌单',
              () => unawaited(
                  showAddToPlaylistSheet(context, track!.lxInfo!)),
            ),
          ],
          ],
          ),
        ),
      ),
    );
  }

  String _clockText(int sec) {
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  /// 定时关闭菜单：不开启/15/30/45/60 分钟/播完当前歌曲
  Future<void> _showSleepMenu(BuildContext context, MusicController c) async {
    final remain = c.sleepRemainingSec.value;
    final options = <(String, bool, VoidCallback)>[
      (
        '不开启',
        remain == 0 && !c.sleepAfterCurrent.value,
        () => c.setSleepTimer(),
      ),
      for (final minutes in const [15, 30, 45, 60])
        (
          '$minutes 分钟后',
          remain > (minutes - 1) * 60 && remain <= minutes * 60,
          () => c.setSleepTimer(minutes: minutes),
        ),
      (
        '播完当前歌曲',
        c.sleepAfterCurrent.value,
        () => c.setSleepTimer(afterCurrent: true),
      ),
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('定时关闭'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (label, selected, action) in options)
              ListTile(
                leading: Icon(
                  Icons.timer_outlined,
                  color: selected ? AppColors.primary : AppColors.text2,
                ),
                title: Text(label),
                trailing: selected
                    ? Icon(Icons.check_rounded, color: AppColors.primary)
                    : null,
                onTap: () {
                  Navigator.of(ctx).pop();
                  action();
                },
              ),
          ],
        ),
      ),
    );
  }

  /// 播放方式直选菜单（长按 chip）：四种方式带图标与当前勾选
  Future<void> _showModeMenu(BuildContext context, MusicController c) async {
    final options = <(IconData, String, bool, VoidCallback)>[
      (
        Icons.playlist_play_rounded,
        '顺序播放',
        !c.shuffle.value && c.mode.value == PlayRepeatMode.sequence,
        () => c.selectMode(PlayRepeatMode.sequence),
      ),
      (
        Icons.repeat_rounded,
        '列表循环',
        !c.shuffle.value && c.mode.value == PlayRepeatMode.listLoop,
        () => c.selectMode(PlayRepeatMode.listLoop),
      ),
      (
        Icons.repeat_one_rounded,
        '单曲循环',
        !c.shuffle.value && c.mode.value == PlayRepeatMode.oneLoop,
        () => c.selectMode(PlayRepeatMode.oneLoop),
      ),
      (
        Icons.shuffle_rounded,
        '随机播放',
        c.shuffle.value,
        () => c.setShuffle(true),
      ),
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('播放方式'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (icon, label, selected, action) in options)
              ListTile(
                leading: Icon(icon,
                    color: selected ? AppColors.primary : AppColors.text2),
                title: Text(label),
                trailing: selected
                    ? Icon(Icons.check_rounded, color: AppColors.primary)
                    : null,
                onTap: () {
                  Navigator.of(ctx).pop();
                  action();
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _chip(IconData icon, String label, VoidCallback onTap,
      {VoidCallback? onLongPress}) {
    // TV：快捷 chip（DsFocusable 紧凑预设补焦点视觉）
    return DsFocusable(
      onActivate: onTap,
      showBadge: false,
      borderRadius: 999,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
          decoration: BoxDecoration(
            color: AppColors.bgSurface.withValues(alpha: 0.85),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: AppColors.border, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: AppColors.text2),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(fontSize: 11.5, color: AppColors.text2),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _progress(MusicController c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(30, 14, 30, 0),
      child: Obx(() {
        final pos = c.positionMs.value;
        final dur = c.durationMs.value;
        final maxMs = dur > 0 ? dur : 1;
        return Column(
          children: [
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                trackShape: const RoundedRectSliderTrackShape(),
              ),
              child: TvSlider(
                value: pos.clamp(0, maxMs).toDouble(),
                max: maxMs.toDouble(),
                activeColor: AppColors.primary,
                inactiveColor: AppColors.bgHover,
                onChanged: dur > 0
                    ? (v) => c.seek(Duration(milliseconds: v.round()))
                    : null,
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  DurationUtils.formatClock(Duration(milliseconds: pos)),
                  style: TextStyle(fontSize: 10.5, color: AppColors.text3),
                ),
                Text(
                  dur > 0
                      ? '-${DurationUtils.formatClock(Duration(milliseconds: dur - pos))}'
                      : '--:--',
                  style: TextStyle(fontSize: 10.5, color: AppColors.text3),
                ),
              ],
            ),
          ],
        );
      }),
    );
  }

  Widget _controls(MusicController c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 10, 0, 22),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          IconButton(
            iconSize: 30,
            icon: Icon(Icons.skip_previous_rounded, color: AppColors.text1),
            onPressed: c.playPrev,
          ),
          const SizedBox(width: 22),
          // 大圆播放暂停钮（朱红渐变）
          DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [AppColors.primary, AppColors.primary],
              ),
              boxShadow: [
                BoxShadow(
                  color: AppColors.primary.withValues(alpha: 0.35),
                  blurRadius: 20,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Obx(() {
              final playing = c.playState.value == MusicPlayState.playing;
              final buffering = c.playState.value == MusicPlayState.buffering;
              return IconButton(
                iconSize: 34,
                icon: buffering
                    ? SizedBox(
                        width: 26,
                        height: 26,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.4,
                          color: AppColors.bgSurface,
                        ),
                      )
                    : Icon(
                        playing
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: AppColors.bgSurface,
                      ),
                onPressed: c.playPause,
              );
            }),
          ),
          const SizedBox(width: 22),
          IconButton(
            iconSize: 30,
            icon: Icon(Icons.skip_next_rounded, color: AppColors.text1),
            onPressed: c.playNext,
          ),
        ],
      ),
    );
  }
}
