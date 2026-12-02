import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:material_ui/material_ui.dart';

/// 「放映手册」板块标题：4×16 朱红竖标 + 15px 墨黑加粗标题 + 尾部动作槽
/// （紧凑化：全 app 最大字号位 22→15，单点纵向收益最高）。
/// 样式横竖屏同款（2026-09-24 用户拍板：控件样式保持移动端原样，原型只
/// 参考布局；TV 真机可读性不足时将来只对 isTv 加字号档）
class SectionHeader extends StatelessWidget {
  const SectionHeader({
    super.key,
    this.title,
    this.titleWidget,
    this.trailing,
    this.trailingWidget,
    this.onTrailingTap,
    this.padding = const EdgeInsets.fromLTRB(2, 10, 2, 8),
  }) : assert(title != null || titleWidget != null, 'title 与 titleWidget 二选一');

  /// 板块标题文案；传 [titleWidget] 时可不传（标题区完全由 titleWidget 接管）
  final String? title;

  /// 标题区自定义组件（优先于 [title]）：首页接口行用（接口名 + 「切换」钮）。
  /// 宽度自管——过长内容须自行限宽/省略，Row 的 Spacer 不兜底。
  final Widget? titleWidget;

  /// 尾部动作槽文字（如「全部」「换一批」），与 [trailingWidget] 二选一
  final String? trailing;

  /// 尾部动作槽自定义组件（优先于 [trailing]）
  final Widget? trailingWidget;
  final VoidCallback? onTrailingTap;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: padding,
      child: Row(
        children: [
          Container(
            width: 4,
            height: 16,
            decoration: BoxDecoration(
              color: cs.primary,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 6),
          if (titleWidget != null)
            titleWidget!
          else
            Text(
              title!,
              style: const TextStyle(
                fontSize: 15,
                height: 1.2,
                fontWeight: FontWeight.w700,
              ),
            ),
          const Spacer(),
          if (trailingWidget != null)
            trailingWidget!
          else if (trailing != null)
            // TV：裸 GD 尾钮兜底补焦点（现调用方多自传 DsFocusBox，
            // 组件自身路径也保底，2026-10-07 审计）
            DsFocusBox(
              onActivate: onTrailingTap,
              child: GestureDetector(
                onTap: onTrailingTap,
                child: Row(
                  children: [
                    Text(
                      trailing!,
                      style: TextStyle(fontSize: 12, color: cs.primary),
                    ),
                    Icon(Icons.chevron_right, size: 16, color: cs.primary),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
