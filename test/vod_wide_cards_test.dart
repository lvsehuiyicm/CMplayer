import 'package:ds_player/common/widgets/vod_grid.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('横图卡片自动判定（2.2.43）', () {
    test('空样本判竖图（图全挂/无图不乱切）', () {
      expect(isLandscapeAspectList(const []), isFalse);
    });

    test('竖海报样本判竖图', () {
      expect(isLandscapeAspectList(const [0.72, 0.72, 0.75]), isFalse);
    });

    test('横图样本判横图（16:9 与 4:3）', () {
      expect(isLandscapeAspectList(const [1.78, 1.78, 1.78]), isTrue);
      expect(isLandscapeAspectList(const [1.33, 1.33]), isTrue);
    });

    test('中位数抗离群：多数竖图混一张横图仍判竖图', () {
      expect(isLandscapeAspectList(const [0.72, 1.78, 0.72, 0.72]), isFalse);
    });

    test('中位数抗离群：多数横图混一张竖图仍判横图', () {
      expect(isLandscapeAspectList(const [1.78, 0.72, 1.78, 1.78]), isTrue);
    });

    test('阈值边界：恰 1.15 不判横图，略高判横图', () {
      expect(isLandscapeAspectList(const [1.15]), isFalse);
      expect(isLandscapeAspectList(const [1.16]), isTrue);
    });

    test('偶数样本取中间两数均值', () {
      // 中位 = (0.72+1.78)/2 = 1.25 > 1.15 → 横图
      expect(isLandscapeAspectList(const [0.72, 1.78]), isTrue);
      // 中位 = (0.72+0.9)/2 = 0.81 → 竖图
      expect(isLandscapeAspectList(const [0.72, 0.9]), isFalse);
    });

    test('指纹：翻页追加不改变，切分类必变', () {
      T4Vod v(String id, String pic) =>
          T4Vod(vodId: id, vodName: id, vodPic: pic);
      final base = [v('a', 'p1'), v('b', 'p2'), v('c', 'p3')];
      final appended = [...base, v('d', 'p4'), v('e', 'p5')];
      final otherTab = [v('x', 'p9'), v('b', 'p2'), v('c', 'p3')];
      expect(
        wideCardListFingerprint(appended),
        wideCardListFingerprint(base),
      );
      expect(
        wideCardListFingerprint(otherTab),
        isNot(wideCardListFingerprint(base)),
      );
    });

    test('指纹：空列表与短列表稳定', () {
      expect(wideCardListFingerprint(const []), '');
      final one = [T4Vod(vodId: 'a', vodName: 'a', vodPic: 'p')];
      expect(wideCardListFingerprint(one), 'a|p');
    });
  });
}
