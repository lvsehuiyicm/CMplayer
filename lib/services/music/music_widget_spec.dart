import 'package:flutter/widgets.dart' show EdgeInsets, Rect, Size;

/// 前台挂件形态（docs/music/MUSIC-BALL-FUSION-DESIGN.md §七设置收敛）：
/// 悬浮球融合（默认）/ 岛形胶囊（L2 前台自绘，后台照旧 L1 系统岛）/ 关闭。
/// 旧「悬浮球 + 迷你条」双开关经 [migrateWidgetForm] 迁移，老用户升级不丢设置。
enum MusicWidgetForm { ball, island, off }

/// 形态 UI 文案
String musicWidgetFormTitle(MusicWidgetForm f) => switch (f) {
      MusicWidgetForm.ball => '悬浮球融合',
      MusicWidgetForm.island => '岛形胶囊',
      MusicWidgetForm.off => '关闭',
    };

/// 三形态循环切换（设置页/DebugAutomation 共用）：ball→island→off→ball
MusicWidgetForm nextWidgetForm(MusicWidgetForm f) =>
    MusicWidgetForm.values[(f.index + 1) % MusicWidgetForm.values.length];

/// 旧双开关 → 新形态迁移（融合篇 §七）：球关 = 关闭；球开 = 悬浮球融合。
/// miniBarEnabled 的独立开关语义已并入球态单击展开（迷你条不再是常驻形态），
/// 仅保留在签名里显式表达「旧值全部参与迁移、无静默丢弃」。
MusicWidgetForm migrateWidgetForm({
  required bool ballEnabled,
  required bool miniBarEnabled,
}) {
  if (!ballEnabled) return MusicWidgetForm.off;
  return MusicWidgetForm.ball;
}

// ============ 几何常量（融合篇 §四）============

/// 悬浮球直径
const double kMusicBallSize = 56;

/// 迷你条高度
const double kMusicBarHeight = 64;

/// 迷你条水平边距（屏宽-32dp 展开）
const double kMusicBarHPad = 16;

/// 迷你条圆角
const double kMusicBarRadius = 28;

/// 底部熔断区高度
const double kMusicFuseHeight = 96;

/// 熔断区水平边距
const double kMusicFuseHMargin = 14;

/// 熔断区距屏幕底部边距（不含系统导航条）
const double kMusicFuseVMargin = 14;

/// 贴边半隐露出宽度
const double kMusicDockVisible = 28;

/// 球心 y → 迷你条顶 y：条中心 = 球心（「球的位置整行展开」），上下夹紧——
/// 顶部压在状态栏之下（minTop），底部压在熔断区之上（maxTop）。
double barTopForBallCenterY(
  double ballCenterY, {
  required double barH,
  required double minTop,
  required double maxTop,
}) {
  return (ballCenterY - barH / 2).clamp(minTop, maxTop);
}

/// 条顶 y → 收起后球心 y（= 条中心，按球安全区夹紧）
double ballCenterYForBarTop(
  double barTop, {
  required double barH,
  required double minCenterY,
  required double maxCenterY,
}) {
  return (barTop + barH / 2).clamp(minCenterY, maxCenterY);
}

/// 底部熔断区判定矩形（拖动中球心进入即熔断变红，松手隐藏挂件）。
/// 左右各缩进 hMargin、贴底部上浮 vMargin，高度 height。
Rect musicFuseRect(
  Size screen,
  EdgeInsets pad, {
  double height = kMusicFuseHeight,
  double hMargin = kMusicFuseHMargin,
  double vMargin = kMusicFuseVMargin,
}) {
  final top = screen.height - pad.bottom - vMargin - height;
  return Rect.fromLTWH(
    hMargin,
    top,
    screen.width - hMargin * 2,
    height,
  );
}

/// 贴边半隐渲染 left：露出 [visible] 宽度的窄条，其余探出屏幕（由宿主
/// Stack 的 Clip.hardEdge 裁掉）。球全态位置不变，仅渲染偏移。
double dockedBallLeft({
  required bool leftEdge,
  required double screenW,
  required EdgeInsets pad,
  required double size,
  required double visible,
}) {
  if (leftEdge) return pad.left - (size - visible);
  return screenW - pad.right - visible;
}
