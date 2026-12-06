import 'package:ds_player/utils/app_colors.dart';
import 'package:material_ui/material_ui.dart';

/// 聚合搜索失败汇总卡（2.1.27）：本轮聚合搜索结算后有源失败时，
/// 出现在结果区顶部（状态行之下、结果列表之上），样式见
/// search-failure-summary-mockup.png——琥珀底 + 左侧琥珀条。
/// 纯展示组件：失败名单与重试态由调用方以快照传入，不读 controller。
class SearchFailureCard extends StatelessWidget {
  const SearchFailureCard({
    super.key,
    required this.failedNames,
    required this.retrying,
    required this.onRetry,
    required this.onShowAll,
  });

  /// 失败源名（本轮结算快照顺序）
  final List<String> failedNames;

  /// 重试进行中：重试钮置灰防重复提交
  final bool retrying;

  /// 只重搜失败源（调用方复用既有单源重试路径）
  final VoidCallback onRetry;

  /// 打开全部失败源列表
  final VoidCallback onShowAll;

  /// 卡内直接展示的源名片数上限，超出折成「+N个」
  static const int maxVisibleChips = 5;

  @override
  Widget build(BuildContext context) {
    final count = failedNames.length;
    final visible = failedNames.take(maxVisibleChips).toList();
    final overflow = count - visible.length;
    final amber = AppColors.warning;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: amber.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(12),
          border: Border(
            left: BorderSide(color: amber, width: 4),
            top: BorderSide(color: amber.withValues(alpha: 0.25)),
            right: BorderSide(color: amber.withValues(alpha: 0.25)),
            bottom: BorderSide(color: amber.withValues(alpha: 0.25)),
          ),
          boxShadow: AppColors.cardShadow,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.warning, size: 20, color: amber),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '$count 个源搜索失败',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text1,
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: retrying ? null : onRetry,
                    borderRadius: BorderRadius.circular(999),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: retrying
                            ? amber.withValues(alpha: 0.45)
                            : amber,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        retrying ? '重试中…' : '重试',
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final name in visible) _chip(name),
                  if (overflow > 0) _chip('+$overflow个', overflow: true),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '点重试只重搜这 $count 个源，不用从头再搜一遍',
                style: TextStyle(fontSize: 12, color: AppColors.text2),
              ),
              const SizedBox(height: 4),
              InkWell(
                onTap: onShowAll,
                borderRadius: BorderRadius.circular(4),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(
                    '查看全部失败源 ›',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: amber,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(String label, {bool overflow = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: overflow ? AppColors.bgHover : AppColors.bgSurface,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.border),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 13,
          color: overflow ? AppColors.text2 : AppColors.text1,
        ),
      ),
    );
  }
}
