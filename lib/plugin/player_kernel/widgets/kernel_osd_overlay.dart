import 'dart:async' show Timer;

import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/services/media/net_speed.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/duration_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 播放器屏显 OSD 开关状态（2.1.6）：总开关 + 五个分项，全部默认开。
/// 静态 Rx 镜像（Pref 持久化 + 双写）：顶栏快捷钮、三点面板「播放器」节
/// 与本 OSD 浮层三处共用同一份状态，改一处三处即时同步；首次访问时才
/// 从 Pref 读初始值（main 已完成 Hive 初始化）。
abstract final class PlayerOsd {
  static final RxBool enabled = Pref.osdEnabled.obs;
  static final RxBool showTitle = Pref.osdShowTitle.obs;
  static final RxBool showResolution = Pref.osdShowResolution.obs;
  static final RxBool showClock = Pref.osdShowClock.obs;
  static final RxBool showProgress = Pref.osdShowProgress.obs;
  static final RxBool showSpeed = Pref.osdShowSpeed.obs;

  /// 从 Pref 重读全部开关（2.1.10）：静态 Rx 只在初始化时读一次 Pref，
  /// 备份恢复/恢复出厂改了 Pref 后必须调它，否则开关失灵到下次重启
  static void reloadFromPref() {
    enabled.value = Pref.osdEnabled;
    showTitle.value = Pref.osdShowTitle;
    showResolution.value = Pref.osdShowResolution;
    showClock.value = Pref.osdShowClock;
    showProgress.value = Pref.osdShowProgress;
    showSpeed.value = Pref.osdShowSpeed;
  }

  static void toggleEnabled() => setEnabled(!enabled.value);

  static void setEnabled(bool v) {
    enabled.value = v;
    Pref.osdEnabled = v;
  }

  static void setShowTitle(bool v) {
    showTitle.value = v;
    Pref.osdShowTitle = v;
  }

  static void setShowResolution(bool v) {
    showResolution.value = v;
    Pref.osdShowResolution = v;
  }

  static void setShowClock(bool v) {
    showClock.value = v;
    Pref.osdShowClock = v;
  }

  static void setShowProgress(bool v) {
    showProgress.value = v;
    Pref.osdShowProgress = v;
  }

  static void setShowSpeed(bool v) {
    showSpeed.value = v;
    Pref.osdShowSpeed = v;
  }
}

/// 播放器屏显 OSD（2.1.6，用户 2026-12-03 截图定稿）：画面四角小白字，
/// 直接贴在视频上、无面板无底框——左上标题 + 分辨率（`1920 x 798`，x
/// 两边带空格）、右上时钟（`21:55:02`，每秒走字）、左下进度时间
/// （`01:39 / 13:09`）、右下网速（`6.3 MB/s`）。
/// 视觉沿用 KernelInfoOverlay 同款（11.5px `rgba(255,255,255,.94)`、
/// text-shadow `0 1px 3px rgba(0,0,0,.65)`）。
/// 与 KernelInfoOverlay 的关键区别：本浮层与控制层平级（不进控制层
/// AnimatedOpacity），控制栏自动隐藏后仍在；控制栏可见时整个藏起来
/// （2.1.18）：控制栏上标题/进度/网速都有，四角让位（顶 56/底 108）在
/// 小窗口画面矮、让位不够，全屏也还落在控制栏上、两份信息叠在一起。
/// 控制栏隐藏时再出来，分项开关照常管隐藏时显不显。
/// 每行有内容才渲染（分辨率未知、网速空闲、直播无总时长时对应行不出）。
class KernelOsdOverlay extends StatefulWidget {
  const KernelOsdOverlay({
    super.key,
    required this.kernel,
    required this.title,
    this.episodeLabel,
  });

  final PlayerKernel kernel;
  final String title;

  /// 集数标签 getter（2.1.24 中央控制）：「第12集」或 null；标题下方
  /// 一行琥珀色显示（多集才传）
  final String? Function()? episodeLabel;

  @override
  State<KernelOsdOverlay> createState() => _KernelOsdOverlayState();
}

class _KernelOsdOverlayState extends State<KernelOsdOverlay> {
  Timer? _clockTimer;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  String get _clockText =>
      '${_now.hour.toString().padLeft(2, '0')}:'
      '${_now.minute.toString().padLeft(2, '0')}:'
      '${_now.second.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      if (!PlayerOsd.enabled.value) return const SizedBox.shrink();
      final showTitle = PlayerOsd.showTitle.value;
      final showResolution = PlayerOsd.showResolution.value;
      final showClock = PlayerOsd.showClock.value;
      final showProgress = PlayerOsd.showProgress.value;
      final showSpeed = PlayerOsd.showSpeed.value;
      final res = widget.kernel.resolutionLabel.value;
      final speed = NetSpeedMonitor.speed.value;
      final pos = widget.kernel.position.value;
      final dur = widget.kernel.duration.value;
      final controlsVisible = widget.kernel.showControls.value &&
          !widget.kernel.controlsLock.value;
      // 控制栏可见时屏显整个藏起来（2.1.18）：控制栏上标题/进度/网速
      // 都有，再贴四角只会重叠；控制栏隐藏时再出来，贴角（用户截图的常态）
      if (controlsVisible) return const SizedBox.shrink();
      const top = 10.0;
      const bottom = 10.0;
      final title = showTitle ? widget.title.trim() : '';
      // 2.1.24 集数行：标题下方一行琥珀色「第12集」；getter 在 Obx 同步
      // 段里读 playIndex，切集即跟随
      final episodeText =
          showTitle ? (widget.episodeLabel?.call() ?? '') : '';
      final resText = showResolution && res.isNotEmpty
          ? res.replaceFirst('x', ' x ')
          : '';
      final showTopLeft =
          title.isNotEmpty || episodeText.isNotEmpty || resText.isNotEmpty;
      // 直播无总时长：进度时间行不出（底栏同款回落 LIVE 徽标）
      final showProgressLine = showProgress && dur > 0;
      final showSpeedLine = showSpeed && speed.isNotEmpty;
      if (!showTopLeft &&
          !showClock &&
          !showProgressLine &&
          !showSpeedLine) {
        return const SizedBox.shrink();
      }
      const anim = Duration(milliseconds: 200);
      return Stack(
        children: [
          if (showTopLeft)
            AnimatedPositioned(
              duration: anim,
              top: top,
              left: 14,
              right: 120,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (title.isNotEmpty) _text(title, ellipsis: true),
                  if (episodeText.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    _text(episodeText, color: AppColors.warning),
                  ],
                  if (resText.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    _text(resText),
                  ],
                ],
              ),
            ),
          if (showClock)
            AnimatedPositioned(
              duration: anim,
              top: top,
              right: 14,
              child: _text(_clockText),
            ),
          if (showProgressLine)
            AnimatedPositioned(
              duration: anim,
              bottom: bottom,
              left: 14,
              child: _text(
                '${DurationUtils.formatDuration(pos)} / '
                '${DurationUtils.formatDuration(dur)}',
              ),
            ),
          if (showSpeedLine)
            AnimatedPositioned(
              duration: anim,
              bottom: bottom,
              right: 14,
              child: _text(speed),
            ),
        ],
      );
    });
  }

  /// 与 KernelInfoOverlay._text 同款：11.5px 白字 + 阴影
  Widget _text(String s, {bool ellipsis = false, Color? color}) => Text(
        s,
        maxLines: ellipsis ? 1 : null,
        overflow: ellipsis ? TextOverflow.ellipsis : null,
        style: TextStyle(
          color: color ?? const Color(0xF0FFFFFF),
          fontSize: 11.5,
          letterSpacing: 0.2,
          fontFeatures: const [FontFeature.tabularFigures()],
          shadows: const [
            Shadow(
              offset: const Offset(0, 1),
              blurRadius: 3,
              color: const Color(0xA6000000),
            ),
          ],
        ),
      );
}
