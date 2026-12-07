import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/source_check/check_grouping.dart';
import 'package:ds_player/services/site/site_checker.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:flutter_test/flutter_test.dart';

T4Site _site(String key, [String? name]) =>
    T4Site(key: key, name: name ?? key, api: 'https://x/$key');

void main() {
  group('checkGroupOf（接口分组归属）', () {
    test('文件夹源 → 文件夹组，名取文件夹名', () {
      final g = checkGroupOf(
        folder: '/storage/emulated/0/影视py',
        profile: null,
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
      final g = checkGroupOf(folder: null, profile: p);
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
      final g = checkGroupOf(folder: null, profile: p);
      expect(g.key, 'profile:def67890');
      expect(g.name, '本地包');
      expect(g.cat, '本地包');
    });

    test('文件夹优先于所属接口', () {
      final p = SourceProfile(
        id: 'abc12345',
        name: '撒旦',
        url: 'https://example.com/x.json',
      );
      final g = checkGroupOf(folder: '/sdcard/影视py', profile: p);
      expect(g.key, startsWith('folder:'));
      expect(g.name, '影视py');
      expect(g.cat, '文件夹');
    });

    test('无文件夹无所属接口 → 单源组', () {
      final g = checkGroupOf(folder: null, profile: null);
      expect(g.key, 'single');
      expect(g.name, '单源接口');
      expect(g.cat, isEmpty);
    });

    test('所属接口不同 → 各归各的组（2.2.13：不再用当前激活接口）', () {
      final p1 = SourceProfile(
        id: 'p1',
        name: '撒旦',
        url: 'https://a/x.json',
      );
      final p2 = SourceProfile(
        id: 'p2',
        name: '群内',
        url: 'https://b/x.json',
      );
      expect(checkGroupOf(folder: null, profile: p1).key, 'profile:p1');
      expect(checkGroupOf(folder: null, profile: p2).key, 'profile:p2');
    });
  });

  group('checkGroupCountLabel（组计数分段）', () {
    test('有失效 → 失效数段（dead）', () {
      final l =
          checkGroupCountLabel(total: 216, dead: 12, partial: 3, tested: 216);
      expect(l.head, '216 源 · ');
      expect(l.tail, '12 失效');
      expect(l.tailKind, 'dead');
    });

    test('无失效有部分 → 部分段（partial）', () {
      final l =
          checkGroupCountLabel(total: 12, dead: 0, partial: 2, tested: 12);
      expect(l.head, '12 源 · ');
      expect(l.tail, '2 部分');
      expect(l.tailKind, 'partial');
    });

    test('全正常 → 全部正常（ok）', () {
      final l =
          checkGroupCountLabel(total: 76, dead: 0, partial: 0, tested: 76);
      expect(l.head, '76 源 · ');
      expect(l.tail, '全部正常');
      expect(l.tailKind, 'ok');
    });

    test('一个都没测过 → 未检测（pending，2.2.15）', () {
      final l =
          checkGroupCountLabel(total: 207, dead: 0, partial: 0, tested: 0);
      expect(l.head, '207 源 · ');
      expect(l.tail, '未检测');
      expect(l.tailKind, 'pending');
    });

    test('测过一部分且全正常 → 全部正常（ok）', () {
      final l =
          checkGroupCountLabel(total: 207, dead: 0, partial: 0, tested: 15);
      expect(l.head, '207 源 · ');
      expect(l.tail, '全部正常');
      expect(l.tailKind, 'ok');
    });
  });

  group('assembleAllCheckSites（全量待测源拼装，2.2.13）', () {
    test('顺序：接口顺序 + 手动源在后；profileByKey 只记接口源', () {
      final p1 = SourceProfile(
        id: 'p1',
        name: '撒旦',
        url: 'https://a/x.json',
      );
      final p2 = SourceProfile(
        id: 'p2',
        name: '本地包',
        url: 'file:///sdcard/x.json',
      );
      final r = assembleAllCheckSites(
        profiles: [p1, p2],
        profileSitesOf: (id) =>
            id == 'p1' ? [_site('a1'), _site('a2')] : [_site('b1')],
        manualSites: [_site('local_py_m1'), _site('manual_m2')],
      );
      expect(
        r.sites.map((s) => s.key).toList(),
        ['a1', 'a2', 'b1', 'local_py_m1', 'manual_m2'],
      );
      expect(r.profileByKey['a1'], p1);
      expect(r.profileByKey['b1'], p2);
      expect(r.profileByKey.containsKey('local_py_m1'), isFalse);
      expect(r.byKey['a2']?.key, 'a2');
    });

    test('同 key 去重：先出现者胜（接口优先于手动源）', () {
      final p1 = SourceProfile(
        id: 'p1',
        name: '撒旦',
        url: 'https://a/x.json',
      );
      final r = assembleAllCheckSites(
        profiles: [p1],
        profileSitesOf: (_) => [_site('dup')],
        manualSites: [_site('dup', '手动同名')],
      );
      expect(r.sites.length, 1);
      expect(r.sites.single.name, 'dup');
      expect(r.profileByKey['dup'], p1);
    });

    test('同一源在两个接口里 → 只留第一个接口的', () {
      final p1 = SourceProfile(
        id: 'p1',
        name: '撒旦',
        url: 'https://a/x.json',
      );
      final p2 = SourceProfile(
        id: 'p2',
        name: '群内',
        url: 'https://b/x.json',
      );
      final r = assembleAllCheckSites(
        profiles: [p1, p2],
        profileSitesOf: (_) => [_site('shared')],
        manualSites: const <T4Site>[],
      );
      expect(r.sites.length, 1);
      expect(r.profileByKey['shared'], p1);
    });

    test('空输入 → 空', () {
      final r = assembleAllCheckSites(
        profiles: const [],
        profileSitesOf: (_) => <T4Site>[],
        manualSites: const <T4Site>[],
      );
      expect(r.sites, isEmpty);
      expect(r.byKey, isEmpty);
      expect(r.profileByKey, isEmpty);
    });
  });

  group('assembleIdleCheckRows（闲时列表合成，2.2.14）', () {
    SiteCheckResult makeResult(String key, [String verdict = 'healthy']) =>
        SiteCheckResult(
          siteKey: key,
          siteName: key,
          siteType: 'py',
          verdict: verdict,
          okSteps: 4,
          totalSteps: 4,
          costMs: 100,
          steps: const [],
          checkedAt: 1,
        );

    test('没测过的源 → pending 行（未检测），名字/类型照抄', () {
      final rows = assembleIdleCheckRows(
        sites: [_site('a1', '源一'), _site('a2', '源二')],
        resultsByKey: const {},
        siteTypeOf: (_) => 'py',
      );
      expect(rows.length, 2);
      expect(rows[0].siteKey, 'a1');
      expect(rows[0].siteName, '源一');
      expect(rows[0].siteType, 'py');
      expect(rows[0].verdict, SiteVerdict.pending);
      expect(rows[0].okSteps, 0);
      expect(rows[0].totalSteps, 0);
      expect(rows[1].siteKey, 'a2');
    });

    test('有结果的源 → 原样保留上次结果，不补 pending', () {
      final old = makeResult('a1');
      final rows = assembleIdleCheckRows(
        sites: [_site('a1'), _site('a2')],
        resultsByKey: {'a1': old},
        siteTypeOf: (_) => 'py',
      );
      expect(rows.length, 2);
      expect(identical(rows[0], old), isTrue);
      expect(rows[0].verdict, SiteVerdict.healthy);
      expect(rows[1].verdict, SiteVerdict.pending);
    });

    test('顺序 = 待测源顺序；结果表里多余的 key 忽略', () {
      final rows = assembleIdleCheckRows(
        sites: [_site('b'), _site('a')],
        resultsByKey: {'a': makeResult('a'), 'ghost': makeResult('ghost')},
        siteTypeOf: (_) => 'qjs',
      );
      expect(rows.map((r) => r.siteKey).toList(), ['b', 'a']);
      expect(rows[0].verdict, SiteVerdict.pending);
      expect(rows[1].verdict, SiteVerdict.healthy);
    });

    test('空输入 → 空', () {
      final rows = assembleIdleCheckRows(
        sites: const [],
        resultsByKey: const {},
        siteTypeOf: (_) => 'py',
      );
      expect(rows, isEmpty);
    });
  });
}
