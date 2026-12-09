import 'package:ds_player/common/density.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/common/widgets/marquee_text.dart';
import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/file_icon.dart';
import 'package:ds_player/utils/vod_name_text.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:material_ui/material_ui.dart';

/// 无图占位图标（docs/t4/FOLDER-DESIGN.md §3.4）：folder 条目 → 文件夹图标；
/// 文件名带可识别扩展名（folder 源的文件条目）→ 对应文件类型图标；
/// 其余（普通源无图影片 / 无扩展名）维持原影片图标，不做视觉回归
IconData vodPlaceholderIcon(T4Vod vod) {
  if (vod.isFolder) return Icons.folder_outlined;
  final icon = fileIcon(vod.vodName);
  return identical(icon, kFallbackFileIcon) ? Icons.movie_outlined : icon;
}

/// 点播卡片布局（对齐参考稿全 7 种）：
/// grid=海报网格 / posterLarge=大海报 / still=横向剧照 / list=图文列表 /
/// compact=紧凑列表 / text=无图文本 / wide=宽幅卡片
enum VodCardLayout {
  grid,
  posterLarge,
  still,
  list,
  compact,
  text,
  wide;

  String get label => switch (this) {
    grid => '海报网格',
    posterLarge => '大海报',
    still => '横向剧照',
    list => '图文列表',
    compact => '紧凑列表',
    text => '无图文字',
    wide => '宽幅卡片',
  };

  IconData get icon => switch (this) {
    grid => Icons.grid_view_outlined,
    posterLarge => Icons.calendar_view_day,
    still => Icons.smart_display_outlined,
    list => Icons.view_list_outlined,
    compact => Icons.reorder,
    text => Icons.subject,
    wide => Icons.crop_16_9,
  };
}

VodCardLayout vodCardLayoutFromPref(String v) {
  for (final e in VodCardLayout.values) {
    if (e.name == v) return e;
  }
  return VodCardLayout.grid;
}

/// T4 海报卡片「放映手册」版：纸白底 + 单层柔影 + 圆角 14；
/// remarks 封面右上角标胶囊；标题单行 + 可选副标题；按压 scale 0.98。
class VodCard extends StatelessWidget {
  const VodCard({
    super.key,
    required this.vod,
    this.onTap,
    this.onLongPress,
    this.subtitle,
    this.focusNode,
    this.marquee = true,
    this.onFocusChange,
  });

  final T4Vod vod;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 外部焦点节点（网格首卡抢焦用，TV/横屏进分类后落首卡）
  final FocusNode? focusNode;

  /// 焦点进出回调（详情预取用），透传 _PressableCard
  final ValueChanged<bool>? onFocusChange;

  /// 副标题（11px 三级灰字），空则不显示
  final String? subtitle;

  /// 标题跑马灯开关（false = 静态截断；搜索结果卡片关闭）
  final bool marquee;

  /// 双击防抖（审计 D）：静态时间戳跨卡片实例生效（列表重建换 State 不失效），
  /// 100ms 内的第二次点击直接忽略，防「双击双开详情页」；长按不受影响
  static DateTime _lastTap = DateTime.fromMillisecondsSinceEpoch(0);

  void _open(BuildContext context) {
    final now = DateTime.now();
    if (now.difference(_lastTap) < const Duration(milliseconds: 100)) return;
    _lastTap = now;
    if (onTap != null) {
      onTap!();
      return;
    }
    Navigator.of(context).pushNamed(Routes.detail, arguments: vod);
  }

  @override
  Widget build(BuildContext context) {
    return _PressableCard(
      onTap: () => _open(context),
      onLongPress: onLongPress,
      focusNode: focusNode,
      onFocusChange: onFocusChange,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(Ds.r3),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _cover(context),
                  // 角标：remarks 优先；动作条目（如设置中心功能卡）补「动作」区分
                  if (vod.vodRemarks.isNotEmpty || vod.isAction)
                    CoverBadge(
                      text: vod.vodRemarks.isNotEmpty ? vod.vodRemarks : '动作',
                    ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 片名跑马灯：溢出才滚动，未溢出为静态文本
                MarqueeText(
                  vod.vodName,
                  enabled: marquee,
                  style: TextStyle(
                    fontSize: Ds.fsBody,
                    height: 1.2,
                    fontWeight: FontWeight.w500,
                    color: AppColors.text1,
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Ds.fsCaption,
                        height: 1.3,
                        color: AppColors.text3,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _cover(BuildContext context) {
    if (vod.vodPic.isEmpty) {
      final cs = Theme.of(context).colorScheme;
      return ColoredBox(
        color: cs.surfaceContainerHighest,
        child: Center(
          child: Icon(
            vodPlaceholderIcon(vod),
            size: 36,
            color: cs.outline,
          ),
        ),
      );
    }
    return T4Image(
      vod.vodPic,
      // 海报卡逻辑宽上限 240dp（网格最宽列 190dp + 余量）：按 dpr 限解码宽度，
      // 原图全尺寸解码是列表滑动卡顿的头号根因（docs/ui/VOD-PAGING-DESIGN.md）
      cacheWidth: (240 * MediaQuery.devicePixelRatioOf(context)).round(),
    );
  }
}

/// 按压 scale 0.98 + 纸白底 + 单层柔影（0 8 24 rgba(22,22,26,.06)）
class _PressableCard extends StatefulWidget {
  const _PressableCard({
    required this.child,
    this.onTap,
    this.onLongPress,
    this.focusNode,
    this.onFocusChange,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 外部焦点节点（网格首卡抢焦用），透传 DsFocusable
  final FocusNode? focusNode;

  /// 焦点进出回调（详情预取：首页焦点海报停留即预取详情），透传 DsFocusable
  final ValueChanged<bool>? onFocusChange;

  @override
  State<_PressableCard> createState() => _PressableCardState();
}

class _PressableCardState extends State<_PressableCard> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 背景启用时卡片玻璃化：半透明填充 + 高光细描边（背景层已自带模糊，
    // 卡片不再叠 BackdropFilter——列表滚动零滤镜开销）
    final glassColor = AppBackground.glassSurface(cs.brightness);
    // TV 形态焦点接入（共享外壳一处覆盖全部卡片变体）：焦点态视觉 + OK
    // 激活；触摸形态 DsFocusable 直接透传 child，零行为变化。
    // onLongPressActivate：OK 长按 = 触摸长按（书架/收藏/历史条目菜单的
    // 遥控入口，2026-10-07 焦点审计——此前长按语义只在触摸通道）
    return DsFocusable(
      onActivate: widget.onTap,
      onLongPressActivate: widget.onLongPress,
      onFocusChange: widget.onFocusChange,
      borderRadius: Ds.r3,
      focusNode: widget.focusNode,
      child: Listener(
        onPointerDown: (_) => setState(() => _pressed = true),
        onPointerUp: (_) => setState(() => _pressed = false),
        onPointerCancel: (_) => setState(() => _pressed = false),
        child: AnimatedScale(
          scale: _pressed ? 0.98 : 1.0,
          duration: const Duration(milliseconds: 120),
          child: GestureDetector(
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: glassColor ?? cs.surface,
                // 玻璃渐变高光（与 color 二选一，gradient 存在时覆盖之）
                gradient: AppBackground.glassGradient(cs.brightness),
                borderRadius: BorderRadius.circular(Ds.r3),
                border:
                    AppBackground.glassBorder(cs.brightness) ??
                    AppColors.cardBorder,
                boxShadow: AppColors.cardShadow,
              ),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

/// 紧凑列表卡片：小图（44×58）+ 片名跑马灯 + 右侧备注，行高 ~74。
/// 比图文列表更密，介于图文与纯文本之间的浏览形态
class VodCardCompactItem extends StatelessWidget {
  const VodCardCompactItem({
    super.key,
    required this.vod,
    this.onTap,
    this.onLongPress,
    this.subtitle,
    this.marquee = true,
    this.onFocusChange,
  });

  final T4Vod vod;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 副标题（空则回落 remarks）
  final String? subtitle;

  /// 标题跑马灯开关（false = 静态截断；搜索结果卡片关闭）
  final bool marquee;

  /// 焦点进出回调（详情预取用），透传 _PressableCard
  final ValueChanged<bool>? onFocusChange;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sub = (subtitle != null && subtitle!.isNotEmpty)
        ? subtitle!
        : vod.vodRemarks;
    return _PressableCard(
      onTap: onTap,
      onLongPress: onLongPress,
      onFocusChange: onFocusChange,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                width: 44,
                height: 58,
                child: vod.vodPic.isEmpty
                    ? ColoredBox(
                        color: cs.surfaceContainerHighest,
                        child: Icon(
                          vodPlaceholderIcon(vod),
                          size: 18,
                          color: cs.outline,
                        ),
                      )
                    : T4Image(
                        vod.vodPic,
                        cacheWidth:
                            (88 * MediaQuery.devicePixelRatioOf(context))
                                .round(),
                      ),
              ),
            ),
            const SizedBox(width: Ds.sp4),
            Expanded(
              child: MarqueeText(
                vod.vodName,
                enabled: marquee,
                style: TextStyle(
                  fontSize: Ds.fsBody,
                  height: 1.3,
                  fontWeight: FontWeight.w500,
                  color: AppColors.text1,
                ),
              ),
            ),
            if (sub.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: Ds.sp4),
                child: Text(
                  sub,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Ds.fsCaption,
                    color: AppColors.text3,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 横向剧照卡片（网格单元）：16:9 横图 + 底部片名（跑马灯）。
/// 适合横版剧照源的浏览形态
class VodCardStillItem extends StatelessWidget {
  const VodCardStillItem({
    super.key,
    required this.vod,
    this.onTap,
    this.onLongPress,
    this.subtitle,
    this.marquee = true,
    this.onFocusChange,
    this.fit = BoxFit.cover,
  });

  final T4Vod vod;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 副标题（空则回落 remarks）
  final String? subtitle;

  /// 标题跑马灯开关（false = 静态截断；搜索结果卡片关闭）
  final bool marquee;

  /// 焦点进出回调（详情预取用），透传 _PressableCard
  final ValueChanged<bool>? onFocusChange;

  /// 图片填充方式（默认 cover 裁满；横图卡片自动排版传 contain 显示完整图）
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    return _PressableCard(
      onTap: onTap,
      onLongPress: onLongPress,
      onFocusChange: onFocusChange,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(Ds.r3),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (vod.vodPic.isEmpty)
                    _StillPlaceholder(icon: vodPlaceholderIcon(vod))
                  else
                    T4Image(
                      vod.vodPic,
                      fit: fit,
                      // 横图卡单元宽可达 ~300dp，放宽解码上限
                      cacheWidth: (320 * MediaQuery.devicePixelRatioOf(context))
                          .round(),
                    ),
                  if (vod.vodRemarks.isNotEmpty)
                    CoverBadge(text: vod.vodRemarks),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
            child: MarqueeText(
              vod.vodName,
              enabled: marquee,
              style: TextStyle(
                fontSize: Ds.fsBody,
                height: 1.2,
                fontWeight: FontWeight.w500,
                color: AppColors.text1,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StillPlaceholder extends StatelessWidget {
  const _StillPlaceholder({this.icon = Icons.movie_outlined});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ColoredBox(
      color: cs.surfaceContainerHighest,
      child: Center(
        child: Icon(icon, size: 32, color: cs.outline),
      ),
    );
  }
}

/// 宽幅卡片：全宽 16:9 横图 + 底部片名/备注行。大图沉浸式浏览形态
class VodCardWideItem extends StatelessWidget {
  const VodCardWideItem({
    super.key,
    required this.vod,
    this.onTap,
    this.onLongPress,
    this.subtitle,
    this.marquee = true,
    this.onFocusChange,
  });

  final T4Vod vod;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 副标题（空则回落 remarks）
  final String? subtitle;

  /// 标题跑马灯开关（false = 静态截断；搜索结果卡片关闭）
  final bool marquee;

  /// 焦点进出回调（详情预取用），透传 _PressableCard
  final ValueChanged<bool>? onFocusChange;

  @override
  Widget build(BuildContext context) {
    final sub = (subtitle != null && subtitle!.isNotEmpty)
        ? subtitle!
        : vod.vodRemarks;
    return _PressableCard(
      onTap: onTap,
      onLongPress: onLongPress,
      onFocusChange: onFocusChange,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(Ds.r3),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (vod.vodPic.isEmpty)
                    _StillPlaceholder(icon: vodPlaceholderIcon(vod))
                  else
                    T4Image(
                      vod.vodPic,
                      cacheWidth: (560 * MediaQuery.devicePixelRatioOf(context))
                          .round(),
                    ),
                  if (vod.vodRemarks.isNotEmpty)
                    CoverBadge(text: vod.vodRemarks, right: 8, top: 8),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
            child: Row(
              children: [
                Expanded(
                  child: MarqueeText(
                    vod.vodName,
                    enabled: marquee,
                    style: TextStyle(
                      fontSize: Ds.fsBody,
                      height: 1.25,
                      fontWeight: FontWeight.w600,
                      color: AppColors.text1,
                    ),
                  ),
                ),
                if (sub.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(left: Ds.sp4),
                    child: Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Ds.fsCaption,
                        color: AppColors.text3,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 图文列表卡片：左海报（3:4）+ 右列（片名跑马灯 + 副标题 + remarks 尾注）。
/// 点播「列表布局」用，一行一部的浏览形态
class VodCardListItem extends StatelessWidget {
  const VodCardListItem({
    super.key,
    required this.vod,
    this.onTap,
    this.onLongPress,
    this.subtitle,
    this.titleSpans,
    this.marquee = true,
    this.onFocusChange,
  });

  final T4Vod vod;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 副标题（空则回落 remarks）
  final String? subtitle;

  /// 标题跑马灯开关（false = 静态截断；搜索结果卡片关闭）
  final bool marquee;

  /// 标题富文本片段（搜索结果的关键词高亮用）；null = 纯文本标题
  final List<InlineSpan>? titleSpans;

  /// 焦点进出回调（详情预取用），透传 _PressableCard
  final ValueChanged<bool>? onFocusChange;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sub = (subtitle != null && subtitle!.isNotEmpty)
        ? subtitle!
        : vod.vodRemarks;
    return _PressableCard(
      onTap: onTap,
      onLongPress: onLongPress,
      onFocusChange: onFocusChange,
      child: SizedBox(
        height: 108,
        child: Row(
          children: [
            // 海报：圆角 10 内嵌，右缘出血留白 10
            Padding(
              padding: const EdgeInsets.all(8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(Ds.r3),
                child: SizedBox(
                  width: (108 - 16) * 3 / 4,
                  child: vod.vodPic.isEmpty
                      ? ColoredBox(
                          color: cs.surfaceContainerHighest,
                          child: Icon(
                            vodPlaceholderIcon(vod),
                            size: 28,
                            color: cs.outline,
                          ),
                        )
                      : T4Image(
                          vod.vodPic,
                          cacheWidth:
                              (160 * MediaQuery.devicePixelRatioOf(context))
                                  .round(),
                        ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(0, 12, 12, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    titleSpans != null
                        ? Text.rich(
                            TextSpan(children: titleSpans),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          )
                        : MarqueeText(
                            vod.vodName,
                            enabled: marquee,
                            style: TextStyle(
                              fontSize: Ds.fsBody,
                              height: 1.25,
                              fontWeight: FontWeight.w600,
                              color: AppColors.text1,
                            ),
                          ),
                    if (sub.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: Ds.sp2),
                        child: Text(
                          sub,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: Ds.fsCaption,
                            height: 1.3,
                            color: AppColors.text3,
                          ),
                        ),
                      ),
                    const Spacer(),
                    if (vod.isAction)
                      Text(
                        '动作',
                        style: TextStyle(
                          fontSize: Ds.fsBadge,
                          color: AppColors.text3,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 无图文本卡片：一行 = 片名 + 右侧备注（适合小说等纯文字内容）。
/// 点播「文本布局」用，同屏信息密度最高
class VodCardTextItem extends StatelessWidget {
  const VodCardTextItem({
    super.key,
    required this.vod,
    this.onTap,
    this.onLongPress,
    this.subtitle,
    this.marquee = true,
    this.onFocusChange,
  });

  final T4Vod vod;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 副标题（空则回落 remarks）
  final String? subtitle;

  /// 标题跑马灯开关（false = 静态截断；搜索结果卡片关闭）
  final bool marquee;

  /// 焦点进出回调（详情预取用），透传 _PressableCard
  final ValueChanged<bool>? onFocusChange;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sub = (subtitle != null && subtitle!.isNotEmpty)
        ? subtitle!
        : vod.vodRemarks;
    return _PressableCard(
      onTap: onTap,
      onLongPress: onLongPress,
      onFocusChange: onFocusChange,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Ds.sp5,
          vertical: Ds.sp4,
        ),
        child: Row(
          children: [
            // 主题色小圆点：纯文本行的视觉锚点
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.75),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: buildNameSpans(
                    vod.vodName,
                    base: TextStyle(
                      fontSize: Ds.fsBody,
                      height: 1.3,
                      color: AppColors.text1,
                    ),
                  ),
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (sub.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 10),
                child: Text(
                  sub,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Ds.fsCaption,
                    color: AppColors.text3,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 封面角标（AUDIT §L1：三处逐字复制 + 魔法色 0xCC16161A 的收敛）：
/// 贴在海报上的 remarks/动作标注，恒深底白字与主题无关
class CoverBadge extends StatelessWidget {
  const CoverBadge({
    super.key,
    required this.text,
    this.right = 6,
    this.top = 6,
  });

  final String text;

  /// 距封面右上角的偏移（紧凑/宽松卡型不同）
  final double right;
  final double top;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      right: right,
      top: top,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: Ds.sp2,
          vertical: 1.5,
        ),
        decoration: BoxDecoration(
          // 角标贴在海报上，与主题无关：恒深底白字
          color: const Color(0xCC16161A),
          borderRadius: BorderRadius.circular(Ds.rCapsule),
        ),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: Ds.fsBadge,
            height: 1.4,
            color: Colors.white,
          ),
        ),
      ),
    );
  }
}
