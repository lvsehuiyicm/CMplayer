import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;

/// 功能映射与门控入口（open 版）。
///
/// 早期版本按 Pro 授权门控功能（影视/mcp/sandbox 等需激活码/租约）。
/// open 版去掉授权，全部功能对所有人可用——这些 getter 恒放行，保留
/// 接口语义仅为了调用方不改动（CLAUDE.md 「不散布 if (isPro)」）。
abstract final class ProCatalog {
  /// 影视类入口是否可见。open 版恒 true。
  static bool get mediaVisible => true;

  /// 该功能是否需授权。open 版恒 false。
  static bool isPaid(_) => false;

  /// 该功能当前是否可用。open 版恒 true。
  static bool available(_) => true;

  /// 首页内容源模式有效值（open 版原样返回存值；旧存值 'browser' 已随
  /// 浏览器移除而失效，回落为跟随点播源）。
  static String homeSourceModeEffective(String stored) =>
      stored == 'browser' ? homeSourceModeFollow : stored;

  static const homeSourceModeFollow = 'follow';
  static const homeSourceModeCustom = 'custom';

  /// 首页可选的源模式（open 版全部可选）。
  static List<String> get homeSourceModes => const [
        homeSourceModeFollow,
        homeSourceModeCustom,
      ];

  /// 首页源模式变更信号（切模式后首页要重建——首页是常驻缓存页，
  /// 不随 Pref 变化自动重建；写模式处必须 bump）。
  static final ValueNotifier<int> homeSourceModeRevision =
      ValueNotifier<int>(0);

  /// 写首页源模式 + bump 信号（唯一写入口）
  static void setHomeSourceMode(String mode) {
    if (!homeSourceModes.contains(mode)) return;
    Pref.homeSourceMode = mode;
    homeSourceModeRevision.value++;
  }
}