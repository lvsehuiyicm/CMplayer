import 'package:flutter/services.dart';

/// 后台灵动岛原生悬浮窗桥（docs/music/MUSIC-BALL-FUSION-DESIGN.md §七）：
/// 形态=岛形胶囊 + 后台开关开时，app 退后台/桌面在状态栏挖孔位置保留黑胶囊岛。
/// 原生侧 IslandOverlay.kt；全部调用吞异常（桌面 MissingPluginException /
/// 未授权 BadTokenException 静默——调用方无需判平台）。
abstract final class IslandOverlay {
  static const _ch = MethodChannel('com.dsplayer/island');

  static Future<bool> isPermissionGranted() async {
    try {
      return await _ch.invokeMethod<bool>('isPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 跳系统「显示在其他应用上层」授权页（授权结果不回调，重开开关时再探测）
  static Future<void> requestPermission() async {
    try {
      await _ch.invokeMethod('requestPermission');
    } catch (_) {}
  }

  /// 退后台呈现（已显示则仅更新内容）
  static Future<void> show({
    required String title,
    String? cover,
    required bool playing,
  }) async {
    try {
      await _ch.invokeMethod('show', {
        'title': title,
        'cover': cover,
        'playing': playing,
      });
    } catch (_) {}
  }

  /// 曲目/播放态变化跟随（未显示时原生侧 no-op）
  static Future<void> update({
    required String title,
    String? cover,
    required bool playing,
  }) async {
    try {
      await _ch.invokeMethod('update', {
        'title': title,
        'cover': cover,
        'playing': playing,
      });
    } catch (_) {}
  }

  /// 回前台/清队列收岛
  static Future<void> hide() async {
    try {
      await _ch.invokeMethod('hide');
    } catch (_) {}
  }
}
