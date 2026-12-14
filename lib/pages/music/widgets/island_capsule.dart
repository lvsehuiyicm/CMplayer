import 'dart:math' as math;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/pages/music/widgets/queue_sheet.dart';
import 'package:ds_player/pages/music/widgets/rotating_disc.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/duration_utils.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// L2 前台岛形胶囊（docs/music/MUSIC-BALL-FUSION-DESIGN.md §七形态二）：全局
/// Overlay **紧贴状态栏正下方**居中（实测定形：贴进状态栏区域会被系统
/// 状态栏窗口拦截触摸且图标压叠，不可交互；下移一位是可点击的极限位，
/// 后台/桌面由原生悬浮窗岛 IslandOverlay 接力，同位同形）。紧凑态（小碟+
/// 歌名+4 根波形律动条，600ms 相位错开）↔ 单击展开大卡（封面+进度+控制组），
/// morph 380ms 对齐灵动岛时序。与悬浮球共用同一 MusicController 状态。
///
/// 岛本体恒黑（#0B0B0C 灵动岛视觉基准，双主题一致，非主题令牌）。
class IslandCapsule extends StatefulWidget {
  const IslandCapsule({required this.screenWidth, super.key});

  /// 宿主真实布局约束宽度（LayoutBuilder 口径）：展开大卡宽度用。
  /// 禁用 MediaQuery.sizeOf——builder 层 uiScale≠1 时把它除回等效口径，
  /// 与 Positioned 所在 Stack 的真实约束错位（悬浮件口径坑）
  final double screenWidth;

  @override
  State<IslandCapsule> createState() => _IslandCapsuleState();
}

class _IslandCapsuleState extends State<IslandCapsule>
    with SingleTickerProviderStateMixin {
  static const _bg = Color(0xFF0B0B0C);

  bool _open = false;

  // 波形律动（600ms 循环，4 根相位错开 0.25）
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 600),
  );

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('music_island', {
      'music.island.toggle': () => setState(() => _open = !_open),
      'music.island.play': () => MusicController.to.playPause(),
      'music.island.next': () => MusicController.to.playNext(),
      'music.island.prev': () => MusicController.to.playPrev(),
      'music.island.off': () => MusicController.to.stopAndClear(),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('music_island');
    _wave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final screenW = widget.screenWidth;
    // 紧贴状态栏正下方（2026-09-12 实测定形）：贴顶包挖孔形态下系统状态栏
    // 窗口 z 序最高——触摸被 SystemUI 拦截（真机 tap 实证点不动）、系统图标
    // 压叠在岛上，交互完全不可用；下移到状态栏正下方是可交互的极限位，
    // 视觉上与状态栏连成一体（Android 第三方灵动岛的通行形态）。
    final top = MediaQuery.paddingOf(context).top;
    return Positioned(
      top: top,
      left: 0,
      right: 0,
      child: Center(
        child: Obx(() {
          final c = MusicController.to;
          final q = c.queue;
          final i = c.index.value;
          final track = (i >= 0 && i < q.length) ? q[i] : c.current;
          final playing = c.playState.value == MusicPlayState.playing;
          final duration = c.durationMs.value;
          // positionMs 依赖下沉（PERF B1-6）：外层不再订进度 2Hz——整岛
          // 40+ widget 重建全为无用功，进度条/时间文本两个叶子局部订阅
          final cover = track?.cover;
          // 波形启停同步（暂停停跳——验收项）
          if (playing) {
            if (!_wave.isAnimating) _wave.repeat();
          } else if (_wave.isAnimating) {
            _wave.stop();
          }
          final width = _open ? math.min(screenW - 32, 340.0) : 170.0;
          final height = _open ? 168.0 : 32.0;
          return GestureDetector(
            onTap: () => setState(() => _open = !_open),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 380),
              curve: Curves.easeOutCubic,
              width: width,
              height: height,
              decoration: BoxDecoration(
                color: _bg,
                borderRadius: BorderRadius.circular(_open ? 24 : 16),
                boxShadow: [
                  BoxShadow(
                    color: AppColors.text1.withValues(alpha: 0.28),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Stack(
                children: [
                  // 紧凑层
                  Positioned.fill(
                    child: IgnorePointer(
                      ignoring: _open,
                      child: AnimatedOpacity(
                        opacity: _open ? 0 : 1,
                        duration: const Duration(milliseconds: 180),
                        child: Center(
                          child: Padding(
                            padding:
                                const EdgeInsets.symmetric(horizontal: 14),
                            child: Row(
                              children: [
                                RotatingDisc(
                                  coverUrl: track?.cover,
                                  size: 18,
                                  spinning: playing,
                                  artRatio: 0.64,
                                  shadow: false,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    track?.title ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                // 重绘隔离（PERF B0-1）：波形 60fps 止步于此
                                RepaintBoundary(
                                  child: _WaveBars(controller: _wave),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // 展开层
                  Positioned.fill(
                    child: IgnorePointer(
                      ignoring: !_open,
                      child: AnimatedOpacity(
                        opacity: _open ? 1 : 0,
                        duration: const Duration(milliseconds: 220),
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(12),
                                    child: SizedBox(
                                      width: 52,
                                      height: 52,
                                      child: (cover == null || cover.isEmpty)
                                          ? ColoredBox(
                                              color: Colors.white
                                                  .withValues(alpha: 0.12))
                                          : T4Image(
                                              cover,
                                              width: 52,
                                              height: 52,
                                              cacheWidth: 104,
                                            ),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          track?.title ?? '',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                            color: Colors.white,
                                          ),
                                        ),
                                        const SizedBox(height: 3),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: Text(
                                                track?.artist ?? '',
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: Colors.white
                                                      .withValues(alpha: 0.6),
                                                ),
                                              ),
                                            ),
                                            if (!playing)
                                              Container(
                                                margin: const EdgeInsets
                                                    .only(left: 6),
                                                padding: const EdgeInsets
                                                    .symmetric(
                                                    horizontal: 6,
                                                    vertical: 1),
                                                decoration: BoxDecoration(
                                                  border: Border.all(
                                                    color: AppColors.gold
                                                        .withValues(
                                                            alpha: 0.5),
                                                  ),
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                          8),
                                                ),
                                                child: Text('已暂停',
                                                    style: TextStyle(
                                                        fontSize: 10,
                                                        color: AppColors
                                                            .gold)),
                                              ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const Spacer(),
                              // 进度（金色细线）+ 时间：局部小 Obx——2Hz
                              // 重建收敛到这两个叶子（PERF B1-6）
                              Obx(() => ClipRRect(
                                borderRadius: BorderRadius.circular(2),
                                child: LinearProgressIndicator(
                                  value: duration > 0
                                      ? (c.positionMs.value / duration)
                                          .clamp(0.0, 1.0)
                                      : 0.0,
                                  minHeight: 3,
                                  backgroundColor:
                                      Colors.white.withValues(alpha: 0.16),
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                      AppColors.gold),
                                ),
                              )),
                              const SizedBox(height: 4),
                              Obx(() => Text(
                                '${DurationUtils.formatClock(Duration(milliseconds: c.positionMs.value))} / ${DurationUtils.formatClock(Duration(milliseconds: duration))}',
                                style: TextStyle(
                                  fontSize: 10,
                                  color:
                                      Colors.white.withValues(alpha: 0.5),
                                ),
                              )),
                              const SizedBox(height: 8),
                              // 控制组（播放列表按钮对齐悬浮球模式：
                              // 灵动岛展开态同样可开播放列表面板）
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceEvenly,
                                children: [
                                  IconButton(
                                    icon: Icon(Icons.skip_previous_rounded,
                                        size: 24,
                                        color: Colors.white
                                            .withValues(alpha: 0.85)),
                                    onPressed: c.playPrev,
                                  ),
                                  Container(
                                    width: 40,
                                    height: 40,
                                    decoration: const BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: Colors.white,
                                    ),
                                    child: IconButton(
                                      padding: EdgeInsets.zero,
                                      icon: Icon(
                                        playing
                                            ? Icons.pause_rounded
                                            : Icons.play_arrow_rounded,
                                        size: 24,
                                        color: _bg,
                                      ),
                                      onPressed: c.playPause,
                                    ),
                                  ),
                                  IconButton(
                                    icon: Icon(Icons.skip_next_rounded,
                                        size: 24,
                                        color: Colors.white
                                            .withValues(alpha: 0.85)),
                                    onPressed: c.playNext,
                                  ),
                                  IconButton(
                                    icon: Icon(Icons.queue_music_rounded,
                                        size: 24,
                                        color: AppColors.gold),
                                    onPressed: () =>
                                        showQueueSheet(Get.context!),
                                  ),
                                  // 关闭音乐（todo4#12）：停止播放+清队列+撤
                                  // 通知栏/岛，不是隐藏挂件（hideWidget 只藏 UI）
                                  IconButton(
                                    icon: Icon(Icons.close_rounded,
                                        size: 22,
                                        color: Colors.white
                                            .withValues(alpha: 0.85)),
                                    onPressed: () =>
                                        UiActions.invoke('music.island.off'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }),
      ),
    );
  }
}

/// 4 根波形律动条（600ms 循环，相位错开 0.25；暂停停跳）
class _WaveBars extends StatelessWidget {
  const _WaveBars({required this.controller});

  final AnimationController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final t = controller.value;
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            for (var i = 0; i < 4; i++)
              Container(
                width: 2.5,
                height: 4 +
                    8 *
                        (0.5 -
                            0.5 *
                                math.cos(
                                    2 * math.pi * ((t + i * 0.25) % 1))),
                margin: const EdgeInsets.only(left: 2),
                decoration: BoxDecoration(
                  color: AppColors.gold,
                  borderRadius: BorderRadius.circular(1),
                ),
              ),
          ],
        );
      },
    );
  }
}
