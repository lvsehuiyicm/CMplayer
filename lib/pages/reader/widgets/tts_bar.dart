import 'dart:async' show unawaited;

import 'package:ds_player/services/book/reader_tts_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 听书控制条（阅读器底栏上方）：章节名 + 播放/暂停 + 语速档 + 关闭。
/// 会话状态在 ReaderTtsService，active 为 false 时不占位。
class ReaderTtsBar extends StatelessWidget {
  const ReaderTtsBar({super.key});

  static const List<double> _rates = [0.75, 1, 1.25, 1.5, 2];

  @override
  Widget build(BuildContext context) {
    final tts = ReaderTtsService.instance;
    return Obx(() {
      if (!tts.active.value) return const SizedBox.shrink();
      final playing = tts.playing.value;
      return Material(
        color: AppColors.bgSurface.withValues(alpha: 0.95),
        child: SafeArea(
          top: false,
          bottom: false,
          child: SizedBox(
            height: 52,
            child: Row(
              children: [
                IconButton(
                  icon: Icon(
                    playing ? Icons.pause_circle_filled : Icons.play_circle_filled,
                    size: 32,
                  ),
                  color: AppColors.primary,
                  tooltip: playing ? '暂停听书' : '继续听书',
                  onPressed: () =>
                      playing ? unawaited(tts.pause()) : tts.resume(),
                ),
                Expanded(
                  child: Text(
                    tts.chapterTitle.value.isEmpty
                        ? '听书中'
                        : '听书 · ${tts.chapterTitle.value}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: AppColors.text1),
                  ),
                ),
                for (final r in _rates)
                  _rateChip(tts, r),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  color: AppColors.text2,
                  tooltip: '停止听书',
                  onPressed: () => unawaited(tts.stop()),
                ),
              ],
            ),
          ),
        ),
      );
    });
  }

  Widget _rateChip(ReaderTtsService tts, double value) {
    final selected = (tts.rate.value - value).abs() < 0.01;
    final label = value == value.roundToDouble()
        ? '${value.toInt()}x'
        : '${value}x';
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => unawaited(tts.setRate(value)),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 2),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? AppColors.primary.withValues(alpha: 0.15)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? AppColors.primary : AppColors.text2,
          ),
        ),
      ),
    );
  }
}
