import 'dart:io' show File;

import 'package:collection/collection.dart';
import 'package:ds_player/common/density.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/widgets/vod_card.dart'
    show VodCardLayout, vodCardLayoutFromPref;
import 'package:ds_player/common/widgets/vod_grid.dart';
import 'package:ds_player/pages/shared/vod_layout_sheet.dart';
import 'package:ds_player/pages/detail/detail_controller.dart' show DetailArgs;
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/media/txt_export.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/chapter_parser.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show formatBytes;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/txt_codec.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 书架 Tab（docs/reader/BOOKSHELF-DESIGN.md）：统一书柜——下载书/本地导入/在线收藏
/// 三类条目 + 7 种卡片布局 + 搜索 + 双维筛选（形态×来源）+ 存储统计 +
/// 本地 TXT 导入（GBK 编码检测 + 智能断章）+ 导出 TXT。
class ShelfPage extends StatefulWidget {
  const ShelfPage({super.key});

  @override
  State<ShelfPage> createState() => _ShelfPageState();
}

class _ShelfPageState extends State<ShelfPage> {
  /// 布局以 State 字段驱动（favorite_page 同款：Pref 仅持久化）
  /// 页内布局 Rx：Obx 消费依赖读取，切布局自动重建（不再 forceAppUpdate）
  final Rx<VodCardLayout> _layout = vodCardLayoutFromPref(Pref.shelfCardLayout)
      .obs;

  // ===== 筛选状态（session 内记忆，不落盘）=====
  /// 内容形态：0 全部 / 1 小说 / 2 漫画
  int _kindFilter = 0;

  /// 来源：0 全部 / 1 离线（下载+本地）/ 2 在线 / 3 本地导入
  int _sourceFilter = 0;
  bool _searching = false;
  final _searchCtrl = TextEditingController();

  static const _kindLabels = ['全部', '小说', '漫画'];
  static const _sourceLabels = ['全部', '离线', '在线', '本地导入'];

  /// 页级动作（initState 首绑 + build 条目就绪后合并条目 id 覆盖重绑）
  Map<String, VoidCallback> get _pageActions => {
    'shelf.layout': _pickLayout,
    'shelf.clear': _clearAll,
    'shelf.import': _importLocal,
    'shelf.search': _toggleSearch,
    'shelf.stat': _showStorageStat,
    'shelf.open.online': _openFirstOnline,
  };

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('shelf', _pageActions);
  }

  @override
  void dispose() {
    UiActions.unbindOwner('shelf');
    _searchCtrl.dispose();
    super.dispose();
  }

  // ===== 入口动作 =====

  Future<void> _pickLayout() async {
    final picked = await showVodLayoutPicker<VodCardLayout>(
      context,
      current: _layout.value,
    );
    if (picked == null || picked == _layout.value) return;
    _layout.value = picked;
    Pref.setShelfCardLayout(picked.name);
  }

  void _toggleSearch() => setState(() {
    _searching = !_searching;
    if (!_searching) _searchCtrl.clear();
  });

  Future<void> _clearAll() async {
    final service = NovelDownloadService.to;
    if (service.items.isEmpty) return;
    if (await confirmAction(
      context,
      content: '确定清空全部书架？已下载正文与本地导入书将一并删除',
      confirmText: '清空',
    )) {
      await service.clearAll();
      SmartDialog.showToast('书架已清空');
    }
  }

  /// 本地 TXT 导入（BOOKSHELF-DESIGN §3.1）：多选 → 编码检测 → 智能断章
  /// → 按章切文件落盘（复用离线管线）。
  /// file_picker 12：取消返回空列表；默认不带 data 只给路径（大文件防 OOM）
  Future<void> _importLocal() async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['txt'],
    );
    if (picked.isEmpty) return;
    var ok = 0;
    for (final f in picked) {
      final path = f.path;
      if (path == null) continue;
      try {
        final bytes = await File(path).readAsBytes();
        final text = decodeTxtBytes(bytes);
        final chapters = ChapterParser.parse(text);
        final title = p.basenameWithoutExtension(path);
        await NovelDownloadService.to.importLocalBook(
          title: title,
          chapters: [
            for (final c in chapters) (title: c.title, content: c.content),
          ],
        );
        ok++;
      } catch (e) {
        SmartDialog.showToast('《${p.basename(path)}》导入失败：$e');
      }
    }
    if (ok > 0) {
      SmartDialog.showToast('已导入 $ok 本到书架');
    }
  }

  /// 存储统计弹层（正文目录 + 图片缓存 + 清理入口）
  Future<void> _showStorageStat() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('存储占用'),
        content: SizedBox(
          width: 280,
          child: FutureBuilder<(int, int)>(
            future: Future.wait([
              NovelDownloadService.shelfDiskUsage(),
              T4ImageCache.totalSize(),
            ]).then((v) => (v[0], v[1])),
            builder: (context, snap) {
              if (!snap.hasData) {
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                );
              }
              final (books, images) = snap.data!;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _statRow('书籍正文', books),
                  _statRow('图片缓存', images),
                  const SizedBox(height: 10),
                  TextButton.icon(
                    icon: const Icon(Icons.cleaning_services, size: 18),
                    label: const Text('清理图片缓存'),
                    onPressed: () async {
                      await T4ImageCache.clear();
                      SmartDialog.showToast('图片缓存已清理');
                      Get.back();
                    },
                  ),
                ],
              );
            },
          ),
        ),
        actions: [
          TextButton(onPressed: Get.back, child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _statRow(String label, int bytes) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      children: [
        Text(label, style: const TextStyle(fontSize: 13)),
        const Spacer(),
        Text(
          formatBytes(bytes),
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      ],
    ),
  );

  // ===== 列表构建 =====

  @override
  Widget build(BuildContext context) {
    final service = NovelDownloadService.to;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: _searching
            ? ClearableTextField(
                controller: _searchCtrl,
                autofocus: true,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  hintText: '搜索书名/作者',
                  isDense: true,
                  border: InputBorder.none,
                ),
              )
            : const Text('书架'),
        actions: [
          IconButton(
            icon: Icon(_searching ? Icons.search_off : Icons.search, size: 20),
            tooltip: '搜索',
            onPressed: _toggleSearch,
          ),
          IconButton(
            icon: const Icon(Icons.grid_view_outlined, size: 20),
            tooltip: '布局',
            onPressed: _pickLayout,
          ),
          IconButton(
            icon: const Icon(Icons.upload_file_outlined, size: 20),
            tooltip: '导入本地txt',
            onPressed: _importLocal,
          ),
          IconButton(
            icon: const Icon(Icons.storage_outlined, size: 20),
            tooltip: '存储统计',
            onPressed: _showStorageStat,
          ),
          IconButton(
            icon: const Icon(Icons.download_outlined),
            tooltip: '下载管理',
            onPressed: () => Get.toNamed(Routes.downloads),
          ),
          Obx(
            () =>
                // ignore: invalid_use_of_protected_member
                service.items.value.isNotEmpty
                ? IconButton(
                    icon: const Icon(Icons.delete_outline, size: 20),
                    tooltip: '清空书架',
                    onPressed: _clearAll,
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            _filterBar(),
            Expanded(child: _grid(service)),
          ],
        ),
      ),
    );
  }

  /// 双维筛选 chips（形态 × 来源，正交 AND，带计数）
  Widget _filterBar() {
    final service = NovelDownloadService.to;
    return Obx(() {
      // ignore: invalid_use_of_protected_member
      final books = service.items.value.values.toList();
      int count(bool Function(NovelShelfItem) test) => books.where(test).length;
      bool isNovel(NovelShelfItem it) =>
          it.sourceKind != 'comic'; // 现仅书源分形态，下载/本地均 novel
      return Column(
        children: [
          _chipRow(
            _kindLabels,
            _kindFilter,
            (i) => setState(() => _kindFilter = i),
            counts: [
              books.length,
              count(isNovel),
              count((it) => it.sourceKind == 'comic'),
            ],
          ),
          _chipRow(
            _sourceLabels,
            _sourceFilter,
            (i) => setState(() => _sourceFilter = i),
            counts: [
              books.length,
              count((it) => it.kind != ShelfKind.online),
              count((it) => it.kind == ShelfKind.online),
              count((it) => it.kind == ShelfKind.local),
            ],
          ),
        ],
      );
    });
  }

  Widget _chipRow(
    List<String> labels,
    int selected,
    ValueChanged<int> onTap, {
    required List<int> counts,
  }) {
    return SizedBox(
      height: 34,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        itemCount: labels.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final sel = i == selected;
          return ChoiceChip(
            label: Text('${labels[i]} ${counts[i]}'),
            selected: sel,
            labelStyle: TextStyle(
              fontSize: 12,
              color: sel ? Colors.white : AppColors.text2,
            ),
            selectedColor: AppColors.primary,
            showCheckmark: false,
            onSelected: (_) => onTap(i),
          );
        },
      ),
    );
  }

  Widget _grid(NovelDownloadService service) {
    return Obx(() {
      // ignore: invalid_use_of_protected_member
      final all = service.items.value.values.toList()
        ..sort((a, b) => b.shelfTime.compareTo(a.shelfTime));
      final query = _searchCtrl.text.trim().toLowerCase();
      var books = all.where((it) {
        // 形态维
        if (_kindFilter == 1 && it.sourceKind == 'comic') return false;
        if (_kindFilter == 2 && it.sourceKind != 'comic') return false;
        // 来源维
        switch (_sourceFilter) {
          case 1:
            if (it.kind == ShelfKind.online) return false;
          case 2:
            if (it.kind != ShelfKind.online) return false;
          case 3:
            if (it.kind != ShelfKind.local) return false;
        }
        // 搜索
        if (query.isNotEmpty &&
            !it.vodName.toLowerCase().contains(query) &&
            !it.author.toLowerCase().contains(query)) {
          return false;
        }
        return true;
      }).toList();

      if (books.isEmpty && all.isEmpty) {
        return const EmptyState(
          '书架还是空的——在小说源详情页点「下载」，或点上方「导入本地txt」收书进来',
          icon: Icons.menu_book_outlined,
        );
      }
      if (books.isEmpty) {
        return const EmptyState('该筛选下没有书', icon: Icons.filter_alt_off_outlined);
      }

      final layout = _layout.value;
      final width = MediaQuery.sizeOf(context).width;
      final isGrid =
          layout == VodCardLayout.grid ||
          layout == VodCardLayout.posterLarge ||
          layout == VodCardLayout.still;

      // 条目级菜单 id（⋮ 与长按同函数）：覆盖式重绑幂等；id 指向全量列表
      UiActions.bindScope('shelf', {
        ..._pageActions,
        for (var i = 0; i < books.length; i++)
          'shelf.menu.$i': () => _bookMenu(books[i]),
      });

      Widget bookCard(NovelShelfItem item) {
        final vod = T4Vod(
          vodId: item.vodId,
          vodName: item.vodName,
          vodPic: item.vodPic,
          vodRemarks: _remarksOf(item),
        );
        // 长按菜单走卡片内建通道（OK 长按/触摸长按同源，2026-10-07 焦点
        // 审计：外层裸 GD 的长按遥控不可达）
        final entry = isGrid
            ? vodGridCardOf(
                layout,
                vod,
                onTap: (_) => _openBook(item),
                subtitle: _subtitleOf(item),
                onLongPress: () => _bookMenu(item),
              )
            : vodListCardOf(
                layout,
                vod,
                onTap: (_) => _openBook(item),
                subtitle: _subtitleOf(item),
                onLongPress: () => _bookMenu(item),
              );
        // 列表族行尾 ⋮：菜单入口显性化（原型 09；长按入口保留，只增不减）。
        // entry 必须是非 positioned 子项（SliverList item 高度无界，
        // Stack 全 positioned 子项会炸 size.isFinite 断言）
        if (isGrid) return entry;
        return Stack(
          children: [
            entry,
            Positioned(
              right: 4,
              top: 0,
              bottom: 0,
              child: Center(
                child: SizedBox(
                  width: Ds.iconButtonSize,
                  height: Ds.iconButtonSize,
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      Icons.more_vert,
                      size: Ds.ic3,
                      color: AppColors.text3,
                    ),
                    onPressed: () => _bookMenu(item),
                  ),
                ),
              ),
            ),
          ],
        );
      }

      return isGrid
          ? GridView.builder(
              padding: const EdgeInsets.all(8),
              gridDelegate: vodLayoutDelegate(
                layout,
                width,
                padding: const EdgeInsets.all(8),
              ),
              itemCount: books.length,
              itemBuilder: (context, i) => bookCard(books[i]),
            )
          : ListView.separated(
              padding: const EdgeInsets.all(8),
              itemCount: books.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (context, i) => bookCard(books[i]),
            );
    });
  }

  // ===== 条目文案与交互 =====

  /// 封面右上角标（remarks 位）
  String _remarksOf(NovelShelfItem item) {
    if (item.kind == ShelfKind.online && item.doneCount == 0) {
      return '在线';
    }
    if (item.status == 'downloading' && item.pendingCount > 0) {
      return '下载中 ${item.doneCount}/${item.chapterTotal}';
    }
    if (item.failedCount > 0) return '失败 ${item.failedCount} 章';
    if (item.kind == ShelfKind.local) return '本地 · ${item.chapterTotal} 章';
    return '已下 ${item.doneCount}/${item.chapterTotal}';
  }

  /// 副标题：续读位置 + 百分比
  String _subtitleOf(NovelShelfItem item) {
    if (item.chapterTotal == 0) {
      return item.author.isEmpty ? '在线书 · 点击阅读' : item.author;
    }
    final pct = (item.lastReadChapter / item.chapterTotal * 100)
        .clamp(0, 100)
        .toStringAsFixed(0);
    return '读到 ${item.lastReadChapter + 1}/${item.chapterTotal} 章 · $pct%';
  }

  /// 点击分发：在线条目跳详情阅读；离线/本地书直接进离线阅读。
  /// [autoReader]：直接点击=true（解析完成后自动跳全屏阅读）；长按菜单
  /// 「去下载（选章）」=false（去详情是为了选章下载，不是阅读）
  void _openBook(NovelShelfItem item, {bool autoReader = true}) {
    if (item.kind == ShelfKind.online && item.doneCount == 0) {
      final siteKey = item.site['key']?.toString() ?? '';
      if (siteKey.isEmpty) {
        SmartDialog.showToast('原源信息缺失，请重新收藏');
        return;
      }
      Get.toNamed(
        Routes.detail,
        arguments: DetailArgs(
          siteKey: siteKey,
          vod: T4Vod(
            vodId: item.vodId,
            vodName: item.vodName,
            vodPic: item.vodPic,
            vodRemarks: '',
          ),
          autoReader: autoReader,
        ),
      );
      return;
    }
    _openOffline(item);
  }

  /// 长按菜单（按条目类型分组动作）
  Future<void> _bookMenu(NovelShelfItem item) async {
    final entries = <(String, IconData, String)>[
      // value / icon / label
      if (item.doneCount > 0) ('export', Icons.ios_share, '导出 TXT'),
      if (item.kind == ShelfKind.online)
        ('download', Icons.download, '去下载（选章）'),
      if (item.kind == ShelfKind.shelf) ('update', Icons.update, '检查章节更新'),
      (
        'remove',
        Icons.delete_outline,
        item.kind == ShelfKind.online ? '从书架移除' : '删除',
      ),
    ];
    final action = await showAppSheetBox<String>(
      context,
      backgroundColor: AppColors.bgSurface,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (value, icon, label) in entries)
              ListTile(
                leading: Icon(
                  icon,
                  size: 18,
                  color: value == 'remove' ? AppColors.danger : null,
                ),
                title: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    color: value == 'remove'
                        ? AppColors.danger
                        : AppColors.text1,
                  ),
                ),
                onTap: () => Get.back(result: value),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    final service = NovelDownloadService.to;
    switch (action) {
      case 'export':
        await TxtExporter.export(item);
      case 'download':
        _openBook(item, autoReader: false); // 在线条目 → 详情页发起选章下载
      case 'update':
        final n = await service.checkUpdates(item.key);
        SmartDialog.showToast(switch (n) {
          -1 => '检查失败（源不可达）',
          0 => '暂无更新',
          _ => '新增 $n 章已入队下载',
        });
      case 'remove':
        final ok = await confirmAction(
          context,
          content: '删除《${item.vodName}》？已下载正文将一并删除',
          confirmText: '删除',
        );
        if (ok) {
          await service.remove(item.key);
          SmartDialog.showToast('已删除');
        }
    }
  }

  /// 离线阅读：无 T4 请求，章节表来自 novelShelf meta + 已下文件
  void _openOffline(NovelShelfItem item) {
    if (!Get.isRegistered<ReaderController>()) {
      Get.put(ReaderController());
    }
    Get.find<ReaderController>().enterOffline(item);
    Get.toNamed(Routes.reader);
  }

  /// 自化验收入口：打开第一个可在线阅读的书（书架→详情→自动全屏链路）
  void _openFirstOnline() {
    // ignore: invalid_use_of_protected_member
    final books = NovelDownloadService.to.items.value.values;
    final item = books
        .where(
          (e) => e.kind == ShelfKind.online && e.doneCount == 0,
        )
        .firstOrNull;
    if (item == null) {
      SmartDialog.showToast('书架无可在线阅读的书');
      return;
    }
    _openBook(item);
  }
}
