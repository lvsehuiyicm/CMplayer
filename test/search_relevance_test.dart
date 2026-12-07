// 聚合搜索相关度排序（2.2.16 排序 → 2.2.18 藏不沾边）。
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/search/search_relevance.dart';
import 'package:flutter_test/flutter_test.dart';

T4Vod _vod(String name) => T4Vod(vodId: name, vodName: name);
T4Site _site(String key) =>
    T4Site(key: key, name: key, api: 'x', sourceType: 'cms1');

void main() {
  group('searchRelevance（片名相关度档位）', () {
    test('完全一样 → 0 档', () {
      expect(searchRelevance('南京十五日', '南京十五日').tier, 0);
    });

    test('以搜索词开头 → 1 档', () {
      expect(searchRelevance('南京十五日完整版', '南京十五日').tier, 1);
    });

    test('包含搜索词 → 2 档', () {
      expect(searchRelevance('大话南京十五日', '南京十五日').tier, 2);
    });

    test('只沾几个字 → 3 档，沾字多的在前', () {
      final a = searchRelevance('十五', '南京十五日');
      final b = searchRelevance('日', '南京十五日');
      expect(a.tier, 3);
      expect(b.tier, 3);
      expect(a.shared, greaterThan(b.shared));
    });

    test('一个字都不沾 → 4 档', () {
      expect(searchRelevance('洪武', '南京十五日').tier, 4);
    });

    test('归一：空白与大小写不影响', () {
      expect(searchRelevance('南京 十五日', '南京十五日').tier, 0);
      expect(searchRelevance('Star Wars', 'star wars').tier, 0);
    });
  });

  group('sortSearchEntries（聚合排序）', () {
    test('完全一样的排最前，不沾边的排最后但还在', () {
      final entries = [
        MapEntry(_site('s1'), _vod('洪武')),
        MapEntry(_site('s2'), _vod('南京十五日')),
        MapEntry(_site('s3'), _vod('十五')),
        MapEntry(_site('s4'), _vod('南京十五日完整版')),
      ];
      final sorted = sortSearchEntries(entries, '南京十五日');
      expect(sorted.map((e) => e.value.vodName).toList(), [
        '南京十五日',
        '南京十五日完整版',
        '十五',
        '洪武',
      ]);
    });

    test('同档保持原顺序（源顺序）', () {
      final entries = [
        MapEntry(_site('s1'), _vod('洪武')),
        MapEntry(_site('s2'), _vod('八月')),
      ];
      final sorted = sortSearchEntries(entries, '南京十五日');
      expect(sorted.map((e) => e.value.vodName).toList(), ['洪武', '八月']);
    });
  });

  group('sortSearchEntries hideUnrelated（聚合藏不沾边，2.2.18）', () {
    test('4 档藏起，0–3 档留着，顺序不变', () {
      final entries = [
        MapEntry(_site('s1'), _vod('洪武')),
        MapEntry(_site('s2'), _vod('南京十五日')),
        MapEntry(_site('s3'), _vod('十五')),
        MapEntry(_site('s4'), _vod('南京十五日完整版')),
        MapEntry(_site('s5'), _vod('八月')),
      ];
      final sorted =
          sortSearchEntries(entries, '南京十五日', hideUnrelated: true);
      expect(sorted.map((e) => e.value.vodName).toList(), [
        '南京十五日',
        '南京十五日完整版',
        '十五',
      ]);
    });

    test('全都不沾边时表空', () {
      final entries = [
        MapEntry(_site('s1'), _vod('洪武')),
        MapEntry(_site('s2'), _vod('八月')),
      ];
      expect(
          sortSearchEntries(entries, '南京十五日', hideUnrelated: true),
          isEmpty);
    });
  });
}
