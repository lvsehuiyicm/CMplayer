import 'dart:io' show Directory;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart' show getTemporaryDirectory;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/detail_cache.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/storage_pref.dart';

/// 启动崩溃守卫（2.1.4，MarcoMovie 机制 5「崩溃后自动跳过问题源」同款思路）
///
/// 原理：首页第 1 页推荐开始拉取时记一个「正在加载源 X」标记（Pref），拉取
/// 结束（成功或失败）即清除；进程若死在拉取中途（崩溃/被系统杀掉），标记
/// 残留，下次启动检测到就把该源从首页源/当前源上摘掉，再进首页。只摘选，
/// 不删源、不禁用——用户随时可以手动再选回来。
/// 2.1.19：摘选只限本次启动（bootSkippedHomeKey 记在内存里），存的首页
/// 源键不再删掉——误报（系统在拉取中途杀进程）不再永久失忆，下次启动
/// 恢复原首页源。正常退出时 AppShutdown 会清掉残留标记，不留误报。
/// 连续两次启动都撞上残留标记，额外清掉首页磁盘快照与详情磁盘缓存（临时
/// 缓存，删了只会多一次拉取，不丢数据）。
///
/// 与 2.1.1 首页空态自愈（HomeController._maybeHealPrecheckEmpty）是两条
/// 线：自愈救的是「源没就绪、首页先画了空态」；守卫救的是「源本身让进程
/// 死在加载里」。守卫摘源后，自愈的 precheck 逻辑照常接管后续恢复。
/// 误报代价（系统在拉取中途杀进程）：下次启动该源被摘掉一次，用户手动
/// 再选回来即可，已接受。
abstract final class BootGuard {
  /// 连续崩溃达到几次才清临时缓存。
  static const _clearCacheAfter = 2;

  /// main() 在 runApp 后第一帧回调里读：非空即本次启动处理过残留标记，
  /// 首页弹一句短 toast（见 main.dart _bootstrap）。
  static String? startupNotice;

  /// 启动时调用（SiteController 已注册后，main.dart _bootstrap 内）。
  /// 发现上次启动残留的在途标记即摘掉该源；返回 true 表示处理过残留。
  static Future<bool> checkStartup() async {
    final key = Pref.bootGuardSiteKey;
    if (key == null || key.isEmpty) {
      // 干净启动：连续崩溃计数清零。
      if (Pref.bootGuardCrashes != 0) Pref.bootGuardCrashes = 0;
      return false;
    }
    // 先清标记：本次启动若再死在拉取里，markLoading 会重新记一条新的。
    Pref.bootGuardSiteKey = null;
    final crashes = Pref.bootGuardCrashes + 1;
    Pref.bootGuardCrashes = crashes;
    debugPrint('[BootGuard] 上次启动死在源 $key 的加载中（连续 $crashes 次）');

    final sc = SiteController.to;
    // 本次启动跳过该源（2.1.19）：只记在内存里（bootSkippedHomeKey），
    // 存的首页源键不动——下次启动恢复原首页源；旧实现 setHomeSiteKey(null)
    // 是永久删除，误报一次就永远回不去
    if (sc.homeSiteKey.value == key) sc.bootSkippedHomeKey = key;
    if (sc.current.value?.key == key) {
      T4Site? next;
      for (final s in sc.activeSites) {
        if (s.key != key) {
          next = s;
          break;
        }
      }
      sc.setCurrent(next);
    }
    if (crashes >= _clearCacheAfter) {
      await clearTempCaches();
      startupNotice = '上次启动异常，已跳过问题源并清理了临时缓存';
    }
    return true;
  }

  /// 首页第 1 页推荐开始拉取时调用：记下正在加载的源 key。
  static void markLoading(T4Site site) {
    Pref.bootGuardSiteKey = site.key;
  }

  /// 首页第 1 页推荐拉取结束时调用（成功或失败都清；只清自己记的那条，
  /// 换源后的新拉取已覆盖标记时不误删）。
  static void clearMark(T4Site site) {
    if (Pref.bootGuardSiteKey == site.key) Pref.bootGuardSiteKey = null;
  }

  /// 清临时缓存：详情磁盘缓存 + 首页磁盘快照。只删临时文件，不碰源、
  /// 收藏、历史、设置。任何失败静默。
  static Future<void> clearTempCaches() async {
    try {
      await DetailCache.clearDisk();
    } catch (_) {
      // 静默：缓存清不掉不影响进首页。
    }
    try {
      // 首页磁盘快照目录名须与 HomeSiteFeed._diskDirName 一致（pages 层，
      // services 不能 import，此处按名删；改名需同步）。
      final tmp = await getTemporaryDirectory();
      final dir = Directory('${tmp.path}/home_snap_v1');
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {
      // 静默：同上。
    }
  }
}
