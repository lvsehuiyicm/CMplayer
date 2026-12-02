import 'dart:io' show Platform;

import 'package:ds_player/pages/pip/pip_overlay_page.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:ds_player/services/t4/sniffer.dart' show SnifferService;
import 'package:flutter/foundation.dart'
    show debugPrint, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, Color, PageRouteBuilder, Route, RouteSettings,
        WidgetsBinding, Widget;
import 'package:get/get.dart';

/// Android PiP（手写 MethodChannel，docs/player/PLAYER-ENHANCE.md §三）。
/// 通道不可用 / 非 Android / 系统拒绝时静默失败（调用方无需处理）。
///
/// PiP 模式感知（docs/player/PLAYER-FIX-BATCH4-DESIGN.md §一）：系统进/出 PiP
/// 时把**整个 Activity** 缩进小窗，小窗里显示什么取决于当前 Flutter 树——
/// 原生 onPictureInPictureModeChanged 回推 [isInPip]，进入时把宿主经
/// [pipViewBuilder] 登记的纯播放视图以覆盖路由推到栈顶（壳子导航栏/
/// 详情体不进小窗），退出时弹出。宿主登记见 DetailController/LiveController
/// 的 enterPip（autoPiP 与手动按钮统一入口）。
abstract final class PipService {
  static const MethodChannel _channel = MethodChannel('com.dsplayer/pip');

  /// 全局 PiP 状态（原生回调驱动；桌面/进入失败恒 false）
  static final RxBool isInPip = false.obs;

  /// 进 PiP 前由宿主登记的小窗视图构造器（buildKernelView 产物）。
  /// null 时覆盖页渲染纯黑（autoPiP 未登记等边界兜底）。
  static Widget Function()? pipViewBuilder;

  static bool _handlerBound = false;
  static Route<void>? _overlayRoute;

  /// 尝试进入画中画。成功 true；失败 false（按钮按文档回退：无感即可）。
  static Future<bool> enterPip() async {
    if (!Platform.isAndroid) return false;
    _bindHandler();
    try {
      return await _channel.invokeMethod<bool>('enterPip') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// PiP 小窗宽高比更新（竖屏剧传 9:16，默认 16:9）。静默失败维持现值。
  static Future<void> setAspectRatio(int w, int h) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('setAspectRatio', {'w': w, 'h': h});
    } catch (_) {}
  }

  static void _bindHandler() {
    if (_handlerBound) return;
    _handlerBound = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'pipModeChanged') {
        _onPipModeChanged(call.arguments == true);
      }
      return null;
    });
  }

  static void _onPipModeChanged(bool inPip) {
    isInPip.value = inPip;
    if (inPip) {
      _pushOverlay();
    } else {
      popOverlayIfShowing();
      _armCloseWatch();
    }
  }

  /// PiP 小窗被用户关闭（点叉/划走）时的宿主回调：销毁播放，杜绝后台出声。
  /// 一次性：触发即置空，宿主每次进 PiP 重新登记
  static void Function()? onClosed;

  /// 区分「点叉关闭」与「点小窗展开回前台」：两者都回 pipModeChanged(false)。
  /// 不做生命周期事件监听——HyperOS 点叉的关闭动画会先短暂恢复全屏再
  /// finish，动画期的 onShow 会把 onHide/onShow 监听骗过早解（真机实锤）。
  /// 这里延迟 1s 后只看结果状态：前台（resumed/inactive）= 展开回 app 放过；
  /// 已不可见（hidden/paused/detached）= 被关闭
  static void _armCloseWatch() {
    if (!Platform.isAndroid) return;
    Future.delayed(const Duration(seconds: 1), () {
      if (isInPip.value) return; // 边界：期间又进了 PiP
      final state = WidgetsBinding.instance.lifecycleState;
      final inForeground = state == AppLifecycleState.resumed ||
          state == AppLifecycleState.inactive;
      debugPrint('[PIP] close-watch: state=$state → '
          '${inForeground ? 'expanded, pass' : 'closed → fire onClosed'}');
      if (!inForeground) _firePipClosed();
    });
  }

  static void _firePipClosed() {
    final cb = onClosed;
    onClosed = null;
    // 会话终结：不滞留已销毁内核的视图闭包（下次进 PiP 宿主重新登记）
    pipViewBuilder = null;
    debugPrint('[PIP] pip closed, onClosed=${cb == null ? 'null' : 'fired'}');
    cb?.call();
  }

  /// 测试钩子：直接驱动 PiP 模式切换（绕过原生通道）
  @visibleForTesting
  static void debugSetPipMode(bool inPip) => _onPipModeChanged(inPip);

  static void _pushOverlay() {
    if (_overlayRoute != null) return; // 幂等：连续 true 不重复 push
    // 小窗里只留画面：悬浮日志层挂在 main._builder（Navigator 之上），
    // 覆盖路由盖不住它，不显式遮蔽的话悬浮球/日志窗会画在小窗上
    //（运行期遮蔽机制；解除见 popOverlayIfShowing）
    LogSettings.suppressed.value = true;
    final nav = SnifferService.navigatorKey.currentState;
    if (nav == null) return;
    final route = PageRouteBuilder<void>(
      settings: const RouteSettings(name: 'pip_overlay'),
      opaque: true,
      barrierColor: const Color(0xFF000000),
      transitionDuration: Duration.zero, // 小窗内无动画必要，即时换面
      pageBuilder: (_, _, _) => const PipOverlayPage(),
    );
    _overlayRoute = route;
    nav.push(route).whenComplete(() {
      if (identical(_overlayRoute, route)) _overlayRoute = null;
    });
  }

  /// 弹出 PiP 覆盖路由（幂等：未 push / 已在 pop 动画中均为 no-op）。
  /// also 供 PipOverlayPage 回前台兜底调用（小窗被系统关闭等场景
  /// pipModeChanged(false) 可能不再来）。
  static void popOverlayIfShowing() {
    // 遮蔽解除放这里兜底：兜底路径（回前台）与「nav 为 null 没 push 成路由」
    // 都不经过 _onPipModeChanged(false)，只在那里解除会让悬浮球永远回不来
    LogSettings.suppressed.value = false;
    final route = _overlayRoute;
    if (route == null) return;
    _overlayRoute = null;
    // 只移除自己 push 的路由；isCurrent=false（已被 pop 动画带走的边界）跳过
    if (route.isCurrent) {
      route.navigator?.removeRoute(route);
    }
  }
}
