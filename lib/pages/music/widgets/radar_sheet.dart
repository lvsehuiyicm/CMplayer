import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/services/music/music_radar_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐雷达面板（升级篇 §9.7，原型屏5）：两态——扫描态（雷达动画 + 实时
/// 计数）/ 结果态（来源分组勾选 + 加密计数聚合 + 底部「导入 N 首」 +
/// 「管理扫描位置」）。新发现默认全选，导入必须勾选确认（拒绝自动导入）。
// 审计 A：函数体守卫覆盖三通道（UI 手势/UiActions/adb）防重复弹出
bool _showing = false;

Future<void> showRadarSheet(BuildContext context) {
  if (_showing) return Future.value();
  _showing = true;
  // 守卫复位必须 whenComplete：函数在 await 完成前就返回了 Future，try/finally 不可用
  return showAppSheetBox<void>(
    context,
    backgroundColor: AppColors.bgSurface,
    builder: (context) => const _RadarSheet(),
  ).whenComplete(() => _showing = false);
}

class _RadarSheet extends StatelessWidget {
  const _RadarSheet();

  @override
  Widget build(BuildContext context) {
    final svc = MusicRadarService.to;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 38,
              height: 4,
              margin: const EdgeInsets.only(top: 10, bottom: 6),
              decoration: BoxDecoration(
                color: AppColors.border,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Row(
                children: [
                  Icon(Icons.radar_rounded, size: 17, color: AppColors.primary),
                  const SizedBox(width: 6),
                  Text(
                    '音乐雷达',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text1,
                    ),
                  ),
                  const Spacer(),
                  // TV：刷新钮（DsFocusBox 补焦点，2026-10-07 审计）
                  DsFocusBox(
                    onActivate: () => unawaited(svc.scan()),
                    child: GestureDetector(
                      onTap: () => unawaited(svc.scan()),
                      child: Icon(
                        Icons.refresh_rounded,
                        size: 18,
                        color: AppColors.text2,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Flexible(
              child: Obx(
                () => svc.scanning.value
                    ? const _ScanningView()
                    : const _ResultView(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 扫描态：雷达动画 + 实时计数（MediaStore 已索引 · 新发现 · 加密）
class _ScanningView extends StatelessWidget {
  const _ScanningView();

  @override
  Widget build(BuildContext context) {
    final svc = MusicRadarService.to;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 36),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const _RadarSweep(),
          const SizedBox(height: 20),
          Obx(
            () => Text(
              'MediaStore 已索引 ${svc.storeCount.value} · '
              '新发现 ${svc.foundCount.value}',
              style: TextStyle(fontSize: 12.5, color: AppColors.text2),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '正在扫描全盘常用音乐位置（只登记不搬运）',
            style: TextStyle(fontSize: 10.5, color: AppColors.text3),
          ),
        ],
      ),
    );
  }
}

/// 雷达扫描动画（图标 + 呼吸光环，纯令牌实现）
class _RadarSweep extends StatefulWidget {
  const _RadarSweep();

  @override
  State<_RadarSweep> createState() => _RadarSweepState();
}

class _RadarSweepState extends State<_RadarSweep>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 2),
  )..repeat();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 88,
      height: 88,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) => CustomPaint(
          painter: _RadarPainter(progress: _ctrl.value),
          child: Center(
            child: Icon(
              Icons.music_note_rounded,
              size: 30,
              color: AppColors.primary,
            ),
          ),
        ),
      ),
    );
  }
}

class _RadarPainter extends CustomPainter {
  final double progress;
  _RadarPainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..color = AppColors.primary.withValues(alpha: 0.25);
    canvas
      ..drawCircle(center, radius * 0.55, ring)
      ..drawCircle(center, radius * 0.85, ring);
    // 扫描扇叶：渐隐尾巴
    final sweep = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        colors: [
          AppColors.primary.withValues(alpha: 0),
          AppColors.primary.withValues(alpha: 0.9),
        ],
        transform: GradientRotation(progress * 6.283),
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius * 0.96),
      progress * 6.283 - 0.9,
      0.9,
      false,
      sweep,
    );
  }

  @override
  bool shouldRepaint(_RadarPainter old) => old.progress != progress;
}

/// 结果态：分组勾选列表（新发现默认全选）+ 加密计数 + 底部导入
class _ResultView extends StatelessWidget {
  const _ResultView();

  @override
  Widget build(BuildContext context) {
    final svc = MusicRadarService.to;
    return Obx(() {
      final groups = svc.groups;
      final encrypted = svc.encryptedCount.value;
      if (groups.isEmpty) {
        return Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '未发现新歌曲',
                style: TextStyle(fontSize: 12.5, color: AppColors.text2),
              ),
              if (encrypted > 0) ...[
                const SizedBox(height: 6),
                Text(
                  _encryptedText(encrypted),
                  style: TextStyle(fontSize: 10.5, color: AppColors.text3),
                ),
              ],
              const SizedBox(height: 4),
              Text(
                '本地已入库的曲目不会重复出现',
                style: TextStyle(fontSize: 10.5, color: AppColors.text3),
              ),
            ],
          ),
        );
      }
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (encrypted > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _encryptedText(encrypted),
                  style: TextStyle(fontSize: 10.5, color: AppColors.warning),
                ),
              ),
            ),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.only(bottom: 8),
              itemCount: groups.length,
              itemBuilder: (context, i) => _group(context, groups[i]),
            ),
          ),
          // 底部：管理扫描位置 + 导入主按钮
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Column(
              children: [
                // TV：管理扫描位置入口（DsFocusBox 补焦点）
                DsFocusBox(
                  onActivate: () => unawaited(_showLocationManager(context)),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => unawaited(_showLocationManager(context)),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.tune_rounded,
                          size: 13,
                          color: AppColors.text2,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '管理扫描位置',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.text2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: Obx(
                    () => FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        foregroundColor: AppColors.bgSurface,
                      ),
                      icon: const Icon(Icons.download_done_rounded, size: 17),
                      label: Text('导入 ${svc.selectableCount} 首'),
                      onPressed: svc.selectableCount > 0
                          ? () => unawaited(svc.importSelected())
                          : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    });
  }

  Widget _group(BuildContext context, RadarGroup g) {
    final svc = MusicRadarService.to;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 组头：来源名 + 全选（TV：DsFocusBox 补焦点）
        Obx(() {
          final allOn = g.items.every((t) => !svc.excluded.contains(t.id));
          return DsFocusBox(
            onActivate: () => svc.toggleGroup(g, !allOn),
            child: InkWell(
              onTap: () => svc.toggleGroup(g, !allOn),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
                child: Row(
                  children: [
                    Icon(
                      allOn
                          ? Icons.check_box_outlined
                          : Icons.check_box_outline_blank_rounded,
                      size: 16,
                      color: allOn ? AppColors.primary : AppColors.text3,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '${g.label} · ${g.items.length} 首',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text2,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }),
        for (final t in g.items) _row(context, t),
      ],
    );
  }

  Widget _row(BuildContext context, MusicTrack t) {
    final svc = MusicRadarService.to;
    return Obx(() {
      final on = !svc.excluded.contains(t.id);
      // TV：勾选行（DsFocusBox 补焦点）
      return DsFocusBox(
        onActivate: () => svc.toggle(t.id),
        child: InkWell(
          onTap: () => svc.toggle(t.id),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 5, 16, 5),
            child: Row(
              children: [
                Icon(
                  on
                      ? Icons.check_box_outlined
                      : Icons.check_box_outline_blank_rounded,
                  size: 16,
                  color: on ? AppColors.primary : AppColors.text3,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '${t.artist.isNotEmpty ? '${t.artist} - ' : ''}${t.title}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: on ? AppColors.text1 : AppColors.text3,
                    ),
                  ),
                ),
                if (t.durationMs > 0)
                  Text(
                    _dur(t.durationMs),
                    style: TextStyle(fontSize: 10, color: AppColors.text3),
                  ),
                if (t.audioExt.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Text(
                    '.${t.audioExt}',
                    style: TextStyle(fontSize: 10, color: AppColors.success),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    });
  }

  String _dur(int ms) {
    final s = ms ~/ 1000;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }
}

String _encryptedText(int n) => '发现 $n 个加密格式文件（QQ音乐/酷狗等加密，暂不支持）';

/// 管理扫描位置（升级篇 §9.7）：预设开关 + 自定义目录（file_picker 选目录
/// 返回真实路径直读）。叠加打开不 pop 原面板（sheet 叠层铁律）。
Future<void> _showLocationManager(BuildContext context) async {
  final svc = MusicRadarService.to;
  await showAppSheetBox<void>(
    context,
    backgroundColor: AppColors.bgSurface,
    builder: (sheetContext) => SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(sheetContext).size.height * 0.62,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 38,
              height: 4,
              margin: const EdgeInsets.only(top: 10, bottom: 8),
              decoration: BoxDecoration(
                color: AppColors.border,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '扫描位置',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text1,
                  ),
                ),
              ),
            ),
            Flexible(
              child: Obx(() {
                // 位置配置读 Pref（非 Rx），靠 locationRev 修订号驱动重建
                svc.locationRev.value;
                return ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 12),
                  children: [
                    for (final preset in kRadarPresets)
                      Builder(
                        builder: (context) {
                          final on = svc.presetEnabled(preset.dir);
                          // TV：预设勾选行（DsFocusBox 补焦点）
                          return DsFocusBox(
                            onActivate: () =>
                                svc.setPresetEnabled(preset.dir, !on),
                            child: InkWell(
                              onTap: () =>
                                  svc.setPresetEnabled(preset.dir, !on),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 8,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      on
                                          ? Icons.check_box_outlined
                                          : Icons
                                                .check_box_outline_blank_rounded,
                                      size: 16,
                                      color: on
                                          ? AppColors.primary
                                          : AppColors.text3,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            preset.label,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              color: AppColors.text1,
                                            ),
                                          ),
                                          Text(
                                            preset.dir,
                                            style: TextStyle(
                                              fontSize: 9.5,
                                              color: AppColors.text3,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    // 自定义目录
                    for (final dir in svc.customDirs)
                      ListTile(
                        dense: true,
                        leading: Icon(
                          Icons.folder_rounded,
                          size: 17,
                          color: AppColors.text2,
                        ),
                        title: Text(
                          dir,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.text1,
                          ),
                        ),
                        trailing: Icon(
                          Icons.close_rounded,
                          size: 16,
                          color: AppColors.text3,
                        ),
                        onTap: () => svc.removeCustomDir(dir),
                      ),
                    ListTile(
                      dense: true,
                      leading: Icon(
                        Icons.add_rounded,
                        size: 17,
                        color: AppColors.primary,
                      ),
                      title: Text(
                        '添加自定义目录',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: AppColors.primary,
                        ),
                      ),
                      onTap: () async {
                        final dir = await PathPicker.pickDirectory();
                        if (dir != null && dir.isNotEmpty) {
                          svc.addCustomDir(dir);
                          SmartDialog.showToast('已添加，下次扫描生效');
                        }
                      },
                    ),
                  ],
                );
              }),
            ),
          ],
        ),
      ),
    ),
  );
}
