import 'dart:async' show Timer;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/detail_cache.dart';
import 'package:ds_player/services/site/engine_prewarmer.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/t4_client.dart';

/// 首页焦点海报详情预取（2.1.4，MarcoMovie SourceController.prefetchDetail
/// 同款思路）：焦点在某海报上停留 400ms 后，后台拉一次该片详情进
/// DetailCache（内存+磁盘）；点海报时详情页直接命中，不再调引擎。
/// 约束：一次只跑一个在途预取；只用已热好的引擎（py/qjs/jar 未预热不
/// 预取，CMS/Web/drpy3 无本层引擎可热、直接允许）；任何失败静默、不重试、
/// 不弹错；焦点移走（400ms 内换到别的海报）即取消待发。
abstract final class DetailPrefetcher {
  static const _settle = Duration(milliseconds: 400);

  static Timer? _timer;
  static T4Site? _pendingSite;
  static T4Vod? _pendingVod;
  static bool _inFlight = false;

  static void onFocusedPoster(T4Site site, T4Vod vod) {
    if (vod.vodId.isEmpty || vod.isAction || vod.isFolder || vod.isMsearch) {
      return;
    }
    // 已有缓存（内存命中）→ 不预取
    if (DetailCache.peekMemory(site.key, vod.vodId) != null) return;
    _pendingSite = site;
    _pendingVod = vod;
    _timer?.cancel();
    _timer = Timer(_settle, _fire);
  }

  static Future<void> _fire() async {
    _timer = null;
    final site = _pendingSite;
    final vod = _pendingVod;
    _pendingSite = null;
    _pendingVod = null;
    if (site == null || vod == null) return;
    // 语境已切走（换源后旧焦点残留）：不预取旧源
    if (SiteController.to.homeSite?.key != site.key) return;
    if (_inFlight) return; // 一次一个；下次焦点变化再触发
    if (!SiteEnginePrewarmer.isWarmed(site)) return;
    // 二次查缓存（400ms 内详情页可能已拉过）
    if (DetailCache.peekMemory(site.key, vod.vodId) != null) return;
    _inFlight = true;
    try {
      final detail = await T4Client(site).detail(vod.vodId);
      if (detail != null) {
        await DetailCache.put(site.key, vod.vodId, detail);
      }
    } catch (_) {
      // 静默：预取失败不影响任何界面
    } finally {
      _inFlight = false;
    }
  }
}
