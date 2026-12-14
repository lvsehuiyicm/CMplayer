import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 播放列表面板（docs/music/MUSIC-PLAYER-DESIGN.md §七，原型屏3）：底部抽屉，
/// 头部（当前播放 n/m + 循环模式切换 + 清空）+ 曲目列表（当前朱红高亮 +
/// 音频后缀徽标 + dead 置灰「跳过」徽标），点选跳播。
// 审计 A：函数体守卫覆盖三通道（UI 手势/UiActions/adb）防重复弹出
bool _showing = false;

Future<void> showQueueSheet(BuildContext context) {
  if (_showing) return Future.value();
  _showing = true;
  // 守卫复位必须 whenComplete：函数在 await 完成前就返回了 Future，try/finally 不可用
  return showAppSheetBox<void>(
    context,
    backgroundColor: AppColors.bgSurface,
    builder: (context) => const _QueueSheet(),
  ).whenComplete(() => _showing = false);
}

class _QueueSheet extends StatelessWidget {
  const _QueueSheet();

  @override
  Widget build(BuildContext context) {
    final c = MusicController.to;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.62,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 顶部抓取条
            Container(
              width: 38,
              height: 4,
              margin: const EdgeInsets.only(top: 10, bottom: 6),
              decoration: BoxDecoration(
                color: AppColors.border,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            // 头部：当前播放 n/m + 模式 + 清空
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Obx(() {
                final alive = [
                  for (final t in c.queue)
                    if (!t.dead) t,
                ];
                // 当前序号按 index.value 取（Rx 同步段读取注册依赖——只读
                // 非 Rx 的 current 时切歌头部 n/m 不刷新实锤）
                final idx = c.index.value;
                final q = c.queue;
                final curId = (idx >= 0 && idx < q.length) ? q[idx].id : null;
                final pos = curId == null
                    ? 0
                    : alive.indexWhere((t) => t.id == curId) + 1;
                return Row(
                  children: [
                    Text(
                      '当前播放 ${pos < 1 ? 1 : pos}/${alive.length}',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text1,
                      ),
                    ),
                    const Spacer(),
                    _modeChip(c),
                    const SizedBox(width: 12),
                    // TV：清空钮（DsFocusBox 补焦点，2026-10-07 审计）
                    DsFocusBox(
                      onActivate: () {
                        Navigator.pop(context);
                        c.stopAndClear();
                      },
                      child: GestureDetector(
                        onTap: () {
                          Navigator.pop(context);
                          c.stopAndClear();
                        },
                        child: Icon(
                          Icons.delete_outline_rounded,
                          size: 18,
                          color: AppColors.text2,
                        ),
                      ),
                    ),
                  ],
                );
              }),
            ),
            Flexible(
              child: Obx(() {
                final q = c.queue;
                final cur = c.index.value;
                if (q.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      '播放列表为空',
                      style: TextStyle(fontSize: 12, color: AppColors.text3),
                    ),
                  );
                }
                return ListView.builder(
                  shrinkWrap: true,
                  itemCount: q.length,
                  padding: const EdgeInsets.only(bottom: 12),
                  itemBuilder: (context, i) {
                    final t = q[i];
                    final isCur = i == cur;
                    return InkWell(
                      onTap: t.dead ? null : () => c.playTrackAt(i),
                      child: Container(
                        color: isCur
                            ? AppColors.primary.withValues(alpha: 0.08)
                            : null,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 9,
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 24,
                              child: isCur
                                  ? Icon(
                                      Icons.graphic_eq_rounded,
                                      size: 16,
                                      color: AppColors.primary,
                                    )
                                  : Text(
                                      '${i + 1}',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: AppColors.text3,
                                      ),
                                    ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    t.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: isCur
                                          ? FontWeight.w600
                                          : FontWeight.w400,
                                      color: isCur
                                          ? AppColors.primary
                                          : t.dead
                                          ? AppColors.text3
                                          : AppColors.text1,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    t.artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 10,
                                      color: AppColors.text3,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (t.audioExt.isNotEmpty)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color: AppColors.success.withValues(
                                      alpha: 0.45,
                                    ),
                                  ),
                                  color: AppColors.success.withValues(
                                    alpha: 0.08,
                                  ),
                                ),
                                child: Text(
                                  '.${t.audioExt}',
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    color: AppColors.success,
                                  ),
                                ),
                              ),
                            if (t.dead) ...[
                              const SizedBox(width: 6),
                              Text(
                                '跳过',
                                style: TextStyle(
                                  fontSize: 10,
                                  color: AppColors.text3,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                );
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _modeChip(MusicController c) {
    // TV：循环模式 chip（DsFocusBox 补焦点）
    return DsFocusBox(
      borderRadius: 999,
      onActivate: c.cycleMode,
      child: GestureDetector(
        onTap: c.cycleMode,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: AppColors.primary.withValues(alpha: 0.45),
            ),
            color: AppColors.primary.withValues(alpha: 0.07),
          ),
          child: Obx(
            () => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  c.shuffle.value ? Icons.shuffle_rounded : c.mode.value.icon,
                  size: 12,
                  color: AppColors.primary,
                ),
                const SizedBox(width: 4),
                Text(
                  c.modeTitle,
                  style: TextStyle(fontSize: 11, color: AppColors.primary),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
