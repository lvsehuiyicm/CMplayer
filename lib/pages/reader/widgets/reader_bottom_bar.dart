import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 阅读器底栏：上一章 · 「12 / 3702」 · 下一章
/// （复用详情页集数标签视觉语言，docs/reader/READER-DESIGN.md §4.3）
///
/// TV（六期补丁）：边界章按钮**永不禁用**——disabled TextButton 被框架
/// 强制不可聚焦，遥控焦点会跳过它（用户实锤「上一章没法获取焦点」）；
/// 边界时按钮保持可焦，OK 给 toast 反馈。
class ReaderBottomBar extends StatelessWidget {
  const ReaderBottomBar({super.key, required this.controller});

  final ReaderController controller;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.bgSurface.withValues(alpha: 0.92),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 48,
          child: Obx(() {
            final total = controller.chapterTotal;
            final cur = controller.chapterIndex;
            return Row(
              children: [
                Expanded(
                  child: TextButton(
                    onPressed: () {
                      if (cur > 0) {
                        controller.prevChapter();
                      } else {
                        SmartDialog.showToast('已经是第一章了');
                      }
                    },
                    child: Text(
                      '上一章',
                      style: TextStyle(
                        color: cur > 0 ? AppColors.text1 : AppColors.text2,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ),
                Text(
                  '${cur + 1} / $total',
                  style: TextStyle(color: AppColors.text2, fontSize: 13),
                ),
                Expanded(
                  child: TextButton(
                    onPressed: () {
                      if (cur < total - 1) {
                        controller.nextChapter();
                      } else {
                        SmartDialog.showToast('已经是最后一章了');
                      }
                    },
                    child: Text(
                      '下一章',
                      style: TextStyle(
                        color: cur < total - 1
                            ? AppColors.text1
                            : AppColors.text2,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ),
              ],
            );
          }),
        ),
      ),
    );
  }
}
