import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/common/scope_args.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/widgets/vod_grid.dart';
import 'package:ds_player/pages/shared/vod_layout_sheet.dart';
import 'package:ds_player/utils/duration_utils.dart';
import 'package:ds_player/common/widgets/vod_card.dart'
    show VodCardLayout, vodCardLayoutFromPref;
import 'package:ds_player/pages/detail/detail_controller.dart' show DetailArgs;
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key});

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> with ScopeArgsMixin {
  final HistoryService service = Get.find<HistoryService>();

  @override
  String get scopeFullRoute => Routes.history;

  @override
  void initState() {
    super.initState();
    parseScopeArgs();
    UiActions.bindScope('history', {
      'history.layout': _pickLayout,
      'history.view_all': viewAll,
      'history.clear': _confirmClear,
    });
  }

  /// 当前接口的源 key 集（3.0.8：历史只显示当前接口的——sites 正是
  /// 当前接口/文件夹/不使用接口三种形态下的源全集，_rebuildSites
  /// 严格单选重建）。读 sites 的 Rx 值，Obx 内调用可随切接口刷新
  Set<String> get _currentSiteKeys =>
      SiteController.to.sites.map((s) => s.key).toSet();

  /// 按当前接口过滤（与特化 tab 的 scope 过滤叠加，互不影响）
  List<MapEntry<String, dynamic>> get _visibleEntries {
    final keys = _currentSiteKeys;
    return filterByScope(service.sortedEntries).where((e) {
      final site = e.value['site'];
      return site is Map && keys.contains(site['key']?.toString());
    }).toList();
  }

  /// 清空当前接口的历史（只清看得见的，不动其他接口的记录）
  Future<void> _confirmClear() async {
    if (await confirmAction(
      context,
      content: '确定清空当前接口的观看历史？',
      confirmText: '清空',
    )) {
      await service.clearEntries(_visibleEntries.map((e) => e.key));
    }
  }

  /// 布局以 State 字段驱动（setState 必然刷新）；Pref 仅做持久化。
  /// 依赖「build 内读 Pref + setState」的组合在 Obx 页面上实测不即时刷新
  /// 页内布局 Rx：Obx 消费依赖读取，切布局自动重建（不再 forceAppUpdate）
  final Rx<VodCardLayout> _layout = vodCardLayoutFromPref(
    Pref.historyCardLayout,
  ).obs;

  /// 删除模式（3.0.9，xu 2026-12-13）：点删除按钮进入——每个封面
  /// 右上角出 × 删单个，顶栏出「全部删除」+「完成」；平时不显示 ×
  final RxBool _deleteMode = false.obs;

  Future<void> _pickLayout() async {
    final picked = await showVodLayoutPicker<VodCardLayout>(
      context,
      current: _layout.value,
    );
    if (picked == null || picked == _layout.value) return;
    _layout.value = picked;
    Pref.setHistoryCardLayout(picked.name);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: Text(scopeFiltered ? '观看历史 · $scopeLabel' : '观看历史'),
        bottom: scopeBar(context),
        actions: [
          IconButton(
            tooltip: '布局',
            icon: const Icon(Icons.grid_view_outlined, size: 20),
            onPressed: _pickLayout,
          ),
          // 清空按钮仅全量态显示（语义同收藏页裁决）。
          // ⚠️ 必须先读 Rx 再判 scopeFiltered：&& 短路会让过滤态的 Obx
          // 零依赖 → GetX improper use 红条盖 AppBar（2026-10-03 实锤）
          Obx(
            () {
              final hasItems = _visibleEntries.isNotEmpty;
              final deleting = _deleteMode.value;
              if (!hasItems && !deleting) return const SizedBox.shrink();
              if (deleting) {
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: hasItems ? _confirmClear : null,
                      child: const Text('全部删除'),
                    ),
                    TextButton(
                      onPressed: () => _deleteMode.value = false,
                      child: const Text('完成'),
                    ),
                  ],
                );
              }
              return IconButton(
                tooltip: '删除历史',
                icon: const Icon(Icons.delete_outline, size: 20),
                onPressed: () => _deleteMode.value = true,
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Obx(() {
          final entries = _visibleEntries;
          final deleting = _deleteMode.value;
          if (entries.isEmpty) {
            // 过滤态空态差异化（同收藏页；历史含阅读进度，小说 tab 天然覆盖）
            if (scopeFiltered) {
              return EmptyState(
                scopeHasNovelOrComic
                    ? '该范围内暂无观看记录\n小说/漫画内容的历史与阅读进度在书架'
                    : '该范围内暂无观看记录',
              );
            }
            return const EmptyState('当前接口暂无观看记录');
          }
          final layout = _layout.value;
          final width = MediaQuery.sizeOf(context).width;
          final isGrid =
              layout == VodCardLayout.grid ||
              layout == VodCardLayout.posterLarge ||
              layout == VodCardLayout.still;

          Widget entryCard(Map item, String entryKey) {
            final site = SiteController.to.byKey(
              (item['site'] is Map ? item['site']['key']?.toString() : null) ??
                  '',
            );
            final eps = item['episodeIndex'] as int? ?? 0;
            final position = item['position'] as int? ?? 0;
            final duration = item['duration'] as int? ?? 0;
            final time = DateTime.fromMillisecondsSinceEpoch(
              item['time'] as int? ?? 0,
            );
            final progress = duration > 0
                ? (position / duration).clamp(0.0, 1.0)
                : 0.0;
            final sourceName = site?.name ?? '源已删除';
            final vod = T4Vod(
              vodId: item['vodId']?.toString() ?? '',
              vodName: item['vodName']?.toString() ?? '',
              vodPic: item['vodPic']?.toString() ?? '',
              vodRemarks: item['vodRemarks']?.toString() ?? '',
            );
            void open() {
              if (site == null) {
                SmartDialog.showToast('原源已删除，无法打开');
                return;
              }
              Get.toNamed(
                Routes.detail,
                arguments: DetailArgs(siteKey: site.key, vod: vod),
              );
            }

            // 进度呈现（Q2 裁决）：列表类 = 卡下细进度条；网格类 = 封面左上
            // 角进度胶囊。删除交互（Q3 裁决）：统一长按删除（OK 长按/触摸
            // 长按同源，2026-10-07 焦点审计——外层裸 GD 的长按遥控不可达）
            // 网格卡封面角标只留 EP 进度：remarks 角标在右上、无宽度
            // 上限，长 remarks 会横贯顶部与 EP 徽标重叠（xu 2026-12-10
            // 截图）。卡片用无 remarks 副本，remarks 并进副标题行；
            // 进详情仍用原 vod，不丢信息。
            final cardVod = T4Vod(
              vodId: vod.vodId,
              vodName: vod.vodName,
              vodPic: vod.vodPic,
            );
            final card = isGrid
                ? Stack(
                    children: [
                      vodGridCardOf(
                        layout,
                        cardVod,
                        onTap: (_) => open(),
                        subtitle: '$sourceName · 第${eps + 1}集'
                            '${vod.vodRemarks.isNotEmpty ? ' · ${vod.vodRemarks}' : ''}',
                        onLongPress: () => service.remove(entryKey),
                      ),
                      Positioned(
                        left: 4,
                        top: 4,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            'EP${eps + 1}'
                            '${progress > 0 ? ' · ${(progress * 100).round()}%' : ''}',
                            style: const TextStyle(
                              fontSize: 10,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ],
                  )
                : Column(
                    // ListView 无界高度里必须 min，否则撑满视口把进度条
                    // 推到每屏底部
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      vodListCardOf(
                        layout,
                        vod,
                        onTap: (_) => open(),
                        subtitle:
                            '$sourceName · 第${eps + 1}集 · ${DurationUtils.formatClock(Duration(seconds: position))}'
                            ' · ${time.month}/${time.day}',
                        onLongPress: () => service.remove(entryKey),
                      ),
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: progress,
                          minHeight: 3,
                          color: cs.primary,
                          backgroundColor: cs.surfaceContainerHighest,
                        ),
                      ),
                    ],
                  );
            if (!deleting) return card;
            // 删除模式：封面中间垃圾桶，点哪个删哪个（长按删除保留；
            // xu 2026-12-13 定：不要右上角 ×，要中间垃圾桶）
            return Stack(
              alignment: Alignment.center,
              children: [
                card,
                GestureDetector(
                  onTap: () => service.remove(entryKey),
                  child: Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.delete_outline,
                      size: 24,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            );
          }

          Widget list = isGrid
              ? GridView.builder(
                  padding: const EdgeInsets.all(8),
                  gridDelegate: vodLayoutDelegate(
                    layout,
                    width,
                    padding: const EdgeInsets.all(8),
                  ),
                  itemCount: entries.length,
                  itemBuilder: (context, i) =>
                      entryCard(entries[i].value, entries[i].key),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(8),
                  itemCount: entries.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, i) =>
                      entryCard(entries[i].value, entries[i].key),
                );
          return list;
        }),
      ),
    );
  }
}
