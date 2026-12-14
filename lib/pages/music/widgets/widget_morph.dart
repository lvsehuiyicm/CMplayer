import 'dart:math' as math;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/marquee_text.dart';
import 'package:ds_player/pages/music/music_overlay_host.dart';
import 'package:ds_player/pages/music/widgets/queue_sheet.dart';
import 'package:ds_player/pages/music/widgets/rotating_disc.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/music/music_widget_spec.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐挂件「球↔条」双态宿主（docs/music/MUSIC-BALL-FUSION-DESIGN.md §三~§六）：
/// 常态 56dp 旋转悬浮球（吸边停靠 + 贴边半隐）；单击球在原地整行 morph 展开
/// 迷你条（350ms easeOutCubic），收起 morph 回球（280ms easeInCubic）。
///
/// **旋转共享原则（验收红线）**：碟体是跨态同一节点（Stack 内同一
/// AnimatedPositioned 槽位），morph 只是容器几何变化，RotatingDisc 的
/// AnimationController 不重建、旋转角度永不重置。
///
/// 关闭双保险：长按弹底部菜单【进播放页/隐藏挂件/取消】+ 拖到底部 96dp
/// 熔断区（进入变朱红，松手隐藏）——隐藏 = 只藏 UI 不停播（通知栏照常控制），
/// 底部恢复 pill 由宿主呈现。
class WidgetMorph extends StatefulWidget {
  const WidgetMorph({super.key});

  @override
  State<WidgetMorph> createState() => _WidgetMorphState();
}

class _WidgetMorphState extends State<WidgetMorph>
    with SingleTickerProviderStateMixin {
  // 几何状态（球心 = 全态位置；贴边半隐只改渲染偏移不改 _center，球位不丢）
  Offset _center = Offset.zero;
  Size _lastScreen = Size.zero;
  bool _posReady = false;
  bool _dragging = false;
  bool _moved = false;
  bool _docked = false;
  bool _leftEdge = true;
  bool _fuseHot = false;
  bool _lastExpanded = false;

  /// 布局真实约束（LayoutBuilder 口径）。几何计算禁用 MediaQuery.sizeOf：
  /// builder 层在 uiScale≠1 时把 size 除回等效口径，而挂件所在 Stack 的
  /// 布局约束是缩放后的视口——按 size 写死的迷你条宽度会右侧溢出屏幕
  /// （折叠钮被顶出屏外的实锤根因），约束口径必须以 LayoutBuilder 为准
  Size _screen = Size.zero;
  EdgeInsets _pad = EdgeInsets.zero;

  // 光晕呼吸（2s 循环，仅播放中且球全态）
  late final AnimationController _halo = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2000),
  );

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('music_widget', {
      'music.widget.expand': () =>
          MusicRouteObserver.instance.showMiniBar.value = true,
      'music.widget.collapse': _collapse,
      'music.widget.player': MusicController.to.openPlayerPage,
      'music.widget.hide': _hide,
      'music.widget.menu': _showMenu,
      'music.widget.play': MusicController.to.playPause,
      'music.widget.next': MusicController.to.playNext,
      'music.widget.prev': MusicController.to.playPrev,
      'music.widget.queue': () => showQueueSheet(Get.context!),
      'music.widget.off': MusicController.to.stopAndClear,
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('music_widget');
    _halo.dispose();
    super.dispose();
  }

  void _ensurePos(Size screen, EdgeInsets pad) {
    if (_posReady) return;
    _posReady = true;
    final ratios = Pref.musicFabPos;
    if (ratios != null) {
      _center = Offset(
        ratios[0].clamp(0.0, 1.0) * screen.width,
        ratios[1].clamp(0.0, 1.0) * screen.height,
      );
    } else {
      _center = Offset(
        screen.width - pad.right - 6 - kMusicBallSize / 2,
        screen.height - pad.bottom - 148,
      );
    }
    _center = _clamp(_center, screen, pad);
  }

  /// 拖动可达范围：顶部压状态栏之下；底部放行进熔断区（球心须能探入判定矩形）
  static Offset _clamp(Offset c, Size screen, EdgeInsets pad) {
    final dx = c.dx.clamp(pad.left + 4 + kMusicBallSize / 2,
        screen.width - pad.right - 4 - kMusicBallSize / 2);
    final dy = c.dy.clamp(pad.top + 8 + kMusicBallSize / 2,
        screen.height - pad.bottom - 12);
    return Offset(dx, dy);
  }

  void _persist(Size screen) {
    try {
      Pref.musicFabPos = [
        (_center.dx / screen.width).clamp(0.0, 1.0),
        (_center.dy / screen.height).clamp(0.0, 1.0),
      ];
    } catch (_) {}
  }

  // ============ 手势（融合篇 §五手势映射表）============

  void _onTap() {
    if (_moved) {
      _moved = false;
      return;
    }
    final c = MusicController.to;
    if (c.widgetHidden.value) return;
    if (MusicRouteObserver.instance.showMiniBar.value) {
      c.openPlayerPage(); // 单击条身 → 全屏播放页
      return;
    }
    if (_docked) {
      setState(() => _docked = false); // 贴边半隐单击弹回全态
      return;
    }
    MusicRouteObserver.instance.showMiniBar.value = true; // 单击球 → 整行 morph
  }

  void _onPanStart(DragStartDetails d) {
    setState(() {
      _dragging = true;
      _moved = false;
      _docked = false; // 拖动即脱离半隐，全态跟手
      _fuseHot = false;
    });
  }

  void _onPanUpdate(DragUpdateDetails d) {
    if (d.delta.distanceSquared > 25) _moved = true;
    final screen = _screen;
    final pad = _pad;
    final next = _clamp(_center + d.delta, screen, pad);
    setState(() {
      _center = next;
      _fuseHot = musicFuseRect(screen, pad).contains(next);
    });
  }

  void _onPanEnd(DragEndDetails d) {
    final screen = _screen;
    final pad = _pad;
    final hot = _fuseHot;
    setState(() {
      _dragging = false;
      _fuseHot = false;
    });
    if (hot) {
      _hide(); // 熔断：只藏 UI 不停播
      return;
    }
    _snap(screen, pad);
    _persist(screen);
  }

  /// 松手吸边：距左/右 < 40 → 贴边并收拢半隐（露出 28dp）
  void _snap(Size screen, EdgeInsets pad) {
    var c = _center;
    final leftGap = c.dx - kMusicBallSize / 2 - pad.left;
    final rightGap =
        screen.width - pad.right - (c.dx + kMusicBallSize / 2);
    var docked = false;
    var leftEdge = _leftEdge;
    if (leftGap < 40 && leftGap <= rightGap) {
      c = Offset(pad.left + 4 + kMusicBallSize / 2, c.dy);
      docked = true;
      leftEdge = true;
    } else if (rightGap < 40) {
      c = Offset(screen.width - pad.right - 4 - kMusicBallSize / 2, c.dy);
      docked = true;
      leftEdge = false;
    }
    setState(() {
      _center = _clamp(c, screen, pad);
      _docked = docked;
      _leftEdge = leftEdge;
    });
  }

  void _onBarSwipe(DragEndDetails d) {
    if ((d.primaryVelocity ?? 0) > 120) _collapse(); // 条身下滑 = 收起
  }

  /// 条 → 球：球回到最近边缘、条中心 y（设计 §三 BAR→BALL）
  void _collapse() {
    final screen = _screen;
    final pad = _pad;
    final barTop = barTopForBallCenterY(
      _center.dy,
      barH: kMusicBarHeight,
      minTop: pad.top + 8,
      maxTop:
          screen.height - pad.bottom - kMusicBarHeight - kMusicFuseHeight,
    );
    final cy = ballCenterYForBarTop(
      barTop,
      barH: kMusicBarHeight,
      minCenterY: pad.top + 8 + kMusicBallSize / 2,
      maxCenterY: screen.height - pad.bottom - 8 - kMusicBallSize / 2,
    );
    final leftEdge = _center.dx < screen.width / 2;
    setState(() {
      _leftEdge = leftEdge;
      _docked = false;
      _center = Offset(
        leftEdge
            ? pad.left + 4 + kMusicBallSize / 2
            : screen.width - pad.right - 4 - kMusicBallSize / 2,
        cy,
      );
    });
    MusicRouteObserver.instance.showMiniBar.value = false;
    _persist(screen);
  }

  /// 隐藏挂件（熔断/菜单共用）：回球态再隐藏，恢复时呈现悬浮球（HIDDEN→BALL）
  void _hide() {
    MusicRouteObserver.instance.showMiniBar.value = false;
    MusicController.to.hideWidget();
  }

  // 审计 A：函数体守卫覆盖三通道（UI 手势/UiActions/adb）防重复弹出
  static bool _menuShowing = false;

  Future<void> _showMenu() async {
    if (_menuShowing) return;
    _menuShowing = true;
    // 挂件挂在 builder 层（Navigator 之外），必须用 navigator 语境弹底部单
    // （悬浮日志同款坑：本层 context 无 Navigator 实锤）
    // 守卫复位必须 whenComplete：函数在 await 完成前就返回了 Future，try/finally 不可用
    await showAppSheetBox<void>(
      Get.context!,
      backgroundColor: AppColors.bgSurface,
      builder: (context) => SafeArea(
        top: false,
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
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('悬浮球',
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text1)),
              ),
            ),
            ListTile(
              dense: true,
              leading: Icon(Icons.play_circle_outline_rounded,
                  color: AppColors.text2),
              title:
                  Text('进入播放页', style: TextStyle(color: AppColors.text1)),
              onTap: () {
                Navigator.pop(context);
                MusicController.to.openPlayerPage();
              },
            ),
            ListTile(
              dense: true,
              leading:
                  Icon(Icons.visibility_off_outlined, color: AppColors.primary),
              title: Text('隐藏挂件（播放不停）',
                  style: TextStyle(color: AppColors.primary)),
              onTap: () {
                Navigator.pop(context);
                _hide();
              },
            ),
            ListTile(
              dense: true,
              leading: Icon(Icons.stop_circle_outlined, color: AppColors.text2),
              title: Text('关闭音乐（停止播放）',
                  style: TextStyle(color: AppColors.text1)),
              onTap: () {
                Navigator.pop(context);
                // todo4#12：真正停止（停内核+清队列+撤通知栏/岛），
                // 区别于上方仅隐藏 UI 的 _hide
                MusicController.to.stopAndClear();
              },
            ),
            ListTile(
              dense: true,
              leading: Icon(Icons.close_rounded, color: AppColors.text2),
              title: Text('取消', style: TextStyle(color: AppColors.text1)),
              onTap: () => Navigator.pop(context),
            ),
          ],
        ),
      ),
    ).whenComplete(() => _menuShowing = false);
  }

  // ============ 构建 ============

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return LayoutBuilder(builder: (context, cons) {
      final screen = cons.biggest;
      _screen = screen;
      _pad = pad;
      _ensurePos(screen, pad);
      if (_lastScreen != Size.zero && _lastScreen != screen) {
        _center = Offset(
          _center.dx / _lastScreen.width * screen.width,
          _center.dy / _lastScreen.height * screen.height,
        );
      }
      _lastScreen = screen;
      return Obx(() {
        final c = MusicController.to;
        // Rx 链同步读取（queue/index/playState/showMiniBar/widgetHidden），
        // 防零依赖 Obx 断言（实锤坑）
        final q = c.queue;
        final i = c.index.value;
        final track = (i >= 0 && i < q.length) ? q[i] : c.current;
        final playing = c.playState.value == MusicPlayState.playing;
        final hidden = c.widgetHidden.value;
        final expanded =
            MusicRouteObserver.instance.showMiniBar.value && !hidden;

        final barW = screen.width - kMusicBarHPad * 2;
        final barTop = barTopForBallCenterY(
          _center.dy,
          barH: kMusicBarHeight,
          minTop: pad.top + 8,
          maxTop:
              screen.height - pad.bottom - kMusicBarHeight - kMusicFuseHeight,
        );
        final left = expanded
            ? kMusicBarHPad
            : _docked
                ? dockedBallLeft(
                    leftEdge: _leftEdge,
                    screenW: screen.width,
                    pad: pad,
                    size: kMusicBallSize,
                    visible: kMusicDockVisible)
                : _center.dx - kMusicBallSize / 2;
        final top = expanded ? barTop : _center.dy - kMusicBallSize / 2;
        final width = expanded ? barW : kMusicBallSize;
        final height = expanded ? kMusicBarHeight : kMusicBallSize;

        // 动效（融合篇 §六）：morph 350/280 各向曲线；吸边/贴边 420ms 弹簧
        Duration dur;
        Curve curve;
        if (_dragging) {
          dur = Duration.zero;
          curve = Curves.linear;
        } else if (expanded != _lastExpanded) {
          dur = Duration(milliseconds: expanded ? 350 : 280);
          curve = expanded ? Curves.easeOutCubic : Curves.easeInCubic;
        } else {
          dur = const Duration(milliseconds: 420);
          curve = Curves.easeOutBack;
        }
        _lastExpanded = expanded;

        final haloOn = playing && !expanded && !_docked && !hidden;
        if (haloOn) {
          if (!_halo.isAnimating) _halo.repeat();
        } else if (_halo.isAnimating) {
          _halo.stop();
        }

        // 勿改回 Positioned.fill：本 build 顶层是 LayoutBuilder（悬浮件
        // 几何口径修复），它会断 ParentData 链——Positioned 必须放进这里
        // 自建的 Stack（宿主已用 Positioned.fill 提供全屏约束）。
        // ParentData 断链 = Positioned 全部失效 → 挂件定位/尺寸错乱，
        // 鸿蒙设备实测渲染成「一团白雾」（2026-09-22 v0.4.9 回归实锤）
        return Stack(
          fit: StackFit.expand,
          children: [
              // 底部熔断区：仅拖动中浮现，恒 IgnorePointer（不吞页面手势）
              Positioned(
                left: kMusicFuseHMargin,
                right: kMusicFuseHMargin,
                bottom: pad.bottom + kMusicFuseVMargin,
                height: kMusicFuseHeight,
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: _dragging ? 1 : 0,
                    duration: const Duration(milliseconds: 160),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: AppColors.primary
                            .withValues(alpha: _fuseHot ? 0.10 : 0.03),
                        border: Border.all(
                          color: AppColors.primary
                              .withValues(alpha: _fuseHot ? 1 : 0.25),
                          width: 1.5,
                        ),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        _fuseHot ? '松手隐藏挂件（播放不停）' : '拖到此处隐藏挂件（播放不停）',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.primary
                              .withValues(alpha: _fuseHot ? 1 : 0.6),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              // 球↔条主体（同一节点双态渲染）
              AnimatedPositioned(
                duration: dur,
                curve: curve,
                left: left.isFinite ? left : 0,
                top: top.isFinite ? top : 0,
                width: width,
                height: height,
                child: IgnorePointer(
                  ignoring: hidden,
                  child: AnimatedScale(
                    scale: hidden ? 0.4 : 1,
                    duration: const Duration(milliseconds: 250),
                    curve: Curves.easeOutCubic,
                    child: AnimatedOpacity(
                      opacity: hidden ? 0 : 1,
                      duration: const Duration(milliseconds: 250),
                      child: GestureDetector(
                        // 命中只在本体，不吞页面事件
                        behavior: HitTestBehavior.deferToChild,
                        onTap: _onTap,
                        onLongPress: _showMenu,
                        onPanStart: expanded ? null : _onPanStart,
                        onPanUpdate: expanded ? null : _onPanUpdate,
                        onPanEnd: expanded ? null : _onPanEnd,
                        onVerticalDragEnd: expanded ? _onBarSwipe : null,
                        child: AnimatedContainer(
                          duration: dur,
                          curve: curve,
                          decoration: BoxDecoration(
                            color: AppColors.bgSurface,
                            // 56dp 圆角 28 = 正圆；64dp 圆角 28 = 胶囊条，同值连续过渡
                            borderRadius:
                                BorderRadius.circular(kMusicBarRadius),
                            border: AppColors.isDark
                                ? Border.all(color: AppColors.border)
                                : null,
                            boxShadow: [
                              BoxShadow(
                                color:
                                    AppColors.text1.withValues(alpha: 0.16),
                                blurRadius: 18,
                                offset: const Offset(0, 6),
                              ),
                            ],
                          ),
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              // 金色呼吸光晕（播放中球全态；贴边收起）
                              if (haloOn)
                                Positioned(
                                  left: -7,
                                  top: -7,
                                  width: kMusicBallSize + 14,
                                  height: kMusicBallSize + 14,
                                  child: IgnorePointer(
                                    // 重绘隔离（PERF B0-1）：光晕呼吸止步于此
                                    child: RepaintBoundary(
                                      child: AnimatedBuilder(
                                      animation: _halo,
                                      builder: (_, _) => CustomPaint(
                                        painter: _HaloPainter(
                                          0.22 +
                                              0.5 *
                                                  (0.5 -
                                                      0.5 *
                                                          math.cos(
                                                              2 *
                                                                  math.pi *
                                                                  _halo
                                                                      .value)),
                                        ),
                                      ),
                                      ),
                                    ),
                                  ),
                                ),
                              // 碟体：跨态单节点（旋转永不重置——验收红线）
                              AnimatedPositioned(
                                duration: dur,
                                curve: curve,
                                left: expanded ? 10 : 4,
                                top: expanded ? 10 : 4,
                                width: expanded ? 44 : 48,
                                height: expanded ? 44 : 48,
                                child: LayoutBuilder(
                                  builder: (context, cons) {
                                    final discSize =
                                        cons.biggest.shortestSide;
                                    return RotatingDisc(
                                      coverUrl: track?.cover,
                                      size: discSize,
                                      spinning: playing,
                                      artRatio: 0.64,
                                      shadow: false,
                                    );
                                  },
                                ),
                              ),
                              // 条内容层
                              Positioned.fill(
                                child: IgnorePointer(
                                  ignoring: !expanded,
                                  child: AnimatedOpacity(
                                    opacity: expanded ? 1 : 0,
                                    duration:
                                        const Duration(milliseconds: 220),
                                    child: Padding(
                                      padding: const EdgeInsets.only(
                                          left: 62, right: 2),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                MarqueeText(
                                                  track?.title ?? '',
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    fontWeight:
                                                        FontWeight.w600,
                                                    color: AppColors.text1,
                                                  ),
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  _subText(c, track),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                      fontSize: 10.5,
                                                      color:
                                                          AppColors.text3),
                                                ),
                                              ],
                                            ),
                                          ),
                                          _barIcon(
                                            Icons.skip_previous_rounded,
                                            c.playPrev,
                                          ),
                                          Container(
                                            width: 38,
                                            height: 38,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: AppColors.primary,
                                              boxShadow: [
                                                BoxShadow(
                                                  color: AppColors.primary
                                                      .withValues(
                                                          alpha: 0.3),
                                                  blurRadius: 10,
                                                  offset:
                                                      const Offset(0, 3),
                                                ),
                                              ],
                                            ),
                                            child: IconButton(
                                              padding: EdgeInsets.zero,
                                              icon: Icon(
                                                playing
                                                    ? Icons.pause_rounded
                                                    : Icons.play_arrow_rounded,
                                                size: 24,
                                                color: AppColors.bgSurface,
                                              ),
                                              onPressed: c.playPause,
                                            ),
                                          ),
                                          _barIcon(
                                            Icons.skip_next_rounded,
                                            c.playNext,
                                          ),
                                          _barIcon(
                                            Icons.queue_music_rounded,
                                            () => showQueueSheet(
                                                Get.context!),
                                            iconSize: 22,
                                            color: AppColors.gold,
                                          ),
                                          _barIcon(
                                            Icons
                                                .keyboard_double_arrow_right_rounded,
                                            _collapse,
                                            iconSize: 22,
                                            color: AppColors.text3,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
        );
      });
    });
  }

  /// 迷你条控制排按钮：紧凑约束（36dp 命中区），保证最窄屏 + 大字号下
  /// 五钮全在条内不溢出（默认 48dp 命中区会把折叠钮顶出条外）
  Widget _barIcon(
    IconData icon,
    VoidCallback onTap, {
    double iconSize = 24,
    Color? color,
  }) {
    return SizedBox(
      width: 36,
      height: 36,
      child: IconButton(
        padding: EdgeInsets.zero,
        icon: Icon(icon, size: iconSize, color: color ?? AppColors.text2),
        onPressed: onTap,
      ),
    );
  }

  /// 灰字副行：站点 · 音频后缀 · 循环模式
  static String _subText(MusicController c, MusicTrack? track) {
    final siteName = track?.siteName;
    final audioExt = track?.audioExt;
    final bits = <String>[
      if (siteName?.isNotEmpty ?? false) siteName!,
      if (audioExt?.isNotEmpty ?? false) audioExt!,
      c.modeTitle,
    ];
    return bits.join(' · ');
  }
}

/// 金色呼吸光晕（圆环描边，alpha 随 2s 控制器脉动）
class _HaloPainter extends CustomPainter {
  _HaloPainter(this.alpha);

  final double alpha;

  @override
  void paint(Canvas canvas, Size size) {
    final r = size.width / 2;
    canvas.drawCircle(
      Offset(r, r),
      r - 1.5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..color = AppColors.gold.withValues(alpha: alpha),
    );
  }

  @override
  bool shouldRepaint(_HaloPainter oldDelegate) => oldDelegate.alpha != alpha;
}
