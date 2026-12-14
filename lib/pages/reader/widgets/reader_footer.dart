import 'dart:async' show Timer;

import 'package:battery_plus/battery_plus.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

/// 正文页脚信息行（READER-UPGRADE-DESIGN.md §7.1）：
/// 左 = 时间 HH:MM ｜ 中 = 电量 ｜ 右 = 章内进度。
/// 无交互（不进焦点链、不挡手势）；三开关全关时上层不渲染不占位
/// （NovelReaderSettings.footerHeight()==0）。
class ReaderFooter extends StatefulWidget {
  const ReaderFooter({
    super.key,
    required this.settings,
    required this.palette,
    required this.progress,
  });

  final NovelReaderSettings settings;
  final ReaderPalette palette;

  /// 章内进度文本（滚动 = 百分比 / 翻页 = 页/总页），view 层驱动
  final ValueListenable<String> progress;

  @override
  State<ReaderFooter> createState() => _ReaderFooterState();
}

class _ReaderFooterState extends State<ReaderFooter> {
  Timer? _tick;
  final Battery _battery = Battery();
  int _level = -1; // -1 = 未知（桌面无电池/未取到）

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {}); // 时钟随 tick 重绘（分钟级显示）
      _pollBattery();
    });
    _pollBattery();
  }

  Future<void> _pollBattery() async {
    if (!widget.settings.showBattery) return;
    try {
      final l = await _battery.batteryLevel;
      if (mounted && l != _level) setState(() => _level = l);
    } catch (_) {
      // 无电池平台（桌面）/未授权：静默留空
    }
  }

  @override
  void didUpdateWidget(covariant ReaderFooter old) {
    super.didUpdateWidget(old);
    if (!old.settings.showBattery && widget.settings.showBattery) {
      _pollBattery();
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  String get _clock {
    final now = DateTime.now();
    return '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      color: widget.palette.subText,
      fontSize: widget.settings.fontSize - 4 < 11
          ? 11
          : widget.settings.fontSize - 4,
    );
    final left = widget.settings.showClock ? Text(_clock, style: style) : null;
    final middle = widget.settings.showBattery
        ? Text(_level >= 0 ? '$_level%' : '', style: style)
        : null;
    final right = widget.settings.showProgress
        ? ValueListenableBuilder<String>(
            valueListenable: widget.progress,
            builder: (_, v, _) => Text(v, style: style),
          )
        : null;
    if (left == null && middle == null && right == null) {
      return const SizedBox.shrink();
    }
    return Row(
      children: [
        ?left,
        if (middle != null)
          Expanded(child: Center(child: middle))
        else if (left != null && right != null)
          const Spacer(),
        ?right,
      ],
    );
  }
}
