import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

void main() {
  setUpAll(initTestEnv);

  setUp(resetAllBoxes);

  group('Pref.danmakuApiList（弹幕接口列表）', () {
    test('用户亲手加的旧本机地址保留（不被当迁移残留滤掉）', () {
      const legacy = 'http://127.0.0.1:9321/87654321';
      Pref.saveDanmakuApis([
        {
          'name': '默认弹幕接口',
          'url': 'https://chipper-belekoy-1ca22a.netlify.app',
        },
        {'name': '本地', 'url': legacy},
      ], legacy);
      final list = Pref.danmakuApiList;
      expect(list.map((e) => e['url']), contains(legacy));
      expect(Pref.danmakuApiBase, legacy);
    });

    test('空地址条目仍跳过', () {
      Pref.saveDanmakuApis([
        {'name': '', 'url': ''},
        {
          'name': '默认弹幕接口',
          'url': 'https://chipper-belekoy-1ca22a.netlify.app',
        },
      ], 'https://chipper-belekoy-1ca22a.netlify.app');
      expect(Pref.danmakuApiList.length, 1);
    });

    test('列表空时播种默认接口（旧单值迁移走新默认）', () {
      expect(Pref.danmakuApiList.length, 1);
      expect(Pref.danmakuApiList.first['url'],
          'https://chipper-belekoy-1ca22a.netlify.app');
    });
  });
}
