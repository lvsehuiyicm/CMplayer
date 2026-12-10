import 'package:ds_player/models/t4/t4.dart';
import 'package:flutter_test/flutter_test.dart';

/// 2.2.47：vod 的 `action` 键解析与动作路由口径。
///
/// 依据：2.2.46 原始 JSON 实锤——嗷呜配置中心卡片带
/// `"action":"login"`（无 vod_tag），FongMi Vod.isAction =
/// action 非空；CMplayer 此前只认 vod_tag=='action'，点卡误走
/// detailContent，蜘蛛回空并 finish 宿主 Activity（调用栈实锤）。
void main() {
  group('action 键解析', () {
    test('嗷呜形态：action + vod_id 同名', () {
      final vod = T4Vod.fromJson({
        'vod_name': '网盘登录',
        'vod_pic': 'https://example.com/a.png',
        'vod_remarks': '',
        'action': 'login',
        'style': {'type': 'rect', 'ratio': 1.433},
        'vod_id': 'login',
      });
      expect(vod.action, 'login');
      expect(vod.isAction, isTrue);
      expect(vod.actionName, 'login');
    });

    test('无 action 键：普通条目', () {
      final vod = T4Vod.fromJson({'vod_id': '123', 'vod_name': '片'});
      expect(vod.action, '');
      expect(vod.isAction, isFalse);
      expect(vod.actionName, '123');
    });

    test('action 空串不算动作', () {
      final vod = T4Vod.fromJson({'vod_id': '1', 'action': ''});
      expect(vod.isAction, isFalse);
    });

    test('旧形态 vod_tag==action 仍算动作', () {
      final vod = T4Vod.fromJson({'vod_id': 'foo', 'vod_tag': 'action'});
      expect(vod.isAction, isTrue);
      expect(vod.actionName, 'foo');
    });

    test('action 与 vod_id 不同时动作串取 action', () {
      final vod = T4Vod.fromJson({'vod_id': 'x1', 'action': 'doThing'});
      expect(vod.actionName, 'doThing');
    });
  });

  group('序列化往返', () {
    test('toJson 带 action，fromJson 读回', () {
      final vod = T4Vod(vodId: 'login', vodName: '网盘登录', action: 'login');
      final back = T4Vod.fromJson(vod.toJson());
      expect(back.action, 'login');
      expect(back.isAction, isTrue);
    });

    test('action 为空时 toJson 不写 action 键', () {
      final vod = T4Vod(vodId: '1', vodName: '片');
      expect(vod.toJson().containsKey('action'), isFalse);
    });

    test('copyWith 保留 action', () {
      final vod = T4Vod(vodId: 'login', vodName: 'x', action: 'login');
      expect(vod.copyWith(vodPic: 'p').action, 'login');
    });
  });
}
