import 'package:flutter_test/flutter_test.dart';

import 'package:ds_player/services/jar_plugin/jar_spider_client.dart';

void main() {
  group('shouldPopDetailOnSpiderFinish（蜘蛛 finish 退详情页判定）', () {
    test('详情页收到蜘蛛 finish → 退回列表页', () {
      expect(shouldPopDetailOnSpiderFinish('/detail'), isTrue);
    });

    test('壳首页收到蜘蛛 finish → 不误退', () {
      expect(shouldPopDetailOnSpiderFinish('/'), isFalse);
    });

    test('其他页面收到蜘蛛 finish → 不误退', () {
      expect(shouldPopDetailOnSpiderFinish('/search'), isFalse);
      expect(shouldPopDetailOnSpiderFinish('/settings'), isFalse);
      expect(shouldPopDetailOnSpiderFinish('/action'), isFalse);
    });

    test('路由为空 → 不退', () {
      expect(shouldPopDetailOnSpiderFinish(null), isFalse);
      expect(shouldPopDetailOnSpiderFinish(''), isFalse);
    });
  });
}
