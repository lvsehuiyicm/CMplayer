import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/shared/site_actions_sheet.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter_test/flutter_test.dart';

/// 换源长按菜单纯函数检查（tvboxType 映射 + tvboxSiteMap 输出口径，
/// 2026-10-11）：全部源类型（t0/t1/t4/type3 家族 py·js·dr3·web）覆盖。
void main() {
  T4Site site({
    String sourceType = 't4',
    String api = 'https://x/api',
    String ext = '',
    bool mergeList = false,
    String icon = '',
  }) =>
      T4Site(
        key: 'k',
        name: '测试源',
        api: api,
        ext: ext,
        mergeList: mergeList,
        icon: icon,
        sourceType: sourceType,
      );

  group('T4Site.tvboxType（sourceType → TVBox type 数字）', () {
    test('t0/t1/t4 三大类', () {
      expect(site(sourceType: 'cms0').tvboxType, 0);
      expect(site(sourceType: 'cms1').tvboxType, 1);
      expect(site(sourceType: 't4').tvboxType, 4);
    });

    test('type=3 家族（py/js/drpy3/web）全部归 3', () {
      for (final st in [
        'py-online', 'py-local',
        'qjs-online', 'qjs-local',
        'drpy3-online', 'drpy3-local',
        'web',
      ]) {
        expect(site(sourceType: st).tvboxType, 3, reason: st);
      }
    });
  });

  group('tvboxSiteMap（TVBox 条目 JSON 输出口径）', () {
    test('基础字段序与类型（t4 全量）', () {
      final m = tvboxSiteMap(site(ext: '{"a":1}', mergeList: true, icon: 'i.png'));
      expect(m.keys.toList(), [
        'key', 'name', 'type', 'api', 'ext',
        'searchable', 'quickSearch', 'filterable', 'mergeList', 'icon',
      ]);
      expect(m['type'], 4);
      expect(m['mergeList'], 1); // TVBox 惯例 0/1
      expect(m['ext'], '{"a":1}'); // ext 原样透传（串形态合法）
    });

    test('空值字段不输出（cms 源无 ext/icon/mergeList）', () {
      final m = tvboxSiteMap(site(sourceType: 'cms1'));
      expect(m.containsKey('ext'), isFalse);
      expect(m.containsKey('icon'), isFalse);
      expect(m.containsKey('mergeList'), isFalse);
      expect(m['type'], 1);
    });

    test('web 源（本地 html 路径 api）', () {
      final m = tvboxSiteMap(site(
          sourceType: 'web', api: '/sdcard/cmplayer pro/spider/html/bilibili.html'));
      expect(m['type'], 3);
      expect(m['api'], contains('spider/html'));
    });

    test('py-local（api 空串原样输出）', () {
      final m = tvboxSiteMap(site(sourceType: 'py-local', api: ''));
      expect(m['api'], '');
      expect(m['type'], 3);
    });

    test('输出为合法标准 JSON（encodePretty 可序列化）', () {
      final json = JsonUtils.encodePretty(tvboxSiteMap(site()));
      expect(JsonUtils.parseStrict(json), isNotNull);
    });
  });
}
