import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:material_ui/material_ui.dart';

/// 黑胶纹理圈（同心圆环）：唱片底纹不随 Transform 旋转（视觉等价且免重绘）
class _VinylGroovesPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final r = size.width / 2;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    // 纹理圈：从外缘到海报边缘
    const grooveColor = Color(0xFF2A2A28);
    for (var i = 0; i < 26; i++) {
      paint.color = grooveColor.withValues(alpha: i.isEven ? 0.55 : 0.18);
      canvas.drawCircle(
          Offset(r, r), r - 2.0 - i * (r * 0.38 / 26), paint);
    }
  }

  @override
  bool shouldRepaint(_VinylGroovesPainter oldDelegate) => false;
}

/// 黑胶高光（径向渐变叠加，恒不旋转）
class _VinylSheenPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final r = size.width / 2;
    canvas.drawCircle(
      Offset(r, r),
      r,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.5, -0.7),
          radius: 1.4,
          colors: [
            const Color(0xFFFFFFFF).withValues(alpha: 0.16),
            const Color(0xFFFFFFFF).withValues(alpha: 0.02),
            const Color(0x00000000),
          ],
        ).createShader(Rect.fromCircle(center: Offset(r, r), radius: r)),
    );
  }

  @override
  bool shouldRepaint(_VinylSheenPainter oldDelegate) => false;
}

/// 默认唱片芯（assets/images/default_cover.webp）：径向对称黑胶 label，
/// 旋转任意角度无违和。无封面与封面加载失败统一兜底，
/// 替换通用 image_outlined 破损图标（在唱片里旋转很丑）。
Widget _defaultCover(double size) => Image.asset(
      'assets/images/default_cover.webp',
      width: size,
      height: size,
      fit: BoxFit.cover,
    );

/// 旋转唱片（docs/music/MUSIC-PLAYER-DESIGN.md §七）：黑胶纹理圈 + 海报圆形裁切
/// + 中心孔。播放中 8s/圈匀速旋转，暂停减速停转（主流手感：animateTo 缓动
/// 到当前角度附近而非瞬间静止）。
class RotatingDisc extends StatefulWidget {
  const RotatingDisc({
    super.key,
    required this.coverUrl,
    required this.size,
    required this.spinning,
    this.artRatio = 0.58,
    this.shadow = true,
  });

  final String? coverUrl;
  final double size;

  /// true = 匀速旋转（播放中）
  final bool spinning;

  /// 海报占唱片直径比例（大唱片 0.58、悬浮球 0.64）
  final double artRatio;

  final bool shadow;

  @override
  State<RotatingDisc> createState() => _RotatingDiscState();
}

class _RotatingDiscState extends State<RotatingDisc>
    with TickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 8), // 8s/圈（设计 §七）
  );
  late final Animation<double> _turn =
      CurvedAnimation(parent: _ctrl, curve: Curves.linear);
  bool _wasSpinning = false;

  @override
  void initState() {
    super.initState();
    _wasSpinning = widget.spinning;
    if (_wasSpinning) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(RotatingDisc oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.spinning == _wasSpinning) return;
    _wasSpinning = widget.spinning;
    if (widget.spinning) {
      // 从当前角度续转：repeat 前先补齐上轮剩余相位，避免跳变
      _ctrl.repeat();
    } else {
      // 减速停转：顺滑滑到下一整圈（easeOut 等效「唱针抬起、惯性渐停」）
      final t = _ctrl.value;
      _ctrl.animateTo(
        (t + 0.25).ceilToDouble(),
        duration: Duration(milliseconds: (900 * (1 - (t % 1).abs())).round()),
        curve: Curves.easeOutQuad,
      );
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    final art = size * widget.artRatio;
    final hole = size * 0.075;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF20201F),
              boxShadow: widget.shadow
                  ? [
                      BoxShadow(
                        color: AppColors.text1.withValues(alpha: 0.28),
                        blurRadius: size * 0.2,
                        offset: Offset(0, size * 0.07),
                      ),
                    ]
                  : null,
            ),
          ),
          // 黑胶纹理 + 高光：不随旋转（等价视觉）
          CustomPaint(size: Size.square(size), painter: _VinylGroovesPainter()),
          // 重绘隔离（PERF B0-1）：60fps 旋转止步于此，不再上溯污染整页
          RepaintBoundary(
            child: RotationTransition(
              turns: _turn,
              child: Stack(
                alignment: Alignment.center,
                children: [
                // 海报圆形裁切；无封面/加载失败 → 默认唱片芯
                ClipOval(
                  child: SizedBox(
                    width: art,
                    height: art,
                    child: (widget.coverUrl == null || widget.coverUrl!.isEmpty)
                        ? _defaultCover(art)
                        : T4Image(
                            widget.coverUrl!,
                            width: art,
                            height: art,
                            cacheWidth: (art * 2).round(),
                            placeholder: _defaultCover(art),
                          ),
                  ),
                ),
                // 中心孔
                Container(
                  width: hole,
                  height: hole,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: AppColors.bgApp,
                    border: Border.all(
                      color: const Color(0xFFD8D6D0),
                      width: 1,
                    ),
                  ),
                ),
              ],
            ),
          ),
          ),
          CustomPaint(
            size: Size.square(size),
            painter: _VinylSheenPainter(),
          ),
        ],
      ),
    );
  }
}

/// 唱针（全屏播放页大唱片专用，原型屏2）：播放落下、暂停抬起
class DiscNeedle extends StatelessWidget {
  const DiscNeedle({
    super.key,
    required this.playing,
    required this.height,
  });

  final bool playing;
  final double height;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: height * 0.72,
      height: height,
      child: AnimatedRotation(
        turns: playing ? -0.07 : -0.13,
        duration: const Duration(milliseconds: 500),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topLeft,
        child: Align(
          alignment: Alignment.topLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: height * 0.17,
                height: height * 0.17,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(colors: [
                    Color(0xFFFFFFFF),
                    Color(0xFFC4C2BC),
                  ]),
                  border: Border.fromBorderSide(
                    BorderSide(color: Color(0xFFB0AEA8), width: 2),
                  ),
                ),
              ),
              Container(
                width: height * 0.035,
                height: height * 0.62,
                margin: EdgeInsets.only(left: height * 0.07),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(3),
                  gradient: const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0xFFD9D7D2), Color(0xFFA8A6A0)],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
