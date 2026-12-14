import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter/services.dart';

import 'package:ds_player/utils/storage_pref.dart';

/// 系统通知权限兜底（Android 13+ POST_NOTIFICATIONS，音乐媒体通知）：
/// targetSdk 28 的老行为 = 系统建渠道后首启自动弹**一次性**授权框，用户点过
/// 「不允许」即永不重弹（重装才重置）；媒体通知虽被 AOSP 豁免此权限，
/// MagicOS 等国产 ROM 的通知管理层未必放行豁免（荣耀 Android 16 无系统通知
/// 栏的排查主 suspect）。Manifest 已声明权限，此处经原生通道
/// `com.dsplayer/media_notif`（MainActivity 注册）探测/申请。
///
/// 触发点 = MusicController._publishTrack（媒体通知发布的唯一咽喉，换轨/
/// 恢复/封面就绪全经过）；每次安装只主动弹一次（Pref.musicNotifAsked），
/// 已拒过的会话内首个轨道 toast 指路系统设置，不反复骚扰。全部异常静默
/// （桌面 MissingPluginException / 未 init，同 IslandOverlay 口径）。
abstract final class MediaNotif {
  static const _ch = MethodChannel('com.dsplayer/media_notif');

  /// 并发重入守卫（同帧多路径触发：换轨 + 封面回填重发布）
  static bool _busy = false;

  /// 已拒场景的指路 toast 每会话至多一次
  static bool _hinted = false;

  /// 系统通知是否可用（通道异常按 true 兜底不打扰）
  static Future<bool> isEnabled() async {
    try {
      return await _ch.invokeMethod<bool>('isEnabled') ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 起播路径调用（fire-and-forget，不阻塞发布）
  static Future<void> ensureOnPublish() async {
    if (_busy) return;
    _busy = true;
    try {
      if (await isEnabled()) return;
      if (Pref.musicNotifAsked) {
        if (!_hinted) {
          _hinted = true;
          SmartDialog.showToast(
              '未授予通知权限，通知栏/锁屏播放控制可能不显示（系统设置-通知中开启）');
        }
        return;
      }
      await _ch.invokeMethod('request');
      Pref.musicNotifAsked = true;
    } catch (_) {
      // 静默：桌面无通道 / toast 无 overlay，均不打扰
    } finally {
      _busy = false;
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _busy = false;
    _hinted = false;
  }
}
