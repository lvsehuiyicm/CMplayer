import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/home/home_controller.dart';
import 'package:flutter_test/flutter_test.dart';

/// 焦点预取跨源配对守卫（2.2.44）：换源后新列表落地前，屏上残留
/// 旧源卡片的焦点事件仍会到达。homeVodBelongsToList 按对象身份判
/// 归属——只有当前列表内的卡才预取，避免拿新源蜘蛛调旧卡 id
/// （2026-12-10 07:50 实锤：配置中心 login 卡被豆瓣蜘蛛调了
/// detailContent("login")）。
void main() {
  group('homeVodBelongsToList（预取跨源守卫）', () {
    final loginCard = T4Vod(vodId: 'login', vodName: '网盘登录');
    final movie = T4Vod(vodId: 'm1', vodName: '电影甲');
    final list = [movie];

    test('列表内的同一对象 → 属于', () {
      expect(homeVodBelongsToList(movie, list), isTrue);
    });

    test('换源残留的旧卡（不在新列表）→ 不属于，不预取', () {
      expect(homeVodBelongsToList(loginCard, list), isFalse);
    });

    test('同 id 的不同对象 → 不属于（按身份不按 id）', () {
      final sameIdOtherSite = T4Vod(vodId: 'm1', vodName: '电影甲');
      expect(homeVodBelongsToList(sameIdOtherSite, list), isFalse);
    });

    test('空列表 → 不属于', () {
      expect(homeVodBelongsToList(movie, const []), isFalse);
    });
  });
}
