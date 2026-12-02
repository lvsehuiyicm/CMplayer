import 'dart:io' show Platform;

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart'
    show FocusHighlightStrategy, FocusManager;

/// 设备形态（docs/ui/TV-FOCUS-NAV-DESIGN.md §三）：系统判定，决定输入
/// 方式与 TV 专属行为（焦点体系/键位）。与用户可调的界面模式 UiForm
/// （models/common/ui_form.dart）正交——横屏模式 ≠ isTv，勿搅。
enum FormFactor { phone, tablet, tv, desktop }

abstract final class PlatformUtils {
  @pragma("vm:platform-const")
  static final bool isAndroid = Platform.isAndroid;
  static final bool isMobile = Platform.isAndroid || Platform.isIOS;

  @pragma("vm:platform-const")
  static final bool isWindows = Platform.isWindows;

  @pragma("vm:platform-const")
  static final bool isDesktop =
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  @pragma("vm:platform-const")
  static final bool isDarwin = Platform.isIOS || Platform.isMacOS;

  static bool _isTv = false;

  /// TV/盒子形态判定（main 启动时 [initFormFactor] 初始化，未完成前为
  /// false）。判定优先级（任一命中即 TV）：
  /// 1. 原生信号（最准）：UiModeManager.getCurrentModeType() ==
  ///    UI_MODE_TYPE_TELEVISION，经 MethodChannel 暴露（P4 落地原生实现，
  ///    缺实现时 MissingPluginException → 落信号 3 兜底）；
  /// 2. 输入信号（无触摸屏 = 非触摸输入设备，遥控/键鼠导航）：**已落地**
  ///    （2026-10-17 CM311 实锤——国内盒子固件常把 UiMode 报成 NORMAL，
  ///    仅看信号 1 致遥控盒子拿不到焦点视觉「遥控不知道在哪」；手机/平板/
  ///    模拟器恒有 touchscreen feature 不受影响）；
  /// 3. 纯 Dart 兜底恒 false——不按屏幕尺寸判定（投屏大屏手机不能被当 TV）。
  static bool get isTv => _isTv;

  /// TV 式体验形态（TV 或桌面，2026-10-08 用户拍板 PC 体验对齐 TV 版）：
  /// 焦点视觉/键位提示/控制栏时长等**交互语义**消费它；布局形态不归它
  /// 管（走 wide_layout.isLandscapeUiForm）。桌面有物理键盘，TV 自绘
  /// 键盘语义（isTvKeyboardSemantics）刻意不含桌面
  static bool get tvLike => isTv || isDesktop;

  static Future<void> initFormFactor() async {
    if (isDesktop) {
      // 桌面对齐 TV（tvLike）：键盘导航的焦点高亮走传统策略（automatic
      // 在纯键盘环境高亮时有时无，TV 同款处理）
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      return;
    }
    if (!Platform.isAndroid) return;
    try {
      _isTv = await const MethodChannel('com.dsplayer/kernel_plugin')
              .invokeMethod<bool>('isTvMode') ??
          false;
    } catch (_) {}
    // 面板自然方向快照（启动一次性）：运行中被方向锁旋转后 metrics 污染，
    // 重读会误判（原生侧同款注释）。通道缺失/异常安全回落 false
    try {
      _isLandscapePanel =
          await const MethodChannel('com.dsplayer/kernel_plugin')
                  .invokeMethod<bool>('naturalLandscape') ??
              false;
    } catch (_) {}
    if (_isTv) {
      // 纯键盘环境（遥控）下 automatic 高亮时有时无（设计稿 §四）；
      // 触摸形态保持默认 automatic，勿全局改（红线：触摸不被焦点劫持）
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
    }
  }

  static bool _isLandscapePanel = false;

  /// 面板自然方向横屏（tv34/横屏平板等「物理横屏但非 TV 判定」设备，
  /// main 启动时 [initFormFactor] 一次性快照，未完成前 false）。仅作
  /// 「跟随设备」auto→横屏 的布局方向信号；**勿混入 isTv**（那是输入
  /// 方式语义，键盘/焦点策略不能被横屏触摸设备误伤）
  static bool get isLandscapePanel => _isLandscapePanel;

  static bool _isEmulator = false;

  /// 模拟器探测（原生 Build.FINGERPRINT 特征，main 启动时异步初始化；
  /// 未完成前为 false）。仅用于选 MPV 内核时的提示，不做强制拦截
  static bool get isEmulator => _isEmulator;

  static Future<void> initEmulatorCheck() async {
    if (!Platform.isAndroid) return;
    try {
      _isEmulator = await const MethodChannel('com.dsplayer/kernel_plugin')
              .invokeMethod<bool>('isEmulator') ??
          false;
    } catch (_) {}
  }
}

/// 当前 Flutter 进程 ABI 探测（可注入 [versionSource] 便于单测）。
///
/// Stage 5e 起由 `lib/services/plugin_center/plugin_descriptor.dart` 移入
/// 此处：插件中心已删，但 IJK/MPV 内核的 ABI 门控仍需它（纯平台工具，
/// 仅依赖 `dart:io` Platform）。
class DeviceAbis {
  DeviceAbis._();

  /// Platform.version 源（测试替换）
  static String Function() versionSource = () => Platform.version;

  /// 当前进程 ABI；非 Android 返回 null（桌面不受 ABI 门控）。
  static String? processAbi() => abiFromVersion(versionSource());

  /// Platform.version 中的进程 ABI 解析。Android 形如
  /// `… on "android_arm64"`（VM 构建目标 = 进程 ABI）。
  static String? abiFromVersion(String version) {
    if (!version.contains('android')) return null;
    if (version.contains('arm64')) return 'arm64-v8a';
    if (RegExp(r'arm(?!64)').hasMatch(version)) return 'armeabi-v7a';
    if (version.contains('x64') || version.contains('x86_64')) {
      return 'x86_64';
    }
    return null;
  }

  /// 进程 ABI 是否被 [supported] 覆盖（空集 = 不限；进程 ABI 未知 = 放行）。
  static bool supported(Set<String> supported) {
    final abi = processAbi();
    if (abi == null) return true;
    return supported.isEmpty || supported.contains(abi);
  }

  /// 不支持时的诊断文案（内核回退 toast 口径）
  static String unsupportedReason(Set<String> supported) {
    final abi = processAbi() ?? '未知架构';
    return '当前设备架构（$abi）不受该插件支持'
        '${supported.isEmpty ? '' : '（需要 ${supported.join('/')}）'}';
  }
}
