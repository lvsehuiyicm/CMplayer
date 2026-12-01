import 'dart:io';

import 'package:ds_player/pages/child_lock/child_lock_controller.dart';
import 'package:ds_player/pages/child_lock/widgets/seven_segment_lock.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 童锁启动验证页（docs/ui/CHILD-LOCK-DESIGN.md）：
/// 冷启动拦截页：随机目标数字 + 七段 LED，用户逐段点亮后确认；
/// 拼对 → 进主界面；拼错 → 全屏红闪后**退出应用**（不给重试，防穷举）。
///
/// 背景：Scaffold 透明，`AppBackground.globalWrapper` 的全局背景层自动透出
/// （用户外观选中的背景，含 blur/dim/opacity 全套令牌）；仅 bgType=none
/// （用户从未设置背景）时自绘兜底内置第一张壁纸 assets/bg/01.webp（§9）。
class ChildLockPage extends StatefulWidget {
  const ChildLockPage({super.key});

  @override
  State<ChildLockPage> createState() => _ChildLockPageState();
}

class _ChildLockPageState extends State<ChildLockPage> {
  // Get.put 注册：DebugAutomation dump 读亮段/目标（排障）；put 覆盖旧实例
  final ChildLockController _c = Get.put(ChildLockController());

  /// 错误红闪层可见性（闪 2×180ms 后退出）
  bool _flash = false;

  @override
  void initState() {
    super.initState();
    // 锁页是全屏遮挡场景：悬浮日志按钮/窗口整体隐藏（不落 Pref，验证
    // 通过随本页 dispose 自动恢复）。initState 处于 build 阶段——此处
    // 同步写 notifier，祖先 LogOverlayHost 的 ListenableBuilder 会被
    // 后代标 dirty 而遭框架拒绝（通知永久丢失，fab 残留），必须延帧
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) LogSettings.suppressed.value = true;
    });
    // 七段/确认语义 id（DebugAutomation 禁坐标铁律）：自动化仍需截图读
    // 目标数字逐段点亮，不构成绕过面
    UiActions.bindScope('childlock', {
      for (final seg in kSegmentNames)
        'childlock.seg.$seg': () => setState(() => _c.toggle(seg)),
      'childlock.confirm': _onConfirm,
      'childlock.clear': () => setState(_c.clear),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('childlock');
    // 与 initState 同构：unmount 阶段同步写 notifier，祖先
    // LogOverlayHost 的 markNeedsBuild 会被框架拒绝（通知丢失、fab 不
    // 恢复，2026-09-13 真机实锤），同样延帧解除遮蔽
    WidgetsBinding.instance.addPostFrameCallback((_) {
      LogSettings.suppressed.value = false;
    });
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      // 锁页是第一路由：禁掉 pop 语义，返回键/ESC 均无法绕过（§7）
      canPop: false,
      child: Scaffold(
        // 透明 → 透出全局背景层（外观当前背景）；无 AppBar，背景铺满含状态栏
        backgroundColor: Colors.transparent,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // 无外观背景时兜底（有背景时全局层已在下层，这里不再重复铺）
            if (!AppBackground.enabled) _fallbackBackground(cs.brightness),
            SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 16,
                  ),
                  // 横屏（宽>高）改左右分栏：左 LED、右数字+按钮——纵排在
                  // 横屏高度不够，确认/清空被挤出屏外且锁页禁 pop（用户被困）
                  child: Builder(builder: (context) {
                    // 按窗口宽高比判向（LayoutBuilder 在纵滚内部 maxHeight
                    // 无界，宽高比恒 false 走纵排——横屏分支永不可达）
                    final size = MediaQuery.sizeOf(context);
                    final landscape = size.width > size.height;
                    final titleCol = Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '童锁已启用',
                          style: TextStyle(
                            fontSize: 12,
                            letterSpacing: 2,
                            color: AppColors.text2,
                          ),
                        ),
                        const SizedBox(height: 18),
                        Text(
                          '目标数字',
                          style: TextStyle(
                            fontSize: 11,
                            letterSpacing: 2,
                            color: AppColors.text3,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${_c.target}',
                          style: TextStyle(
                            fontSize: landscape ? 48 : 64,
                            fontWeight: FontWeight.w700,
                            height: 1,
                            color: AppColors.primary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          '点亮 LED 拼出上方数字',
                          style: TextStyle(
                              fontSize: 12, color: AppColors.text2),
                        ),
                        const SizedBox(height: 14),
                        _confirmButton(),
                        _clearButton(),
                      ],
                    );
                    if (!landscape) {
                      // 竖屏 = TV 批次前原顺序原间距（数字→LED→提示→按钮）。
                      // titleCol 是横屏分栏形态（LED 在左），勿复用到竖屏——
                      // 2026-09-25 实锤复用会打乱竖屏动线（LED 垫底）
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '童锁已启用',
                            style: TextStyle(
                              fontSize: 12,
                              letterSpacing: 2,
                              color: AppColors.text2,
                            ),
                          ),
                          const SizedBox(height: 18),
                          Text(
                            '目标数字',
                            style: TextStyle(
                              fontSize: 11,
                              letterSpacing: 2,
                              color: AppColors.text3,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${_c.target}',
                            style: TextStyle(
                              fontSize: 64,
                              fontWeight: FontWeight.w700,
                              height: 1,
                              color: AppColors.primary,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(height: 20),
                          _ledPanel(context),
                          const SizedBox(height: 16),
                          Text(
                            '点亮 LED 拼出上方数字',
                            style: TextStyle(fontSize: 12, color: AppColors.text2),
                          ),
                          const SizedBox(height: 18),
                          _confirmButton(),
                          _clearButton(),
                        ],
                      );
                    }
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        _ledPanel(context),
                        const SizedBox(width: 36),
                        titleCol,
                      ],
                    );
                  }),
                ),
              ),
            ),
            // 错误全屏红闪（不弹文案：闪红即直觉反馈，§9）
            IgnorePointer(
              child: AnimatedOpacity(
                opacity: _flash ? 1 : 0,
                duration: const Duration(milliseconds: 90),
                child: ColoredBox(color: AppColors.danger.withValues(alpha: 0.9)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 确认/清空按钮：焦点视觉走主题层按钮 focused 态（TV-FOCUS-FIX §三.1a
  /// 的 overlay+描边）——不包 DsFocusable：FilledButton 自带焦点 node，
  /// 外层再包 DsFocusable 会双 node 分离、视觉永不触发（真机实锤）。
  /// 竖屏/横屏两处布局共用。
  Widget _confirmButton() => FilledButton(
        onPressed: _onConfirm,
        style: FilledButton.styleFrom(
          minimumSize: const Size(160, 40),
        ),
        child: const Text('确 认'),
      );

  Widget _clearButton() => TextButton(
        onPressed: _c.isEmpty ? null : () => setState(_c.clear),
        child: const Text('清空重拼'),
      );

  Widget _ledPanel(BuildContext context) {    final panel = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
      child: SevenSegmentLock(
        lit: _c.lit,
        accent: AppColors.primary,
        onToggle: (seg) => setState(() => _c.toggle(seg)),
        // 遥控器入口：初始焦点落顶段（2026-09-25 tv34 实锤无入口时
        // 方向键/TAB 全部无效，遥控器在锁页被锁死）
        autofocusSegment: 'a',
      ),
    );
    // 卡片语义：日场柔影 / 夜场描边（AppColors.cardShadow / cardBorder）
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(20),
        boxShadow: AppColors.cardShadow,
        border: AppColors.cardBorder,
      ),
      child: panel,
    );
  }

  /// bgType=none 兜底背景：内置第一张壁纸 + layerOf 同款上下渐变蒙层
  /// （夜场垫暗 ×1.25），保证浅色壁纸在暗底也可读（§9）
  Widget _fallbackBackground(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    final base = 0.14 + Pref.bgDim.clamp(0.0, 0.7) * 0.62;
    final dim = dark ? base * 1.25 : base;
    final scrim = dark ? Colors.black : Colors.white;
    return Stack(
      fit: StackFit.expand,
      children: [
        Image.asset(
          kBuiltinImageBackgrounds.first,
          fit: BoxFit.cover,
          gaplessPlayback: true,
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0.0, 0.45, 1.0],
              colors: [
                scrim.withValues(alpha: dim * 0.5),
                scrim.withValues(alpha: dim),
                scrim.withValues(alpha: dim * 1.35),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _onConfirm() async {
    if (_c.verify()) {
      // 通过：进主界面（锁页是第一路由，off 掉避免返回键回到锁页）
      Get.offAllNamed(Routes.shell);
      return;
    }
    // 失败：红闪后退出应用（进程结束，无状态可续 → 无法穷举，§3/§7）
    for (var i = 0; i < 2; i++) {
      if (!mounted) return;
      setState(() => _flash = true);
      await Future<void>.delayed(const Duration(milliseconds: 180));
      if (!mounted) return;
      setState(() => _flash = false);
      await Future<void>.delayed(const Duration(milliseconds: 180));
    }
    _exitApp();
  }

  Future<void> _exitApp() async {
    if (Platform.isAndroid) {
      SystemNavigator.pop();
    } else {
      exit(0);
    }
  }
}
