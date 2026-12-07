import 'package:ds_player/pages/source_check/check_grouping.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('checkGroupOf（接口分组归属）', () {
    test('文件夹源 → 文件夹组，名取文件夹名', () {
      final g = checkGroupOf(
        folder: '/storage/emulated/0/影视py',
        activeProfile: null,
      );
      expect(g.key, 'folder:/storage/emulated/0/影视py');
      expect(g.name, '影视py');
      expect(g.cat, '文件夹');
    });

    test('文件夹路径尾斜杠 / 无斜杠 → 名仍取最后一段', () {
      expect(folderDisplayName('/a/b/影视py/'), '影视py');
      expect(folderDisplayName('影视py'), '影视py');
    });

    test('在线接口 → 在线组', () {
      final p = SourceProfile(
        id: 'abc12345',
        name: '撒旦',
        url: 'https://example.com/x.json',
      );
      final g = checkGroupOf(folder: null, activeProfile: p);
      expect(g.key, 'profile:abc12345');
      expect(g.name, '撒旦');
      expect(g.cat, '在线');
    });

    test('本地包接口（file://）→ 本地包组', () {
      final p = SourceProfile(
        id: 'def67890',
        name: '本地包',
        url: 'file:///sdcard/x.json',
      );
      final g = checkGroupOf(folder: null, activeProfile: p);
      expect(g.key, 'profile:def67890');
      expect(g.name, '本地包');
      expect(g.cat, '本地包');
    });

    test('文件夹优先于激活接口', () {
      final p = SourceProfile(
        id: 'abc12345',
        name: '撒旦',
        url: 'https://example.com/x.json',
      );
      final g = checkGroupOf(folder: '/sdcard/影视py', activeProfile: p);
      expect(g.key, startsWith('folder:'));
      expect(g.name, '影视py');
      expect(g.cat, '文件夹');
    });

    test('无文件夹无激活接口 → 单源组', () {
      final g = checkGroupOf(folder: null, activeProfile: null);
      expect(g.key, 'single');
      expect(g.name, '单源接口');
      expect(g.cat, isEmpty);
    });
  });

  group('checkGroupCountLabel（组计数分段）', () {
    test('有失效 → 失效数段（dead）', () {
      final l = checkGroupCountLabel(total: 216, dead: 12, partial: 3);
      expect(l.head, '216 源 · ');
      expect(l.tail, '12 失效');
      expect(l.tailKind, 'dead');
    });

    test('无失效有部分 → 部分段（partial）', () {
      final l = checkGroupCountLabel(total: 12, dead: 0, partial: 2);
      expect(l.head, '12 源 · ');
      expect(l.tail, '2 部分');
      expect(l.tailKind, 'partial');
    });

    test('全正常 → 全部正常（ok）', () {
      final l = checkGroupCountLabel(total: 76, dead: 0, partial: 0);
      expect(l.head, '76 源 · ');
      expect(l.tail, '全部正常');
      expect(l.tailKind, 'ok');
    });
  });
}
