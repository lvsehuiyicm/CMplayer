import 'dart:async';
import 'dart:io' show File;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/utils/breakpoints.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/detail_source_queue.dart';
import 'package:ds_player/common/widgets/vod_card.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/common/widgets/vod_card_layout_controller.dart';
import 'package:ds_player/common/widgets/skeleton_grid.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 海报宽高比（宽:高 = 0.72，≈5:7 贴近 2:3 海报源，cover 裁切 <4% 无感）。
/// 全项目唯一的比例常量：热播横滑行等外部布局复算封面高度必须用它，
/// 禁止再手写数字面量（AUDIT §L2）
const double kPosterAspectRatio = 0.72;

/// 网格卡文字区附加高度（标题行 + 上下留白的经验值，宽:高复算的加项）
const double kCardTextExtent = 24.0;

/// 响应式列数：>Bp.tablet 按宽算（clamp 4-10），>Bp.phone 取 4，否则 3。
/// 全项目唯一的列数实现（home/vod/favorite/search 共用）。
/// TV/横屏档（原型 02 grid6）优先：约 6 列档（除数 138 按调用方传视口
/// 全宽的口径校准）——壳 Rail + 筛选列占宽后内容区只有 ~700dp（<
/// Bp.tablet 会掉档），故不走宽度断点直接按横屏形态算。
int vodGridColumns(double width) {
  if (isLandscapeUiForm) {
    return (width / 138).clamp(5, 10).floor();
  }
  return width > Bp.tablet
      ? (width / 170).clamp(4, 10).floor()
      : width > Bp.phone
      ? 4
      : 3;
}

SliverGridDelegate vodGridDelegate(double width) {
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: vodGridColumns(width),
    mainAxisSpacing: 4,
    crossAxisSpacing: 6,
    // 海报容器 0.72（≈5:7，贴近 2:3 海报源，cover 裁切 <4% 无感），
    // 文字区单行紧凑：原 0.75/1.32 偏长、0.8/1.12 又裁图严重，此为折中
    childAspectRatio: 0.75 / 1.25,
  );
}

/// 滚动预取余量（docs/ui/VOD-PERF-OPT-DESIGN.md P1-1）：布局行高 × 2，
/// 提前两屏把下一批图片送进下载队列，滑到时图已就位。列表流布局行高
/// 小于网格估算，多预取无害（限宽后单图纹理 <1MB，两屏 <25MB）。
ScrollCacheExtent vodCacheExtent(
  double width, {
  EdgeInsetsGeometry padding = const EdgeInsets.all(6),
}) {
  final cols = vodGridColumns(width);
  final pad = padding.resolve(TextDirection.ltr).horizontal;
  final cellW = (width - pad - (cols - 1) * 6) / cols;
  final rowH = cellW / (0.75 / 1.25) + 4; // 海报网格行高（aspect 0.6）+ 行距
  return ScrollCacheExtent.pixels(rowH * 2);
}

/// 网格类布局的 delegate（grid/posterLarge/still；其余布局为列表流不走此）。
/// [contentWidth] = 参与布局的净宽（含 padding 的视口宽）
SliverGridDelegate vodLayoutDelegate(
  VodCardLayout layout,
  double contentWidth, {
  EdgeInsetsGeometry padding = const EdgeInsets.all(6),
}) {
  final pad = padding.resolve(TextDirection.ltr);
  switch (layout) {
    case VodCardLayout.posterLarge:
      return SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: contentWidth > Bp.tablet ? 3 : 2,
        mainAxisSpacing: 4,
        crossAxisSpacing: 6,
        childAspectRatio: 0.75 / 1.25,
      );
    case VodCardLayout.still:
      final cols = contentWidth > Bp.tablet ? 3 : 2;
      final cellW = (contentWidth - pad.horizontal - (cols - 1) * 6) / cols;
      return SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: cols,
        mainAxisSpacing: 4,
        crossAxisSpacing: 6,
        // 行高 = 16:9 图 + 底部文字行 ~24
        childAspectRatio: cellW / (cellW * 9 / 16 + 24),
      );
    default:
      return vodGridDelegate(contentWidth);
  }
}

/// 网格类布局的单卡构建（list/compact/text/wide 的列表流单卡见
/// VodGridSliver 内部 switch）
Widget vodGridCardOf(
  VodCardLayout layout,
  T4Vod vod, {
  required ValueChanged<T4Vod> onTap,
  String? subtitle,
  FocusNode? focusNode,
  bool marquee = true,
  VoidCallback? onLongPress,
  // 焦点海报回调（详情预取：焦点落到卡片上时触发；null = 不预取）
  ValueChanged<T4Vod>? onFocusCard,
}) {
  // 局部定格后闭包内可提升（直接捕获可空参数调 onFocusCard 会报空安全）
  final focusCard = onFocusCard;
  return switch (layout) {
    VodCardLayout.still => VodCardStillItem(
      vod: vod,
      subtitle: subtitle,
      onTap: () => onTap(vod),
      onLongPress: onLongPress,
      marquee: marquee,
      onFocusChange: focusCard == null
          ? null
          : (focused) {
              if (focused) focusCard(vod);
            },
    ),
    _ => VodCard(
      vod: vod,
      subtitle: subtitle,
      onTap: () => onTap(vod),
      onLongPress: onLongPress,
      focusNode: focusNode,
      marquee: marquee,
      onFocusChange: focusCard == null
          ? null
          : (focused) {
              if (focused) focusCard(vod);
            },
    ),
  };
}

/// 列表流布局的单卡构建（紧凑/宽幅/文本/图文）
Widget vodListCardOf(
  VodCardLayout layout,
  T4Vod vod, {
  required ValueChanged<T4Vod> onTap,
  String? subtitle,
  bool marquee = true,
  VoidCallback? onLongPress,
  // 焦点海报回调（详情预取：焦点落到卡片上时触发；null = 不预取）
  ValueChanged<T4Vod>? onFocusCard,
}) {
  // 局部定格后闭包内可提升（直接捕获可空参数调 onFocusCard 会报空安全）
  final focusCard = onFocusCard;
  final ValueChanged<bool>? focusChange = focusCard == null
      ? null
      : (focused) {
          if (focused) focusCard(vod);
        };
  return switch (layout) {
    VodCardLayout.compact => VodCardCompactItem(
      vod: vod,
      subtitle: subtitle,
      onTap: () => onTap(vod),
      onLongPress: onLongPress,
      marquee: marquee,
      onFocusChange: focusChange,
    ),
    VodCardLayout.wide => VodCardWideItem(
      vod: vod,
      subtitle: subtitle,
      onTap: () => onTap(vod),
      onLongPress: onLongPress,
      marquee: marquee,
      onFocusChange: focusChange,
    ),
    VodCardLayout.text => VodCardTextItem(
      vod: vod,
      subtitle: subtitle,
      onTap: () => onTap(vod),
      onLongPress: onLongPress,
      marquee: marquee,
      onFocusChange: focusChange,
    ),
    _ => VodCardListItem(
      vod: vod,
      subtitle: subtitle,
      onTap: () => onTap(vod),
      onLongPress: onLongPress,
      marquee: marquee,
      onFocusChange: focusChange,
    ),
  };
}

/// 骨架屏（列数随宽度响应）
class VodSkeletonGrid extends StatelessWidget {
  const VodSkeletonGrid({super.key}) : _width = null;

  /// 用已知宽度（如 LayoutBuilder constraints）计算列数
  const VodSkeletonGrid.fromWidth(this._width, {super.key});

  final double? _width;

  @override
  Widget build(BuildContext context) {
    return SkeletonGrid(
      columns: vodGridColumns(_width ?? MediaQuery.sizeOf(context).width),
    );
  }
}

/// 横图卡片自动排版（xu 2026-12-10 拍板）：分类列表的海报以横图为主时，
/// 该列表改一排两个横向卡、图完整显示（contain 不裁）；竖图列表原样不动。
/// 判定取前几张海报宽高比的中位数，结果按列表指纹会话缓存（切 tab/重进
/// 不重判、不跳变）。只在 VodGridSliver.autoWideCards 开启的页面生效。

/// 横图判定阈值：中位宽高比大于此值算横图列表（16:9≈1.78、4:3≈1.33；
/// 竖海报≈0.72，阈值取 1.15 远离两边，方形图不误判）
const double kWideCardAspectThreshold = 1.15;

/// 判定采样海报张数（取前几张有图的条目）
const int kWideCardProbeCount = 5;

/// 宽高比样本是否判横图列表：中位数大于阈值；空样本（图全挂/无图）判竖图
bool isLandscapeAspectList(List<double> aspects) {
  if (aspects.isEmpty) return false;
  final sorted = [...aspects]..sort();
  final mid = sorted.length ~/ 2;
  final median = sorted.length.isOdd
      ? sorted[mid]
      : (sorted[mid - 1] + sorted[mid]) / 2;
  return median > kWideCardAspectThreshold;
}

/// 列表指纹：前 3 条的 id+图（翻页追加不改变指纹，切分类必变）
String wideCardListFingerprint(List<T4Vod> items) =>
    items.take(3).map((v) => '${v.vodId}|${v.vodPic}').join('~');

/// 探一张海报的宽高比（宽/高）；探不到回 null。走与上屏同一条缓存
/// （T4ImageCache.fetchFile 在途去重，探针与卡片下载共享同一份）；
/// 解码缩到宽 64 只取比例，不占大图纹理。
Future<double?> _probePicAspect(String rawPic) async {
  if (rawPic.isEmpty) return null;
  try {
    final ImageProvider provider;
    final assetKey = t4AssetKey(rawPic);
    if (assetKey != null) {
      provider = ResizeImage(AssetImage(assetKey), width: 64);
    } else {
      final (:url, :headers) = parseT4PicUrl(rawPic);
      final File? file = await T4ImageCache.fetchFile(
        url,
        headers,
        priority: false,
      );
      if (file == null) return null;
      provider = ResizeImage(FileImage(file), width: 64);
    }
    final completer = Completer<double?>();
    final stream = provider.resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        stream.removeListener(listener);
        final h = info.image.height;
        if (!completer.isCompleted) {
          completer.complete(h == 0 ? null : info.image.width / h);
        }
      },
      onError: (_, _) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete(null);
      },
    );
    stream.addListener(listener);
    return await completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () => null,
    );
  } catch (_) {
    return null;
  }
}

/// 横图判定会话缓存：指纹 → 是否横图列表；在途去重
abstract final class WideCardDecision {
  static final Map<String, bool> _decided = {};
  static final Map<String, Future<bool>> _inflight = {};

  static bool? peek(String fingerprint) => _decided[fingerprint];

  static Future<bool> decide(String fingerprint, List<T4Vod> items) {
    final done = _decided[fingerprint];
    if (done != null) return Future.value(done);
    return _inflight.putIfAbsent(fingerprint, () async {
      final pics = items
          .map((v) => v.vodPic)
          .where((p) => p.isNotEmpty)
          .take(kWideCardProbeCount)
          .toList();
      final probed = await Future.wait(pics.map(_probePicAspect));
      final wide = isLandscapeAspectList([
        for (final a in probed)
          if (a != null) a,
      ]);
      _decided[fingerprint] = wide;
      _inflight.remove(fingerprint);
      return wide;
    });
  }
}

/// 卡片 sliver（home/vod/favorite/search 共用）：按全局布局设置渲染
/// 海报网格 / 图文列表 / 无图文本三种形态
class VodGridSliver extends StatelessWidget {
  const VodGridSliver({
    super.key,
    required this.items,
    required this.onTap,
    this.subtitleOf,
    this.padding = const EdgeInsets.all(8),
    this.firstCardFocusNode,
    this.onFocusCard,
    this.autoWideCards = false,
  });

  final List<T4Vod> items;
  final ValueChanged<T4Vod> onTap;

  /// 卡片副标题（默认 remarks）
  final String? Function(T4Vod)? subtitleOf;
  final EdgeInsetsGeometry padding;

  /// 首卡外部焦点节点（TV/横屏进分类后焦点落首卡而非筛选左栏，2026-09-25
  /// 评估拍板）；null 不透传。仅 VodCard 主分支消费（列表流/Still 忽略）
  final FocusNode? firstCardFocusNode;

  /// 焦点海报回调（详情预取：焦点落到卡片上时触发；null = 不预取）
  final ValueChanged<T4Vod>? onFocusCard;

  /// 横图卡片自动排版（分类页开）：海报以横图为主的列表改一排两个横向卡、
  /// 图完整显示；竖图列表与关闭时完全一致。默认关（首页/搜索/文件浏览不动）
  final bool autoWideCards;

  @override
  Widget build(BuildContext context) {
    // 布局经全局 Rx 控制器 Obx 依赖读取：切布局只重建本 sliver
    // （原读 Pref + 页面 forceAppUpdate 全 App 重建，AUDIT §I2）
    return Obx(() {
      final layout = vodCardLayout.layout.value;
      final width = MediaQuery.sizeOf(context).width;
      // 横图自动排版只接管竖海报网格两档；用户自选横向剧照/列表流不干预
      if (autoWideCards &&
          (layout == VodCardLayout.grid ||
              layout == VodCardLayout.posterLarge)) {
        return _AutoWideGridSliver(
          items: items,
          fallback: () => SliverPadding(
            padding: padding,
            sliver: _posterGridSliver(layout, width),
          ),
          wideBuilder: () => SliverPadding(
            padding: padding,
            sliver: _wideGridSliver(width),
          ),
        );
      }
      return SliverPadding(
        padding: padding,
        sliver: switch (layout) {
          // 海报网格 / 大海报 / 横向剧照：网格形态
          VodCardLayout.grid ||
          VodCardLayout.posterLarge ||
          VodCardLayout.still => _posterGridSliver(layout, width),
          // 图文列表 / 紧凑列表 / 无图文字 / 宽幅卡片：单列列表流
          _ => _listSliver(layout),
        },
      );
    });
  }

  /// 海报网格形态（grid/posterLarge/still 共用，原 build 网格分支）
  Widget _posterGridSliver(VodCardLayout layout, double width) {
    return SliverGrid.builder(
      gridDelegate: vodLayoutDelegate(layout, width, padding: padding),
      itemCount: items.length,
      itemBuilder: (context, i) {
        final vod = items[i];
        // 底部只放名字；remarks 已在封面右上角标显示，不再重复
        return vodGridCardOf(
          layout,
          vod,
          // 点击即登记所在列表（todo9#3 续播下一部的「来源列表」）
          onTap: (v) {
            DetailSourceQueue.register(items);
            onTap(v);
          },
          subtitle: subtitleOf?.call(vod),
          focusNode: i == 0 ? firstCardFocusNode : null,
          onFocusCard: onFocusCard,
        );
      },
    );
  }

  /// 列表流形态（原 build 列表分支）
  Widget _listSliver(VodCardLayout layout) {
    return SliverList.builder(
      itemCount: items.length,
      itemBuilder: (context, i) {
        final vod = items[i];
        return Padding(
          padding: EdgeInsets.only(
            // 宽幅卡片自带分量，间距略大
            bottom: layout == VodCardLayout.wide ? 8 : 4,
          ),
          child: vodListCardOf(
            layout,
            vod,
            // 点击即登记所在列表（同网格分支）
            onTap: (v) {
              DetailSourceQueue.register(items);
              onTap(v);
            },
            subtitle: subtitleOf?.call(vod),
            onFocusCard: onFocusCard,
          ),
        );
      },
    );
  }

  /// 横图列表形态：一排两个横向卡（still 同款 delegate），图完整显示不裁
  Widget _wideGridSliver(double width) {
    final focusCard = onFocusCard;
    return SliverGrid.builder(
      gridDelegate: vodLayoutDelegate(
        VodCardLayout.still,
        width,
        padding: padding,
      ),
      itemCount: items.length,
      itemBuilder: (context, i) {
        final vod = items[i];
        return VodCardStillItem(
          vod: vod,
          subtitle: subtitleOf?.call(vod),
          fit: BoxFit.contain,
          onTap: () {
            DetailSourceQueue.register(items);
            onTap(vod);
          },
          onFocusChange: focusCard == null
              ? null
              : (focused) {
                  if (focused) focusCard(vod);
                },
        );
      },
    );
  }
}

/// 横图判定包装：判定落定前渲染原海报网格（海报尚在下载，切换发生在
/// 首屏图基本就位前）；判横图后切宽卡网格。判定按指纹会话缓存，
/// 切 tab/翻页追加不重判。
class _AutoWideGridSliver extends StatefulWidget {
  const _AutoWideGridSliver({
    required this.items,
    required this.fallback,
    required this.wideBuilder,
  });

  final List<T4Vod> items;
  final Widget Function() fallback;
  final Widget Function() wideBuilder;

  @override
  State<_AutoWideGridSliver> createState() => _AutoWideGridSliverState();
}

class _AutoWideGridSliverState extends State<_AutoWideGridSliver> {
  String _fingerprint = '';
  bool _wide = false;

  @override
  void initState() {
    super.initState();
    _syncDecision();
  }

  @override
  void didUpdateWidget(_AutoWideGridSliver oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncDecision();
  }

  void _syncDecision() {
    final fp = wideCardListFingerprint(widget.items);
    if (fp == _fingerprint) return;
    _fingerprint = fp;
    final known = WideCardDecision.peek(fp);
    if (known != null) {
      _wide = known;
      return;
    }
    _wide = false;
    WideCardDecision.decide(fp, widget.items).then((wide) {
      if (mounted && _fingerprint == fp && wide != _wide) {
        setState(() => _wide = wide);
      }
    });
  }

  @override
  Widget build(BuildContext context) =>
      _wide ? widget.wideBuilder() : widget.fallback();
}

/// 非 sliver 的 7 布局内嵌渲染（搜索热搜等外层已有滚动容器的场景）：
/// 网格布局 shrinkWrap 不自滚，列表布局为 Column 流
class VodLayoutView extends StatelessWidget {
  const VodLayoutView({
    super.key,
    required this.items,
    required this.onTap,
    this.subtitleOf,
    this.padding = EdgeInsets.zero,
    this.maxCount,
    this.layoutOverride,
  });

  final List<T4Vod> items;
  final ValueChanged<T4Vod> onTap;

  /// 卡片副标题（默认 remarks）
  final String? Function(T4Vod)? subtitleOf;
  final EdgeInsetsGeometry padding;

  /// 最多渲染条数（热搜等截断场景）
  final int? maxCount;

  /// 布局覆盖（热搜等持有独立布局键的场景传值；null = 跟随点播全局布局）。
  /// 不传时内部读全局 Rx 控制器——自带独立布局键的调用方若不传本参数，
  /// 切布局只会改自己的记忆值、渲染纹丝不动（热搜失效实锤 2026-09-17）
  final VodCardLayout? layoutOverride;

  @override
  Widget build(BuildContext context) {
    // 布局经全局 Rx 控制器 Obx 依赖读取（同 VodGridSliver）；有覆盖值时
    // 依赖由调用方 Obx 订阅（覆盖值变化即重建本组件）。
    // 全局布局无条件先读——Obx 不能零依赖（?? 左侧短路会红屏）
    return Obx(() {
      final globalLayout = vodCardLayout.layout.value;
      final layout = layoutOverride ?? globalLayout;
      // 字段不做类型提升，先落局部变量
      final n = maxCount;
      final list = n == null ? items : items.take(n).toList();
      final width = MediaQuery.sizeOf(context).width;
      if (layout == VodCardLayout.grid ||
          layout == VodCardLayout.posterLarge ||
          layout == VodCardLayout.still) {
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: padding,
          gridDelegate: vodLayoutDelegate(layout, width, padding: padding),
          itemCount: list.length,
          itemBuilder: (context, i) => vodGridCardOf(
            layout,
            list[i],
            // 点击即登记所在列表（同 VodGridSliver）
            onTap: (v) {
              DetailSourceQueue.register(items);
              onTap(v);
            },
            subtitle: subtitleOf?.call(list[i]),
          ),
        );
      }
      return Padding(
        padding: padding,
        child: Column(
          children: [
            for (final vod in list)
              Padding(
                padding: EdgeInsets.only(
                  bottom: layout == VodCardLayout.wide ? 8 : 4,
                ),
                child: vodListCardOf(
                  layout,
                  vod,
                  onTap: (v) {
                    DetailSourceQueue.register(items);
                    onTap(v);
                  },
                  subtitle: subtitleOf?.call(vod),
                ),
              ),
          ],
        ),
      );
    });
  }
}

/// 触底加载 footer 四态：加载中转圈 / 失败点击重试 / 到底小灰字 / 空闲留白
/// （state 语义来自 PagedController.loadMoreState：0 空闲 1 加载中 2 失败）
class LoadMoreFooter extends StatelessWidget {
  const LoadMoreFooter({
    super.key,
    required this.state,
    required this.hasNext,
    this.showEndHint = true,
    this.onRetry,
  });

  final int state;
  final bool hasNext;

  /// 到底提示开关：首屏 loading / 空列表时不显示「没有更多了」
  final bool showEndHint;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final Widget? content;
    if (state == 1) {
      content = const Padding(
        padding: EdgeInsets.all(12),
        child: Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    } else if (state == 2) {
      content = Padding(
        padding: const EdgeInsets.all(12),
        child: Center(
          // TV：网格加载失败重试（DsFocusBox 补焦点 + autofocus 直达）
          child: DsFocusBox(
            onActivate: onRetry,
            child: InkWell(
              onTap: onRetry,
              autofocus: true,
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                child: Text(
                  '加载失败，点击重试',
                  style: TextStyle(fontSize: 12, color: AppColors.text2),
                ),
              ),
            ),
          ),
        ),
      );
    } else if (!hasNext && showEndHint) {
      content = Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Center(
          child: Text(
            '没有更多了',
            style: TextStyle(fontSize: 12, color: AppColors.text3),
          ),
        ),
      );
    } else {
      content = null;
    }
    return SliverToBoxAdapter(
      child: Column(
        children: [?content, const SizedBox(height: 12)],
      ),
    );
  }
}
