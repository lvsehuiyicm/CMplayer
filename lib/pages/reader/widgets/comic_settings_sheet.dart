import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/tv_slider.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 漫画阅读设置面板（docs/reader/READER-DESIGN.md §4.4）：方向/适应/预加载张数
abstract final class ComicSettingsSheet {
  static Future<void> show(BuildContext context) {
    return showAppSheetBox(
      context,
      backgroundColor: AppColors.bgSurface,
      builder: (_) => const Padding(
        padding: EdgeInsets.fromLTRB(16, 12, 16, 24),
        child: _ComicSettingsBody(),
      ),
    );
  }
}

class _ComicSettingsBody extends StatelessWidget {
  const _ComicSettingsBody();

  @override
  Widget build(BuildContext context) {
    final reader = Get.find<ReaderController>();
    return Obx(() {
      final s = reader.comicSettings.value;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _group(
            label: '阅读方向',
            options: const {
              ComicDirection.vertical: '上下滚动',
              ComicDirection.ltr: '左到右',
              ComicDirection.rtl: '右到左（日漫）',
            },
            current: s.direction,
            onSelect: (v) => reader
                .updateComicSettings(s.copyWith(direction: v)),
          ),
          const SizedBox(height: 12),
          _group(
            label: '图片适应',
            options: const {
              ComicFit.width: '适应宽',
              ComicFit.height: '适应高',
              ComicFit.original: '原始',
            },
            current: s.fit,
            onSelect: (v) =>
                reader.updateComicSettings(s.copyWith(fit: v)),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Text('预加载张数',
                  style: TextStyle(color: AppColors.text2, fontSize: 13)),
              Expanded(
                child: SliderTheme(
                  data: SliderThemeData(
                    overlayShape: SliderComponentShape.noOverlay,
                    trackHeight: 3,
                  ),
                  child: TvSlider(
                    value: s.preloadCount.toDouble(),
                    min: 1,
                    max: 10,
                    divisions: 9,
                    label: '${s.preloadCount}',
                    activeColor: AppColors.primary,
                    onChanged: (v) => reader.updateComicSettings(
                        s.copyWith(preloadCount: v.round())),
                  ),
                ),
              ),
              SizedBox(
                  width: 24,
                  child: Text('${s.preloadCount}',
                      style: TextStyle(
                          color: AppColors.text1, fontSize: 13))),
            ],
          ),
        ],
      );
    });
  }

  static Widget _group<T>({
    required String label,
    required Map<T, String> options,
    required T current,
    required ValueChanged<T> onSelect,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(color: AppColors.text2, fontSize: 13)),
        const SizedBox(height: 6),
        Row(
          children: [
            for (final e in options.entries)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: OutlinedButton(
                    onPressed: () => onSelect(e.key),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: current == e.key
                          ? AppColors.primary
                          : AppColors.text2,
                      side: BorderSide(
                        color: current == e.key
                            ? AppColors.primary
                            : AppColors.border,
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                    ),
                    child: Text(e.value,
                        style: const TextStyle(fontSize: 12)),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}
