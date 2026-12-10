import 'package:ds_player/models/t4/t4.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('蜘蛛卡片样式标记（2.2.45）', () {
    test('style 对象解析：rect 横卡判 land', () {
      final s = T4CardStyle.fromStyleJson({'type': 'rect', 'ratio': 1.78});
      expect(s, isNotNull);
      expect(s!.isLand, isTrue);
      expect(s.ratio, 1.78);
    });

    test('style 对象解析：ratio 字符串与缺省', () {
      final s1 = T4CardStyle.fromStyleJson({'type': 'rect', 'ratio': '1.33'});
      expect(s1!.isLand, isTrue);
      // rect 缺 ratio 回落 0.75（竖卡），不判 land
      final s2 = T4CardStyle.fromStyleJson({'type': 'rect'});
      expect(s2!.ratio, 0.75);
      expect(s2.isLand, isFalse);
    });

    test('style 对象解析：非 Map/无 type 回 null', () {
      expect(T4CardStyle.fromStyleJson(null), isNull);
      expect(T4CardStyle.fromStyleJson('rect'), isNull);
      expect(T4CardStyle.fromStyleJson({'ratio': 1.78}), isNull);
    });

    test('oval/list 不判 land，ratio 钳上限 4', () {
      expect(
        T4CardStyle.fromStyleJson({'type': 'oval', 'ratio': 1.0})!.isLand,
        isFalse,
      );
      expect(
        T4CardStyle.fromStyleJson({'type': 'list', 'ratio': 2.0})!.isLand,
        isFalse,
      );
      expect(
        T4CardStyle.fromStyleJson({'type': 'rect', 'ratio': 9})!.ratio,
        4,
      );
    });

    test('ratio=1.0 的 rect 不算横卡（方形不误判）', () {
      expect(
        T4CardStyle.fromStyleJson({'type': 'rect', 'ratio': 1.0})!.isLand,
        isFalse,
      );
    });

    test('分类 land 标记：land=1 → rect 默认 1.33', () {
      final s = T4CardStyle.fromClassJson({'land': 1});
      expect(s!.isLand, isTrue);
      expect(s.ratio, 1.33);
      // 字符串 "1" 同样认
      expect(T4CardStyle.fromClassJson({'land': '1'})!.isLand, isTrue);
      // land 带 ratio 用声明值
      expect(
        T4CardStyle.fromClassJson({'land': 1, 'ratio': 1.78})!.ratio,
        1.78,
      );
    });

    test('分类 circle 标记：oval 不判 land；无标记回 null', () {
      final s = T4CardStyle.fromClassJson({'circle': 1});
      expect(s!.type, 'oval');
      expect(s.isLand, isFalse);
      expect(T4CardStyle.fromClassJson({'type_id': '1'}), isNull);
    });

    test('生效顺序：结果级 > 首条 vod 级 > 分类级', () {
      const page = T4CardStyle('rect', 1.78);
      const vod = T4CardStyle('rect', 1.33);
      const cat = T4CardStyle('oval', 1.0);
      expect(
        T4CardStyle.effective(page: page, firstVod: vod, category: cat),
        page,
      );
      expect(T4CardStyle.effective(firstVod: vod, category: cat), vod);
      expect(T4CardStyle.effective(category: cat), cat);
      expect(T4CardStyle.effective(), isNull);
    });

    test('T4Category.fromJson 带 land 标记', () {
      final c = T4Category.fromJson({
        'type_id': 'login',
        'type_name': '网盘配置',
        'land': 1,
      });
      expect(c.style, isNotNull);
      expect(c.style!.isLand, isTrue);
      final plain = T4Category.fromJson({'type_id': '1', 'type_name': '电影'});
      expect(plain.style, isNull);
    });

    test('T4Vod.fromJson 带 style，toJson 往返不丢', () {
      final v = T4Vod.fromJson({
        'vod_id': 'login',
        'vod_name': '网盘登录',
        'style': {'type': 'rect', 'ratio': 1.33},
      });
      expect(v.style!.isLand, isTrue);
      final back = T4Vod.fromJson(v.toJson());
      expect(back.style!.isLand, isTrue);
      expect(back.style!.ratio, 1.33);
      // 没声明的 vod 不写 style 键
      final plain = T4Vod.fromJson({'vod_id': '1', 'vod_name': '片'});
      expect(plain.style, isNull);
      expect(plain.toJson().containsKey('style'), isFalse);
    });
  });
}
