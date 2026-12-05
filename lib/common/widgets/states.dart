
import 'package:ds_player/common/density.dart';
import 'package:material_ui/material_ui.dart';

/// 加载失败 + 重试按钮（全项目统一的错误态）
class ErrorRetry extends StatelessWidget {
  const ErrorRetry(
    this.message, {
    super.key,
    this.onRetry,
    this.actionLabel = '重试',
    this.secondaryLabel,
    this.onSecondary,
  });

  final String message;
  final VoidCallback? onRetry;
  final String actionLabel;

  /// 次要动作按钮（可选，与重试并排）：如电视「电视源为空」的「设置」——
  /// 换源/配置入口，给出错态一条明确的修复路径
  final String? secondaryLabel;
  final VoidCallback? onSecondary;

  @override
  Widget build(BuildContext context) {
    final hasSecondary = onSecondary != null && secondaryLabel != null;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(message, textAlign: TextAlign.center),
          ),
          const SizedBox(height: 12),
          if (onRetry != null || hasSecondary)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (onRetry != null)
                  FilledButton.tonal(
                      onPressed: onRetry, child: Text(actionLabel)),
                if (onRetry != null && hasSecondary) const SizedBox(width: 10),
                if (hasSecondary)
                  OutlinedButton(
                      onPressed: onSecondary, child: Text(secondaryLabel!)),
              ],
            ),
        ],
      ),
    );
  }
}

/// 空态提示（全项目统一的空态）
class EmptyState extends StatelessWidget {
  const EmptyState(this.text,
      {super.key, this.icon = Icons.inbox_outlined, this.action});

  final String text;
  final IconData icon;

  /// 空态下方的动作按钮（2.1.19：首页空源「刷新」）；null = 只有文案
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 42, color: cs.outline),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(text,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: Ds.fsBody, color: cs.outline)),
          ),
          if (action != null) ...[
            const SizedBox(height: 14),
            action!,
          ],
        ],
      ),
    );
  }
}
