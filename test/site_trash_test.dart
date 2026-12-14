// 源回收站（SiteTrash，SOURCE-CHECK-DESIGN §3.3）：写入/列表/恢复（含 key
// 冲突）/彻底删除/清空/30 天清理/本地源真源文件路径判定。
// 目录注入：SiteTrash.dir() 走 sdcard 权限判定——单测环境非 Android 恒回落
// appSupport；用 path_utils 的 appSupportDirPath 覆写不可行（final），
// 改为直接对落盘行为断言（appSupport/trash 下，临时 GStorage 目录隔离）。
import 'dart:convert' show jsonEncode;
import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/site_trash.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'helpers/test_env.dart' show deleteTempDirBestEffort;

/// getApplicationSupportDirectory 打桩（C1 交叉用例：五路本地源扫描目录
/// 钉进临时区，syncQjsLocalSources 真跑）
class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.supportPath);
  final String supportPath;

  @override
  Future<String?> getApplicationSupportPath() async => supportPath;
}

void main() {
  late Directory temp;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('dsplayer_trash_test');
    await GStorage.init(dir: temp.path);
    // appSupportDirPath 是 late final（main 启动链赋值）——测试进程手动
    // 钉到临时目录，trash 回落目录 = <temp>/trash 随用例清理
    appSupportDirPath = temp.path;
    PathProviderPlatform.instance = _FakePathProviderPlatform(temp.path);
  });

  // 删除走 best-effort 退避重试（见 deleteTempDirBestEffort）——Windows 上
  // Hive.close() 后立即删偶发 errno 32，把整组测试误判为失败
  tearDownAll(
      () => Hive.close().whenComplete(() => deleteTempDirBestEffort(temp)));

  T4Site siteOf(String key,
          {String api = 'https://x.example.com/api',
          String ext = '',
          String sourceType = 't4'}) =>
      T4Site(
          key: key,
          name: '源-$key',
          api: api,
          ext: ext,
          sourceType: sourceType,
          fromProfile: null);

  /// 单测环境回落目录 = <appSupport>/trash（setUpAll 已钉到 temp），
  /// 随用例 setUp/tearDown 清理
  Directory trashDir() => Directory('$appSupportDirPath/trash');

  setUp(() {
    final d = trashDir();
    if (d.existsSync()) d.deleteSync(recursive: true);
  });

  tearDown(() {
    final d = trashDir();
    if (d.existsSync()) d.deleteSync(recursive: true);
  });

  group('SiteTrash 回收站（lib/utils/site_trash.dart）', () {
    test('writeEntry + list round-trip：JSON 落盘、meta 齐全、新删在前', () async {
      await SiteTrash.writeEntry(siteOf('manual_1'), from: 'manual',
          verdict: 'dead');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await SiteTrash.writeEntry(siteOf('csp_x'), from: 'check',
          verdict: 'partial');
      final list = await SiteTrash.list();
      expect(list.length, 2);
      expect(list.first.site.key, 'csp_x', reason: '新删在前');
      expect(list.first.from, 'check');
      expect(list.first.verdict, 'partial');
      expect(list.last.deletedAt, lessThan(list.first.deletedAt));
      // 文件名 = safeKey_<ts>.json（中文 key 保留）
      final names =
          trashDir().listSync().map((f) => f.uri.pathSegments.last).toList();
      expect(names.any((n) => n.startsWith('csp_x_')), isTrue);
    });

    test('中文 key 文件名安全化：safeKey 保留中文、替换特殊字符', () async {
      await SiteTrash.writeEntry(siteOf('木耳音乐'), from: 'manual');
      final names =
          trashDir().listSync().map((f) => f.uri.pathSegments.last).toList();
      expect(names.single.startsWith('木耳音乐_'), isTrue);
      await SiteTrash.writeEntry(siteOf('a/b:c d'), from: 'manual');
      final names2 =
          trashDir().listSync().map((f) => f.uri.pathSegments.last).toList();
      expect(names2.any((n) => n.startsWith('a_b_c_d_')), isTrue);
    });

    test('恢复成功：读 JSON 回灌 + 条目出站；key 冲突跳过并报错文案', () async {
      await SiteTrash.writeEntry(siteOf('manual_9'), from: 'manual');
      final entry = (await SiteTrash.list()).single;
      var restored = '';
      final r1 = await SiteTrash.restore(entry.file,
          existsKey: (_) => false, onRestore: (s) => restored = s.key);
      expect(r1.error, isNull);
      expect(restored, 'manual_9');
      expect(entry.file.existsSync(), isFalse, reason: '恢复即出站');
      // key 冲突：在线 profile 源刷新后重收录属预期 → 跳过 + 文案
      await SiteTrash.writeEntry(siteOf('manual_9'), from: 'manual');
      final entry2 = (await SiteTrash.list()).single;
      final r2 = await SiteTrash.restore(entry2.file,
          existsKey: (_) => true, onRestore: (_) {});
      expect(r2.error, isNotNull);
      expect(r2.error, contains('已存在'));
      expect(entry2.file.existsSync(), isTrue, reason: '冲突不出站');
    });

    test('本地源恢复：真源文件在 = 正常；文件缺失 = 恢复配置并标缺失',
        () async {
      // file:// 形态（真机裸路径 /storage/... 分支在 Windows 不可创建，
      // sourceFileOf 纯函数断言已覆盖该分支）
      final src = File('${temp.path}/fake_spider/dr3/demo.js')
        ..createSync(recursive: true)
        ..writeAsStringSync('// demo');
      final api = 'file://${src.path.replaceAll('\\', '/')}';
      await SiteTrash.writeEntry(siteOf('local_drpy3_demo', api: api),
          from: 'check');
      final entry = (await SiteTrash.list()).single;
      // file:// 存正斜杠、src.path 原生分隔符——归一后比较
      String norm(String p) => p.replaceAll('\\', '/');
      expect(norm(entry.sourceFile ?? ''), norm(src.path));
      expect(entry.sourceFileExists, isTrue);
      final r1 = await SiteTrash.restore(entry.file,
          existsKey: (_) => false, onRestore: (_) {});
      expect(r1.missingFile, isNull);
      // 删真源文件后再删恢复条目重新写入 → 缺失标注
      src.deleteSync();
      await SiteTrash.writeEntry(siteOf('local_drpy3_demo', api: api),
          from: 'check');
      final entry2 = (await SiteTrash.list()).single;
      expect(entry2.sourceFileExists, isFalse);
      final r2 = await SiteTrash.restore(entry2.file,
          existsKey: (_) => false, onRestore: (_) {});
      expect((r2.missingFile ?? '').replaceAll('\\', '/'),
          src.path.replaceAll('\\', '/'),
          reason: '仅恢复配置并标文件已缺失');
    });

    test('purge 彻底删除：本地源连真源文件一并删；在线源只删 trash 文件',
        () async {
      final src = File('${temp.path}/fake_spider/js/demo.js')
        ..createSync(recursive: true)
        ..writeAsStringSync('// x');
      await SiteTrash.writeEntry(
          siteOf('local_js_demo',
              api: 'file://${src.path.replaceAll('\\', '/')}'),
          from: 'check');
      final local = (await SiteTrash.list()).single;
      final r = await SiteTrash.purge(local.file);
      expect(r.fileFailed, isNull);
      expect(r.removed.map((p) => p.replaceAll('\\', '/')),
          contains(src.path.replaceAll('\\', '/')));
      expect(src.existsSync(), isFalse);
      expect(trashDir().listSync(), isEmpty);
      // 在线源：不碰 api 指向（远程 URL 无文件语义）
      await SiteTrash.writeEntry(siteOf('csp_remote'), from: 'profile');
      final online = (await SiteTrash.list()).single;
      final r2 = await SiteTrash.purge(online.file);
      expect(r2.fileFailed, isNull);
      expect(r2.removed.length, 1, reason: '只删 trash 文件');
      expect(r2.removed.single, online.file.path);
    });

    test('empty 清空：全部条目删除返回数量', () async {
      await SiteTrash.writeEntry(siteOf('a'), from: 'manual');
      await SiteTrash.writeEntry(siteOf('b'), from: 'manual');
      expect(await SiteTrash.empty(), 2);
      expect(await SiteTrash.list(), isEmpty);
    });

    test('cleanupExpired：超 30 天清理、未超期保留、损坏文件保守保留', () async {
      await SiteTrash.writeEntry(siteOf('fresh'), from: 'manual');
      final d = trashDir();
      final oldFile = File('${d.path}/old_1.json')
        ..writeAsStringSync('{"site":${jsonEncode(siteOf("old").toDbMap())},'
            '"meta":{"deletedAt":${DateTime.now().millisecondsSinceEpoch - const Duration(days: 31).inMilliseconds},"from":"manual"}}');
      final broken = File('${d.path}/broken_1.json')..writeAsStringSync('{oops');
      final cleaned = await SiteTrash.cleanupExpired();
      expect(cleaned, 1);
      expect(oldFile.existsSync(), isFalse);
      expect(broken.existsSync(), isTrue, reason: '损坏文件保守保留');
      expect((await SiteTrash.list()).single.site.key, 'fresh');
    });

    test('sourceFileOf 路径判定：裸绝对路径/dr2 file:// ext/py-local key 规则',
        () {
      expect(
        SiteTrash.sourceFileOf(siteOf('local_js_x',
            api: '/storage/emulated/0/cmplayer pro/spider/js/x.js')),
        '/storage/emulated/0/cmplayer pro/spider/js/x.js',
      );
      expect(
        SiteTrash.sourceFileOf(siteOf('dr2local_rule',
            api: 'qjs-bundle://dr2-engine', ext: 'file:///sdcard/cmplayer pro/spider/dr2/rule.js')),
        '/sdcard/cmplayer pro/spider/dr2/rule.js',
      );
      expect(
        SiteTrash.sourceFileOf(siteOf('local_py_song', api: '')),
        '${PySourceStore.localDirPath}/song.py', // PC-PY-EXEC-DESIGN §5.5-1 平台分叉
      );
      // 在线源无真源文件
      expect(SiteTrash.sourceFileOf(siteOf('csp_x')), isNull);
      expect(SiteTrash.sourceFileOf(siteOf('manual_1')), isNull);
    });

    test('count：目录不在 = 0；有条目 = 数量', () async {
      expect(await SiteTrash.count(), 0);
      await SiteTrash.writeEntry(siteOf('a'), from: 'manual');
      expect(await SiteTrash.count(), 1);
    });
  });

  group('回收站×收录链互斥与生命周期（SITE-DELETE-AUDIT 2026-10-15 C1-C6）', () {
    setUp(() async {
      final d = trashDir();
      if (d.existsSync()) d.deleteSync(recursive: true);
      if (GStorage.site.isOpen) await GStorage.site.clear();
    });

    test('trashedSafeKeys/isKeyInTrash：safeKey 精确还原、相近前缀不误命中', () async {
      expect(await SiteTrash.isKeyInTrash('csp_x'), isFalse,
          reason: '空目录/目录不在 = 不在回收站');
      await SiteTrash.writeEntry(siteOf('csp_x'), from: 'check');
      await SiteTrash.writeEntry(siteOf('csp_x_bar'), from: 'check');
      expect(await SiteTrash.isKeyInTrash('csp_x'), isTrue);
      expect(await SiteTrash.isKeyInTrash('csp_x_bar'), isTrue);
      expect(await SiteTrash.isKeyInTrash('csp_x2'), isFalse,
          reason: '裸前缀匹配会误命中 csp_x2 ← csp_x 条目，必须按 <safeKey>_<ts> 精确剥');
      expect(await SiteTrash.isKeyInTrash('csp_y'), isFalse);
      // 清空出站 → 名单失效
      await SiteTrash.empty();
      expect(await SiteTrash.isKeyInTrash('csp_x'), isFalse);
    });

    test('C1 收录链互斥：删除本地源 → 重扫描不复活；恢复 → 放行', () async {
      final spiderJs = Directory('${temp.path}/sdcard/cmplayer pro/spider/js')
        ..createSync(recursive: true);
      addTearDown(() {
        if (spiderJs.existsSync()) spiderJs.deleteSync(recursive: true);
      });
      File('${spiderJs.path}/demo.js').writeAsStringSync('// demo');
      final c = SiteController();
      await c.syncQjsLocalSources();
      expect(c.byKey('local_js_demo'), isNotNull, reason: '前置：扫描正常入库');
      // 软删（写回收站 + 移除条目 + 清禁用态）
      final n = await c.trashSites(['local_js_demo'], from: 'check');
      expect(n, 1);
      expect(c.byKey('local_js_demo'), isNull);
      // 重扫描：文件还在、条目不复活（用户删除不被收录链撤销）
      await c.syncQjsLocalSources();
      expect(c.byKey('local_js_demo'), isNull, reason: 'R1 回收站互斥核心断言');
      // 恢复（回收站出站）→ 收录链放行
      final entry = (await SiteTrash.list()).single;
      final r = await SiteTrash.restore(
        entry.file,
        existsKey: (k) => c.byKey(k) != null,
        onRestore: c.addSite,
      );
      expect(r.error, isNull);
      expect(c.byKey('local_js_demo'), isNotNull);
      await c.syncQjsLocalSources();
      expect(c.byKey('local_js_demo'), isNotNull, reason: '恢复即出站，收录链放行');
    });

    test('C1 refreshProfile 互斥：回收站中的接口源被刷新过滤', () async {
      await SiteTrash.writeEntry(siteOf('csp_trashed'), from: 'profile');
      // 直接模拟 _saveProfileSites 前的过滤口径（refreshProfile 网络拉取
      // 不可单测；过滤逻辑与 sync 共用 trashedSafeKeys 单源）
      final trashed = await SiteTrash.trashedSafeKeys();
      final list = [siteOf('csp_trashed'), siteOf('csp_alive')];
      final kept = list
          .where((s) => !trashed.contains(siteCheckSafeKeyOf(s.key)))
          .toList();
      expect(kept.map((s) => s.key), ['csp_alive']);
    });

    test('C2 cleanupExpired 本地源条目豁免：在线源照旧清理', () async {
      final d = trashDir()..createSync(recursive: true);
      final old =
          DateTime.now().millisecondsSinceEpoch - const Duration(days: 31).inMilliseconds;
      String entryJson(T4Site s) =>
          '{"site":${jsonEncode(s.toDbMap())},"meta":{"deletedAt":$old,"from":"profile"}}';
      // 在线源：超期照旧清理
      final online = File('${d.path}/csp_old_1.json')
        ..writeAsStringSync(entryJson(siteOf('csp_old')));
      // 本地源（key 前缀命中）：豁免
      final local = File('${d.path}/local_js_old_1.json')
        ..writeAsStringSync(
            entryJson(siteOf('local_js_old', api: '/sdcard/cmplayer pro/spider/js/old.js')));
      // 本地源（sourceType 后缀命中，key 无前缀）：豁免
      final stLocal = File('${d.path}/weird_1.json')
        ..writeAsStringSync(entryJson(
            siteOf('weird', api: '/sdcard/cmplayer pro/spider/hipy/w.py',
                sourceType: 'hipy_py-local')));
      // 未超期的在线源：保留
      final fresh = File('${d.path}/csp_fresh_1.json')
        ..writeAsStringSync(
            '{"site":${jsonEncode(siteOf("csp_fresh").toDbMap())},"meta":{"deletedAt":${DateTime.now().millisecondsSinceEpoch},"from":"profile"}}');
      expect(await SiteTrash.cleanupExpired(), 1);
      expect(online.existsSync(), isFalse, reason: '在线源超期照旧清理');
      expect(local.existsSync(), isTrue, reason: '本地源条目 = 回灌屏蔽唯一凭证，豁免');
      expect(stLocal.existsSync(), isTrue, reason: 'sourceType -local 后缀分支同样豁免');
      expect(fresh.existsSync(), isTrue);
    });

    test('C3 purge 文件删除失败 → fileFailed 上报、条目仍删除', () async {
      // 删除失败的构造：打开句柄占住文件（Windows CreateFile 共享模式不含
      // FILE_SHARE_DELETE → DeleteFile 必失败 ERROR_SHARING_VIOLATION）。
      // POSIX unlink 语义下删除恒成功，失败分支构造不可移植 → 仅 Windows 验证
      final src = File('${temp.path}/fake_spider/js/busy.js')
        ..createSync(recursive: true)
        ..writeAsStringSync('// busy');
      final handle = src.openSync(mode: FileMode.read);
      try {
        await SiteTrash.writeEntry(
            siteOf('local_js_busy',
                api: 'file://${src.path.replaceAll('\\', '/')}'),
            from: 'check');
        final entry = (await SiteTrash.list()).single;
        final r = await SiteTrash.purge(entry.file);
        expect(r.fileFailed?.replaceAll('\\', '/'), src.path.replaceAll('\\', '/'),
            reason: '文件删除失败必须上报路径（R3：UI 不再恒报「已彻底删除」）');
        expect(r.removed.single, entry.file.path, reason: 'trash 条目仍删除（不阻塞）');
        expect(trashDir().listSync(), isEmpty);
      } finally {
        handle.closeSync();
      }
    }, skip: Platform.isWindows ? false : '文件占用删除失败语义仅 Windows 可移植构造');

    test('C5 clearPrunedPending：只清目标 key，空集删键、幂等', () {
      GStorage.site.put('prunedSitesPending', ['a', 'b']);
      final c = SiteController()
        ..clearPrunedPending('a')
        ..clearPrunedPending('b')
        ..clearPrunedPending('a'); // 幂等 + 不复活
      expect(c.prunedSitesPending, isEmpty);
    });

    test('C6 trashSites 清禁用态：删除已禁用源 → disabledKeys 移除并落盘', () async {
      final c = SiteController();
      c.sites.add(siteOf('manual_x'));
      c.disableSites(['manual_x']);
      expect(c.disabledKeys, {'manual_x'});
      final n = await c.trashSites(['manual_x'], from: 'manual');
      expect(n, 1);
      expect(c.disabledKeys, isEmpty, reason: 'R6：删除即清禁用态（复活/恢复后为启用态）');
      expect(c.readDisabledKeysFromBox(), isEmpty, reason: '禁用集落盘同步');
    });

    test('评审精修：恢复接口源回写 profileSites（R1-B 覆盖落盘补链，'
        '否则恢复+离线重启即丢）', () {
      final c = SiteController();
      c.profiles.add(SourceProfile(id: 'p1', name: '测试接口', url: 'https://x.example/cfg'));
      c.activeProfileId.value = 'p1';
      // 接口源（非手动/本地前缀）：回写活跃 profile 持久层
      c.appendProfileSiteOnRestore(siteOf('csp_back'));
      final raw = GStorage.site.get('profileSites:p1');
      expect(raw, isA<List>(), reason: '接口源恢复须回写 profileSites');
      expect((raw as List).map((e) => (e as Map)['key']),
          contains('csp_back'));
      // 幂等：同 key 二次回写不重复
      c.appendProfileSiteOnRestore(siteOf('csp_back'));
      expect((GStorage.site.get('profileSites:p1') as List).length, 1);
      // 手动/本地源：不走 profile（各回各的收录链）
      c
        ..appendProfileSiteOnRestore(siteOf('manual_y'))
        ..appendProfileSiteOnRestore(
            siteOf('local_js_z', api: '/sdcard/cmplayer pro/spider/js/z.js'));
      expect((GStorage.site.get('profileSites:p1') as List).length, 1,
          reason: '手动/本地源不回写 profile');
      // 无活跃 profile：不写（无处安放）
      c.activeProfileId.value = '';
      GStorage.site.delete('profileSites:p2');
      c.appendProfileSiteOnRestore(siteOf('csp_orphan'));
      expect(GStorage.site.get('profileSites:p2'), isNull);
    });
  });
}
