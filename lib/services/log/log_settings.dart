import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart';

/// 悬浮日志开关桥（docs/infra/LOGGER-DESIGN.md §4.4）：悬浮层宿主只监听本
/// notifier——开关变化才重建整层；日志高频写入走 LogBus.revision，
/// 不触发宿主层重建。写路径统一走 [setEnabled]（Pref 与 notifier 同步）。
abstract final class LogSettings {
  static final ValueNotifier<bool> enabled =
      ValueNotifier<bool>(Pref.logEnabled);

  /// 全屏遮挡场景的运行期遮蔽（画中画等）：置 true 时悬浮按钮/
  /// 窗口整体隐藏但不落 Pref——遮挡页 dispose 自动恢复，与用户开关独立
  static final ValueNotifier<bool> suppressed = ValueNotifier<bool>(false);

  /// 系统返回键接管（2026-09-13 用户反馈）：悬浮窗/弹层开着时返回键先
  /// 收起它们。悬浮层挂在 main._builder（路由栈外），不接管的话返回键
  /// 直接进 ShellPage 双击退出，且「再按一次退出」toast 会被贴底窗口
  /// 盖住看不见。由 _LogOverlayState 注册；返回 true = 已消费本次返回。
  static bool Function()? backHandler;

  static void setEnabled(bool v) {
    if (enabled.value == v) return;
    Pref.logEnabled = v;
    if (v) {
      // 悬浮日志开关打开 → 本次恒从精简模式起步（HARMONY-DIAG-DESIGN §6.1，
      // R4）：用户手动切专业后同一开启会话内记住（switchMode 落 Pref），
      // 关闭再开由这里强制回精简
      Pref.logWinMode = 'simple';
    } else {
      // 关闭悬浮日志时重置窗口几何：重新开启后点按钮以迷你条贴底出现
      //（干净初始态——否则恢复上次任意位置/形态，2026-09-10 用户反馈）
      Pref.logWinRect = null;
      Pref.logWinPreset = 'mini';
      // 补重置 mode（下次开启由上方强制精简，此处复位默认值防脏读）
      Pref.logWinMode = 'pro';
    }
    enabled.value = v;
  }

  /// 外部改写 Pref（如调试通道）后的回捞
  static void refresh() {
    final v = Pref.logEnabled;
    if (enabled.value != v) enabled.value = v;
  }

  /// 采集级别下限（LogLevel.index）。Pref 只存用户覆盖值（>=0），
  /// -1 = 跟随运行时默认：debug 全收、release 从 INFO 起（HARMONY-DIAG
  /// §3.1）——release 接管 debugPrint 后靠这道默认门滤掉海量 D 级行，
  /// W/E 级（关键词启发）与显式 API 不受影响。
  static int get levelFloor {
    final v = Pref.logLevel;
    if (v >= 0) return v;
    return kReleaseMode ? LogLevel.info.index : 0;
  }
}
