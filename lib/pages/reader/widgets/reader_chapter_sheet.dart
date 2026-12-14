import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 章节列表面板（小说/漫画共用，docs/reader/READER-DESIGN.md §3.3）：
/// 3702 章级 ListView.builder 天然懒加载，itemExtent 固定可精确跳转当前章。
/// 章节数据走 ReaderController 抽象（在线 detail 线路 / 离线书架 meta）。
abstract final class ReaderChapterSheet {
  static const double _itemExtent = 48;

  static Future<void> show(BuildContext context) {
    final current = Get.find<ReaderController>().chapterIndex;
    return showAppSheetBox(
      context,
      backgroundColor: AppColors.bgSurface,
      builder: (_) => SizedBox(
        height: MediaQuery.of(context).size.height * 0.6,
        child: _ChapterSheet(initialChapter: current),
      ),
    );
  }
}

class _ChapterSheet extends StatelessWidget {
  const _ChapterSheet({required this.initialChapter});

  final int initialChapter;

  @override
  Widget build(BuildContext context) {
    final reader = Get.find<ReaderController>();
    return Obx(() {
      final episodes = reader.chapterTitles;
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Row(
              children: [
                Text('章节列表',
                    style: TextStyle(
                        color: AppColors.text1,
                        fontSize: 15,
                        fontWeight: FontWeight.w600)),
                const Spacer(),
                Text('${episodes.length} 章',
                    style: TextStyle(color: AppColors.text2, fontSize: 13)),
              ],
            ),
          ),
          _ChapterSearch(initialChapter: initialChapter, episodes: episodes),
        ],
      );
    });
  }
}

/// 搜索框 + 过滤后列表（搜索为空展示全量；3700 章级 builder 懒加载）
class _ChapterSearch extends StatefulWidget {
  const _ChapterSearch({required this.initialChapter, required this.episodes});

  final int initialChapter;
  final List<String> episodes;

  @override
  State<_ChapterSearch> createState() => _ChapterSearchState();
}

class _ChapterSearchState extends State<_ChapterSearch> {
  final _ctrl = TextEditingController();

  List<int> get _filtered {
    final q = _ctrl.text.trim();
    if (q.isEmpty) {
      return List.generate(widget.episodes.length, (i) => i);
    }
    return [
      for (var i = 0; i < widget.episodes.length; i++)
        if (widget.episodes[i].contains(q)) i,
    ];
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filtered;
    return Expanded(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
            child: ClearableTextField(
              controller: _ctrl,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                hintText: '搜索章节名',
                prefixIcon: Icon(Icons.search, size: 20),
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Text('没有匹配的章节',
                        style: TextStyle(color: AppColors.text2)))
                : _ChapterList(
                    episodes: widget.episodes,
                    indices: filtered,
                    initialChapter: widget.initialChapter,
                  ),
          ),
        ],
      ),
    );
  }
}

/// ScrollController 挂 State：面板开关频繁，build 里新建会泄漏。
/// [indices] 展示的章节序号（搜索过滤后），跳章按原序号。
class _ChapterList extends StatefulWidget {
  const _ChapterList({
    required this.episodes,
    required this.indices,
    required this.initialChapter,
  });

  final List<String> episodes;
  final List<int> indices;
  final int initialChapter;

  @override
  State<_ChapterList> createState() => _ChapterListState();
}

class _ChapterListState extends State<_ChapterList> {
  late final ScrollController _scroll = ScrollController(
    initialScrollOffset:
        (widget.indices.indexOf(widget.initialChapter) *
                ReaderChapterSheet._itemExtent)
            .clamp(0.0, double.maxFinite),
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      itemExtent: ReaderChapterSheet._itemExtent,
      controller: _scroll,
      itemCount: widget.indices.length,
      itemBuilder: (context, i) {
        final chapter = widget.indices[i];
        final isCurrent = chapter == widget.initialChapter;
        return InkWell(
          onTap: () {
            Get.back();
            Get.find<ReaderController>().openChapter(chapter);
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            alignment: Alignment.centerLeft,
            child: Row(
              children: [
                if (isCurrent)
                  Container(
                    width: 3,
                    height: 14,
                    margin: const EdgeInsets.only(right: 8),
                    color: AppColors.primary,
                  ),
                Expanded(
                  child: Text(
                    widget.episodes[chapter],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      color:
                          isCurrent ? AppColors.primary : AppColors.text1,
                    ),
                  ),
                ),
                if (isCurrent)
                  Icon(Icons.bookmark, size: 16, color: AppColors.primary),
              ],
            ),
          ),
        );
      },
    );
  }
}
