import 'package:ds_player/pages/reader/page_compositor.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:flutter/widgets.dart';

/// 翻页模式正文（READER-UPGRADE-DESIGN.md §6.1 + 用户实锤补章题）：
/// 水平 PageView，置于固定章题（view 层 _ChapterHeader）之下——页面内
/// 边距只含三向边距（topInset/章题高由外层 Column 消费）。
/// 「左右滑动」= 默认推挤转场；「覆盖」= 离场页钉住补偿，**手势与点击
/// 分区两者完全一致**（评审实锤：禁 vertical——并列语义要求手势相同）。
class NovelPageBody extends StatelessWidget {
  const NovelPageBody({
    super.key,
    required this.controller,
    required this.pages,
    required this.settings,
    required this.palette,
    required this.cover,
    required this.onPageChanged,
  });

  final PageController controller;
  final List<ReaderPageLayout> pages;
  final NovelReaderSettings settings;
  final ReaderPalette palette;
  final bool cover;
  final ValueChanged<int> onPageChanged;

  @override
  Widget build(BuildContext context) {
    final style = PageLayoutStyle(
      fontSize: settings.fontSize,
      bold: settings.bold,
      fontFamily: settings.fontFamily,
      letterSpacing: settings.letterSpacing,
      lineHeight: settings.lineHeight,
      paraSpacing: settings.paraSpacing,
    );
    return PageView.builder(
      controller: controller,
      itemCount: pages.length,
      onPageChanged: onPageChanged,
      itemBuilder: (context, i) {
        final page = buildReaderPageContent(
          page: pages[i],
          settings: settings,
          style: style,
          textColor: palette.text,
        );
        return cover
            ? _PinnedPage(controller: controller, index: i, child: page)
            : page;
      },
    );
  }
}

/// 单页行盒渲染（PageView 与仿真翻页层共用同一份视觉，改样式两处一致）。
Widget buildReaderPageContent({
  required ReaderPageLayout page,
  required NovelReaderSettings settings,
  required PageLayoutStyle style,
  required Color textColor,
}) {
  return Padding(
    // 版心三向边距 + 4：与排版 viewport 扣除一致（view 层计算处同式）
    padding: EdgeInsets.fromLTRB(
      settings.pageMargin,
      settings.vMarginTop,
      settings.pageMargin,
      settings.vMarginBottom + 4,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final line in page.lines)
          line.isBlank
              ? SizedBox(height: line.height)
              : Text(
                  line.text,
                  style: style.textStyle(color: textColor),
                  maxLines: 1,
                  softWrap: false,
                  textDirection: TextDirection.ltr,
                ),
      ],
    ),
  );
}

/// cover 转场补偿：PageView 默认「推挤」（两页一起动）。给**离场页**
/// （pageOffset ∈ (-1, 0)，正向左滑出）按偏移反向 TranslateX 钉在原位，
/// 入场页自右侧滑入盖过它——经典 parallax 补偿（设计稿 §6.1，~20 行）。
class _PinnedPage extends StatelessWidget {
  const _PinnedPage({
    required this.controller,
    required this.index,
    required this.child,
  });

  final PageController controller;
  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, child) {
        var dx = 0.0;
        if (controller.hasClients && controller.position.haveDimensions) {
          final delta = (controller.page ?? 0) - index;
          if (delta < 0 && delta > -1) {
            dx = delta * controller.position.viewportDimension;
          }
        }
        return Transform.translate(offset: Offset(dx, 0), child: child);
      },
      child: child,
    );
  }
}
