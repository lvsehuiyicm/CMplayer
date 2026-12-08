// ignore_for_file: cascade_invocations
import 'dart:convert' show base64Encode, utf8;
import 'dart:io' show File;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/site_backup.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

void main() {
  setUpAll(() async {
    await initTestEnv();
  });

  setUp(() async {
    // 用例间隔离（同进程共享一个 Hive box）；
    // siteBackup 是启动自动恢复源的数据源，一并清掉防止跨用例复活
    await GStorage.site.clear();
    await GStorage.setting.delete(SettingBoxKey.siteBackup);
    // L1 JSON 备份必须走 SiteBackup.discard()：它同时删文件 + 作废排队快照。
    // **手删文件不够**（2026-10-21 实锤）：save() 是 fire-and-forget 串行队列，
    // 上一用例触发的快照可能在 setUp 删文件之后才落盘，于是本用例 site box
    // 为空时经备份"复活"上一用例的 5 项配置 → 「删除 active profile」用例
    // 期望 p1 实际拿到 prof_a，且随执行顺序时红时绿（表现为 flaky）。
    SiteBackup.discard();
    await SiteBackup.flush();
    // 兜底：万一有历史遗留文件
    try {
      final f = File('$appSupportDirPath/site_backup.json');
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  });

  SiteController newController() {
    final c = SiteController();
    c.onInit();
    return c;
  }

  test('启用 profile：合成 sites = profile 站点 + 手动源保留', () async {
    final c = newController();
    c.profiles.add(SourceProfile(id: 'prof_a', name: '接口A', url: ''));
    GStorage.site.put('profileSites:prof_a', [
      T4Site(
        key: 'drpyS_A1',
        name: 'A1',
        api: 'http://a1.example',
        fromProfile: 'prof_a',
      ).toDbMap(),
      T4Site(
        key: 'drpyS_A2',
        name: 'A2',
        api: 'http://a2.example',
        fromProfile: 'prof_a',
      ).toDbMap(),
    ]);
    // 手动源（fromProfile null）
    c.addManualSite(name: '手动源', api: 'http://manual.example');

    await c.activateProfile('prof_a');

    expect(c.sites.map((s) => s.key), containsAll(['drpyS_A1', 'drpyS_A2']));
    expect(c.sites.any((s) => s.key.startsWith('manual_')), isTrue,
        reason: '手动源在切 profile 时保留');
    expect(c.current.value, isNotNull);
    // active 持久化
    expect(GStorage.site.get('activeProfileId'), 'prof_a');
  });

  test('不使用接口：激活哨兵后 sites 只剩手动/本地源，接口全部停用', () async {
    final c = newController();
    c.profiles.add(SourceProfile(id: 'prof_a', name: '接口A', url: ''));
    GStorage.site.put('profileSites:prof_a', [
      T4Site(
        key: 'drpyS_A1',
        name: 'A1',
        api: 'http://a1.example',
        fromProfile: 'prof_a',
      ).toDbMap(),
    ]);
    c.addManualSite(name: '手动源', api: 'http://manual.example');
    await c.activateProfile('prof_a');
    expect(c.sites.map((s) => s.key), contains('drpyS_A1'));

    await c.activateProfile(SiteController.noneProfileId);

    expect(c.isNoProfileMode, isTrue);
    expect(c.activeProfile, isNull);
    expect(c.sites.any((s) => s.key == 'drpyS_A1'), isFalse,
        reason: '接口源整体移除');
    expect(c.sites.any((s) => s.key.startsWith('manual_')), isTrue,
        reason: '手动/本地源保留');
    expect(c.sites, isNotEmpty, reason: 'current 回退仍有源可用');
    expect(c.profiles.every((p) => !p.enabled), isTrue);
    expect(GStorage.site.get('activeProfileId'), SiteController.noneProfileId);
  });

  test('不使用接口：哨兵重启恢复，不自动回落到第一个接口', () async {
    var c = newController();
    c.profiles.add(SourceProfile(id: 'prof_a', name: '接口A', url: ''));
    await c.activateProfile('prof_a');
    await c.activateProfile(SiteController.noneProfileId);

    c = newController(); // 模拟重启
    expect(c.activeProfileId.value, SiteController.noneProfileId);
    expect(c.isNoProfileMode, isTrue);
    expect(c.activeProfile, isNull);
  });

  test('切换 profile：带 fromProfile 的源整体替换', () async {
    final c = newController();
    c.profiles.add(SourceProfile(id: 'prof_a', name: 'A', url: ''));
    c.profiles.add(SourceProfile(id: 'prof_b', name: 'B', url: ''));
    GStorage.site.put('profileSites:prof_a', [
      T4Site(
          key: 'drpyS_A1',
          name: 'A1',
          api: 'http://a1.example',
          fromProfile: 'prof_a')
          .toDbMap(),
    ]);
    GStorage.site.put('profileSites:prof_b', [
      T4Site(
          key: 'drpyS_B1',
          name: 'B1',
          api: 'http://b1.example',
          fromProfile: 'prof_b')
          .toDbMap(),
    ]);
    c.addManualSite(name: '手动源', api: 'http://manual.example');

    await c.activateProfile('prof_a');
    expect(c.sites.map((s) => s.key), contains('drpyS_A1'));
    expect(c.sites.map((s) => s.key), isNot(contains('drpyS_B1')));

    await c.activateProfile('prof_b');
    expect(c.sites.map((s) => s.key), contains('drpyS_B1'));
    expect(c.sites.map((s) => s.key), isNot(contains('drpyS_A1')),
        reason: '旧 profile 源应被整体替换');
    expect(c.sites.any((s) => s.key.startsWith('manual_')), isTrue);
  });

  test('删除 active profile：切到列表第一个', () async {
    final c = newController();
    c.profiles.add(SourceProfile(id: 'p1', name: 'P1', url: ''));
    c.profiles.add(SourceProfile(id: 'p2', name: 'P2', url: ''));
    await c.activateProfile('p2');
    c.removeProfile('p2');
    expect(c.activeProfileId.value, 'p1');
    c.removeProfile('p1');
    expect(c.activeProfileId.value, '');
  });

  test('拖拽排序仅影响展示顺序并持久化', () {
    final c = newController();
    c.profiles.addAll([
      SourceProfile(id: 'x1', name: '1', url: ''),
      SourceProfile(id: 'x2', name: '2', url: ''),
      SourceProfile(id: 'x3', name: '3', url: ''),
    ]);
    c.reorderProfiles(0, 2);
    expect(c.profiles.map((p) => p.id).toList(), ['x2', 'x1', 'x3']);
    // 持久化后新实例恢复
    final reloaded = newController();
    expect(reloaded.profiles.map((p) => p.id).toList(), ['x2', 'x1', 'x3']);
  });

  test('isOnlineProfile：http/https 算在线，file:// 与空地址不算', () {
    expect(
      SiteController.isOnlineProfile(
        SourceProfile(id: 'a', name: 'A', url: 'http://x/config'),
      ),
      isTrue,
    );
    expect(
      SiteController.isOnlineProfile(
        SourceProfile(id: 'b', name: 'B', url: 'https://x/config'),
      ),
      isTrue,
    );
    expect(
      SiteController.isOnlineProfile(
        SourceProfile(id: 'c', name: 'C', url: 'file:///sdcard/x.json'),
      ),
      isFalse,
    );
    expect(
      SiteController.isOnlineProfile(
        SourceProfile(id: 'd', name: 'D', url: ''),
      ),
      isFalse,
    );
  });

  test('在线/本地两卡分区（2.2.2）：在线卡只含 http/https，本地卡只含 file:// 与空地址', () {
    final profiles = [
      SourceProfile(id: 'o1', name: '在线1', url: 'http://o1/config'),
      SourceProfile(id: 'l1', name: '本地1', url: 'file:///sdcard/l1.json'),
      SourceProfile(id: 'o2', name: '在线2', url: 'https://o2/config'),
      SourceProfile(id: 'l2', name: '本地2', url: 'file:///sdcard/l2.json'),
      SourceProfile(id: 'e1', name: '空地址', url: ''),
    ];
    final online =
        profiles.where(SiteController.isOnlineProfile).toList();
    final local =
        profiles.where((p) => !SiteController.isOnlineProfile(p)).toList();
    expect(online.map((p) => p.id).toList(), ['o1', 'o2']);
    expect(local.map((p) => p.id).toList(), ['l1', 'l2', 'e1']);
  });

  test('在线/本地子集排序：只动本子集相对顺序，另一子集位置不动并持久化', () {
    final c = newController();
    c.profiles.addAll([
      SourceProfile(id: 'o1', name: '在线1', url: 'http://o1/config'),
      SourceProfile(id: 'l1', name: '本地1', url: 'file:///sdcard/l1.json'),
      SourceProfile(id: 'o2', name: '在线2', url: 'https://o2/config'),
      SourceProfile(id: 'l2', name: '本地2', url: 'file:///sdcard/l2.json'),
      SourceProfile(id: 'o3', name: '在线3', url: 'http://o3/config'),
    ]);
    // 在线子集 [o1, o2, o3]，把 o1 拖到末尾（onReorderItem 预校正口径）
    c.reorderOnlineProfiles(0, 2);
    expect(
      c.profiles.map((p) => p.id).toList(),
      ['o2', 'l1', 'o3', 'l2', 'o1'],
    );
    // 本地子集 [l1, l2]，把 l2 上移到首位
    c.reorderLocalProfiles(1, 0);
    expect(
      c.profiles.map((p) => p.id).toList(),
      ['o2', 'l2', 'o3', 'l1', 'o1'],
    );
    // 持久化后新实例恢复
    final reloaded = newController();
    expect(
      reloaded.profiles.map((p) => p.id).toList(),
      ['o2', 'l2', 'o3', 'l1', 'o1'],
    );
  });

  test('文件夹排序（2.2.3）：拖动只改文件夹顺序并持久化', () {
    Pref.importedSourceFolders = [
      '/sdcard/影视py',
      '/sdcard/优质源',
      '/sdcard/测试源',
    ];
    final c = newController();
    expect(
      c.importedFolders.toList(),
      ['/sdcard/影视py', '/sdcard/优质源', '/sdcard/测试源'],
    );
    // 把第一个拖到末尾（onReorderItem 预校正口径）
    c.reorderFolders(0, 2);
    expect(
      c.importedFolders.toList(),
      ['/sdcard/优质源', '/sdcard/测试源', '/sdcard/影视py'],
    );
    expect(
      Pref.importedSourceFolders,
      ['/sdcard/优质源', '/sdcard/测试源', '/sdcard/影视py'],
    );
    // 持久化后新实例恢复
    final reloaded = newController();
    expect(
      reloaded.importedFolders.toList(),
      ['/sdcard/优质源', '/sdcard/测试源', '/sdcard/影视py'],
    );
  });

  test('文件夹删除切下一个（2.2.3）：删正在用的文件夹切到下一个，没有就回不使用接口', () async {
    Pref.importedSourceFolders = [
      '/sdcard/影视py',
      '/sdcard/优质源',
      '/sdcard/测试源',
    ];
    final c = newController();
    // 每文件夹一个 JS 源（qjs-local 直接认 api，不用真文件落盘）
    c.addSite(
      T4Site(
        key: 'local_js_a',
        name: 'a',
        api: '/sdcard/影视py/a.js',
        sourceType: 'qjs-local',
      ),
    );
    c.addSite(
      T4Site(
        key: 'local_js_b',
        name: 'b',
        api: '/sdcard/优质源/b.js',
        sourceType: 'qjs-local',
      ),
    );
    c.addSite(
      T4Site(
        key: 'local_js_c',
        name: 'c',
        api: '/sdcard/测试源/c.js',
        sourceType: 'qjs-local',
      ),
    );
    await c.activateFolder('/sdcard/优质源');
    expect(c.activeFolder.value, '/sdcard/优质源');
    expect(c.sites.map((s) => s.key).toList(), ['local_js_b']);
    // 删正在用的中间文件夹 → 切到下一个，源也从注册表拿掉
    c.removeFolder('/sdcard/优质源');
    expect(c.importedFolders.toList(), ['/sdcard/影视py', '/sdcard/测试源']);
    expect(c.activeFolder.value, '/sdcard/测试源');
    expect(c.manualSiteKeys.contains('local_js_b'), isFalse);
    expect(c.sites.map((s) => s.key).toList(), ['local_js_c']);
    // 删正在用的末尾文件夹 → 切到上一个
    c.removeFolder('/sdcard/测试源');
    expect(c.importedFolders.toList(), ['/sdcard/影视py']);
    expect(c.activeFolder.value, '/sdcard/影视py');
    // 删最后一个 → 回不使用接口
    c.removeFolder('/sdcard/影视py');
    expect(c.importedFolders.toList(), isEmpty);
    expect(c.activeFolder.value, isEmpty);
    expect(c.manualSiteKeys.contains('local_js_a'), isFalse);
  });

  test('单源排序（2.2.4）：拖动只改单源顺序并持久化', () {
    Pref.importedSourceFolders = [];
    Pref.singleSourceOrder = [];
    final c = newController();
    // 三个单源（qjs-local 直接认 api，不用真文件落盘；都不在导入文件夹里）
    c.addSite(
      T4Site(
        key: 'local_js_a',
        name: 'a(JS)',
        api: '/sdcard/other/a.js',
        sourceType: 'qjs-local',
      ),
    );
    c.addSite(
      T4Site(
        key: 'local_js_b',
        name: 'b(JS)',
        api: '/sdcard/other/b.js',
        sourceType: 'qjs-local',
      ),
    );
    c.addSite(
      T4Site(
        key: 'local_js_c',
        name: 'c(JS)',
        api: '/sdcard/other/c.js',
        sourceType: 'qjs-local',
      ),
    );
    expect(
      c.singleSources.map((s) => s.key).toList(),
      ['local_js_a', 'local_js_b', 'local_js_c'],
    );
    // 把第一个拖到末尾（onReorderItem 预校正口径）
    c.reorderSingleSources(0, 2);
    expect(
      c.singleSources.map((s) => s.key).toList(),
      ['local_js_b', 'local_js_c', 'local_js_a'],
    );
    expect(
      Pref.singleSourceOrder,
      ['local_js_b', 'local_js_c', 'local_js_a'],
    );
    // 持久化后新实例恢复（注册表从快照播种，顺序按存序）
    final reloaded = newController();
    expect(
      reloaded.singleSources.map((s) => s.key).toList(),
      ['local_js_b', 'local_js_c', 'local_js_a'],
    );
  });

  test('单源归属与删除（2.2.4）：文件夹里的源不进单源卡，删单源后列表即时刷新',
      () async {
    Pref.importedSourceFolders = ['/sdcard/影视py'];
    Pref.singleSourceOrder = [];
    final c = newController();
    // 文件夹里的源（qjs-local，api 在导入文件夹下）不进单源卡
    c.addSite(
      T4Site(
        key: 'local_js_in',
        name: 'in(JS)',
        api: '/sdcard/影视py/in.js',
        sourceType: 'qjs-local',
      ),
    );
    // 文件夹外的本地源进单源卡
    c.addSite(
      T4Site(
        key: 'local_js_out',
        name: 'out(JS)',
        api: '/sdcard/other/out.js',
        sourceType: 'qjs-local',
      ),
    );
    // 手动源进单源卡
    c.addManualSite(name: '手动源', api: 'http://manual.example');
    final keys = c.singleSources.map((s) => s.key).toList();
    expect(keys, contains('local_js_out'));
    expect(keys, isNot(contains('local_js_in')));
    expect(keys.length, 2);
    expect(keys.any((k) => k.startsWith('manual_')), isTrue);
    // 删一个单源 → 列表即时刷新
    await c.deleteListOnly(
      c.singleSources.firstWhere((s) => s.key == 'local_js_out'),
    );
    expect(
      c.singleSources.map((s) => s.key).toList(),
      isNot(contains('local_js_out')),
    );
  });

  test('单源激活（2.2.8）：点单源后首页源跟着切到该单源，不再停在旧首页源',
      () async {
    Pref.importedSourceFolders = [];
    Pref.singleSourceOrder = [];
    final c = newController();
    c.addSite(
      T4Site(
        key: 'local_js_a',
        name: 'a(JS)',
        api: '/sdcard/other/a.js',
        sourceType: 'qjs-local',
      ),
    );
    c.addSite(
      T4Site(
        key: 'local_js_b',
        name: 'b(JS)',
        api: '/sdcard/other/b.js',
        sourceType: 'qjs-local',
      ),
    );
    // 先把首页源定在 a（模拟用户之前选过 a 当首页源，记在本接口记忆里）
    c.setHomeSiteKey('local_js_a');
    expect(c.homeSite?.key, 'local_js_a');
    // 点单源 b（首页切换弹层单源组 / 单源卡点行同款入口）
    final b = c.singleSources.firstWhere((s) => s.key == 'local_js_b');
    await c.activateSingleSite(b);
    expect(c.current.value?.key, 'local_js_b');
    expect(
      c.homeSite?.key,
      'local_js_b',
      reason: '只设 current 不改 homeSiteKey 时，_rebuildSites 按本接口记忆'
          '把首页源恢复成旧源 a，首页仍读 a、打不开 b',
    );
    expect(c.homeSiteKey.value, 'local_js_b');
  });

  test('importConfigUrl 格式错误返回 null 且 profile 不炸', () async {
    final c = newController();
    // 无网络场景下 URL 请求失败 → null（profile 可保留）
    final p = await c.importConfigUrl('http://127.0.0.1:1/unreachable');
    expect(p, isNull);
  });

  test('SourceProfile 序列化往返', () {
    final p = SourceProfile(
      id: 'abcd1234',
      name: 'host',
      url: 'http://x/config?pwd=1',
      enabled: true,
      lastRefresh: 1725177600000,
    );
    final back = SourceProfile.fromMap(p.toMap());
    expect(back.id, p.id);
    expect(back.name, p.name);
    expect(back.url, p.url);
    expect(back.enabled, isTrue);
    expect(back.lastRefresh, p.lastRefresh);
  });

  test('T4Site fromProfile 字段持久化', () {
    final s = T4Site(
        key: 'k',
        name: 'n',
        api: 'http://a',
        fromProfile: 'prof_a');
    expect(s.toDbMap()['fromProfile'], 'prof_a');
    final s2 = T4Site.fromDbMap(s.toDbMap());
    // fromDbMap 走 fromJson：map 里的 fromProfile 透传
    expect(s2.toDbMap()['fromProfile'], 'prof_a');
    final manual = T4Site(key: 'm', name: 'm', api: 'http://b');
    expect(manual.toDbMap().containsKey('fromProfile'), isFalse);
  });

  test('configMapOf：dio 未解码的字符串响应（JSON5 / text/plain 标准 JSON）兜底', () {
    // dio 已解码的 Map 直通
    expect(SiteController.configMapOf({'sites': []}), isNotNull);
    // text/plain 的标准 JSON（GitHub raw 常见）
    expect(SiteController.configMapOf('{"sites":[]}'), isNotNull);
    // JSON5：注释 + 单引号 + 尾逗号（TVBox 生态常见姿势）
    const json5Text = '''
{
  // 影视源配置
  'sites': [{'key': 'A', 'name': '源A', 'api': 'http://a', 'type': 4}],
}
''';
    final m = SiteController.configMapOf(json5Text);
    expect(m, isNotNull);
    expect(m!['sites'], isA<List>());
    // 非配置文本 / 顶层非 Map / 空 → null
    expect(SiteController.configMapOf('not json'), isNull);
    expect(SiteController.configMapOf('[1,2]'), isNull);
    expect(SiteController.configMapOf(null), isNull);
  });

  test('configMapOf：图里藏配置（嗷呜 /tv：小图 + XXXXXXXX** + Base64）解包', () {
    // 嗷呜 /tv 实锤：302 到的火焰图后跟 `DhAHthsI2e**eyJ...`，解出配置
    const marker = 'DhAHthsI2e**';
    const configJson =
        '{"sites":[{"key":"A","name":"源A","api":"http://a","type":4}]}';
    final wrapped = 'PNG binary garbage \x00\x89PNG\r\n$marker'
        '${base64Encode(utf8.encode(configJson))}';
    final m = SiteController.configMapOf(wrapped);
    expect(m, isNotNull);
    expect(m!['sites'], isA<List>());
    expect((m['sites'] as List).length, 1);
    // 记号后不是合法 Base64 → null（不抛）
    expect(SiteController.configMapOf('$marker!!!'), isNull);
    // 解出不是 Map → null
    final notMap = '$marker${base64Encode(utf8.encode('[1,2]'))}';
    expect(SiteController.configMapOf(notMap), isNull);
    // 没记号 → null
    expect(SiteController.unwrapEmbeddedConfig('plain text'), isNull);
  });

  test('importConfigJson：只有 sites 的极简配置正常导入', () {
    final c = newController();
    const text = '''
{
  "sites": [
    {"key": "t4_1", "name": "T4源", "api": "http://t4.example", "type": 4},
    {"key": "py_1", "name": "py源", "api": "http://py.example/a.py", "type": 3},
    {"key": "js_1", "name": "js源", "api": "http://js.example/b.js", "type": 3},
    {"key": "jar_1", "name": "jar源", "api": "http://x/c.jar", "type": 3},
    {"key": "cms_1", "name": "cms源", "api": "http://cms.example/api", "type": 0}
  ]
}
''';
    final r = c.importConfigJson(text);
    expect(r.added, 4,
        reason: 'type=4、type=3 的 .py/.js、type=0 CMS 资源站（t0 适配）收录，'
            '.jar 跳过');
    expect(c.sites.length, 4);
    expect(c.sites.firstWhere((s) => s.key == 'cms_1').sourceType, 'cms0',
        reason: 'type=0 收录为 cms0（MacCMS XML，docs/t4/CMS-ADAPTER-DESIGN.md）');
    // 无 parses/lives 字段不报错：lives 键保持缺失态
    expect(GStorage.site.get('lives'), isNull);
  });

  test('importConfigJson：JSON5 文本与 lives 顺带入库', () {
    final c = newController();
    const text = '''
{
  // 注释
  'sites': [{'key': 'k1', 'name': '源1', 'api': 'http://a', 'type': 4}],
  'lives': [{'name': '直播', 'type': 0, 'url': 'http://live.txt'}],
}
''';
    c.importConfigJson(text);
    expect(c.sites.map((s) => s.key), contains('k1'));
    final lives = GStorage.site.get('lives');
    expect(lives, isA<List>());
    expect((lives as List).first['url'], 'http://live.txt');
  });

  test('lives 按 profile 分键存（2.2.30）：importConfigJson 写分键 + 全局注入', () {
    final c = newController();
    const text = '''
{
  'sites': [{'key': 'k1', 'name': '源1', 'api': 'http://a', 'type': 4}],
  'lives': [{'name': '直播', 'type': 0, 'url': 'http://live.txt'}],
}
''';
    c.importConfigJson(text);
    // 分键存了（手动导入 profile 承接）
    final stored = GStorage.site.get('profileLives:manual_import');
    expect(stored, isA<List>());
    expect((stored as List).first['url'], 'http://live.txt');
    // 全局仍注入（经 _rebuildSites → applyProfileLives）
    expect((GStorage.site.get('lives') as List).first['url'], 'http://live.txt');
  });

  test('applyProfileLives：切接口跟换全局 lives；未存过的不动全局键', () {
    GStorage.site.put('profileLives:prof_a', [
      {'name': '直播A', 'type': 0, 'url': 'http://live-a.txt'},
    ]);
    GStorage.site.put('profileLives:prof_b', [
      {'name': '直播B', 'type': 0, 'url': 'http://live-b.txt'},
    ]);
    SiteController.applyProfileLives('prof_a');
    expect((GStorage.site.get('lives') as List).first['url'], 'http://live-a.txt');
    SiteController.applyProfileLives('prof_b');
    expect((GStorage.site.get('lives') as List).first['url'], 'http://live-b.txt');
    // 从未存过 lives 的 profile 不动全局键（老版本数据兜底）
    SiteController.applyProfileLives('prof_c');
    expect((GStorage.site.get('lives') as List).first['url'], 'http://live-b.txt');
  });

  test('refreshActiveWithLocal：无启用 profile 视为成功返回数量差 0', () async {
    final c = newController();
    c.addManualSite(name: '手动源', api: 'http://manual.example');
    expect(await c.refreshActiveWithLocal(), 0);
    expect(c.sites.length, 1);
  });

  test('refreshActiveWithLocal：profile 刷新失败返回 -1', () async {
    final c = newController();
    // url 空 → refreshProfile 直接 false（不发请求）
    c.profiles.add(SourceProfile(id: 'prof_a', name: '接口A', url: ''));
    await c.activateProfile('prof_a');
    expect(await c.refreshActiveWithLocal(), -1);
  });
}
