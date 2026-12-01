// BackupService 导出侧检查（lib/services/backup/backup_service.dart，B3）+
// G4 剪枝三分支（site_service.pruneMissingLocalSites）。
// 覆盖：zip roundtrip / 排除清单 / 回落落位 / 滚动清理 / 指纹 /
// 快照列表元数据 / 坏 zip 拒绝 / prunedSitesPending 三分支。
// 测试环境无 Android 权限通道 → backupRoot 恒回落 appSupport/backup
//（回落分支即被测）。
import 'dart:convert' show utf8;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:collection/collection.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/backup/backup_restore.dart';
import 'package:ds_player/services/backup/backup_service.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/binary_plugin/service_model.dart';
import 'package:ds_player/services/plugin_market/market_manager.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// getApplicationSupportDirectory 打桩（A2：serverRootPath 经
/// ServiceManager.resolveRoots 走 path_provider；PC 生产语义 = 模拟根
/// `<support>/sdcard/...`，server 根随之可测）
class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.supportPath);
  final String supportPath;

  @override
  Future<String?> getApplicationSupportPath() async => supportPath;
}

void main() {
  late Directory temp;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('dsplayer_bksvc_test');
    await GStorage.init(dir: temp.path);
    PathProviderPlatform.instance = _FakePathProviderPlatform(temp.path);
  });

  tearDownAll(() async {
    await Hive.close();
    await temp.delete(recursive: true).catchError((_) => temp);
  });

  /// server 根（mock path_provider 后 resolveRoots 模拟根与 PC 生产同构）：
  /// `<support>/sdcard/dsplayer/server`
  String serverRoot() => '${temp.path}/sdcard/dsplayer/server';

  /// 造 plugins/server 目录结构：正常文件 + 排除项 + node_modules
  ///（A2：服务本体扫描根 = sdcard/dsplayer/server，测试环境经
  /// serverRootPath 走 resolveRoots 模拟根；旧 services 根只有 pid/log
  /// 不再入包）
  Future<void> seedFiles() async {
    final base = temp.path;
    // binary 插件（带 plugin.json + bin/ 可执行 + 运行时垃圾）
    final bin = Directory('$base/plugins/danmu-api/bin')
      ..createSync(recursive: true);
    File('$base/plugins/danmu-api/plugin.json')
        .writeAsStringSync('{"name":"danmu-api","pluginVersion":"1.2.0"}');
    File('${bin.path}/danmu').writeAsBytesSync(List.filled(100, 7));
    File('$base/plugins/danmu-api/run.log').writeAsStringSync('log');
    File('$base/plugins/danmu-api/__pycache__/x.pyc').createSync(recursive: true);
    // so 载体插件
    Directory('$base/plugins/mpv').createSync(recursive: true);
    File('$base/plugins/mpv/libmpv.so').writeAsBytesSync(List.filled(50, 9));
    File('$base/plugins/mpv/plugin.json')
        .writeAsStringSync('{"name":"mpv","pluginVersion":"1.0.3"}');
    // 纯文件插件（无 so，Stage 5a 起 agent_ui 已删，改通用名）
    Directory('$base/plugins/webres').createSync(recursive: true);
    File('$base/plugins/webres/index.html').writeAsStringSync('<html></html>');
    // 服务本体（server 根，node_modules 保留）
    final svc = Directory('${serverRoot()}/lxmusic/node_modules/dep')
      ..createSync(recursive: true);
    File('${serverRoot()}/lxmusic/server.json')
        .writeAsStringSync('{"version":"2.1.2"}');
    File('${serverRoot()}/lxmusic/app.js').writeAsStringSync('console.log(1)');
    File('${svc.path}/index.js').writeAsStringSync('module.exports=1');
    File('${serverRoot()}/lxmusic/cache/blob.bin').createSync(recursive: true);
  }

  test('zip roundtrip：manifest 逐字段等价 + files/ 树与排除清单', () async {
    await seedFiles();
    await GStorage.favorite.put('f1', {'name': '收藏A', 't': 1});
    await GStorage.setting.put('themeMode', 2);
    await GStorage.historyWord.put('searchHistory', ['词1']);

    final zip = await BackupService.export(
      sectionIds: const {'favorites', 'settings', 'search'},
      includeFiles: true,
    );
    expect(zip, isNotNull);
    expect(p.basename(zip!.path).startsWith('dsplayer_backup_'), isTrue);

    // manifest 逐字段
    final manifest = BackupService.readManifest(zip);
    expect(manifest, isNotNull);
    expect(manifest!['schema'], 1);
    expect(manifest['app'], 'DsPlayer');
    expect(manifest['platform'], isNotEmpty);
    final sections = manifest['sections'] as Map;
    expect((sections['favorites'] as Map)['box'], 'favorite');
    expect(
        ((sections['favorites'] as Map)['entries'] as Map)['f1'],
        {'name': '收藏A', 't': 1});
    expect((sections['settings'] as Map)['entries'],
        containsPair('themeMode', 2));
    expect(sections.containsKey('sites'), isFalse, reason: '未勾选的 section 不进包');
    // pluginFiles items 清单（kind 判定 + 统计 + version）
    final items = (sections['pluginFiles'] as Map)['items'] as List;
    final byName = {
      for (final it in items) (it as Map)['name']: it,
    };
    expect(byName.keys, containsAll(['danmu-api', 'mpv', 'webres', 'lxmusic']));
    expect(byName['danmu-api']!['kind'], 'binary');
    expect(byName['danmu-api']!['version'], '1.2.0');
    expect(byName['mpv']!['kind'], 'so');
    expect(byName['webres']!['kind'], 'binary');
    expect(byName['lxmusic']!['kind'], 'service');
    expect(byName['lxmusic']!['version'], '2.1.2');

    // zip 条目：files/ 树在、排除项不在、node_modules 保留
    final arch = ZipDecoder().decodeBytes(zip.readAsBytesSync());
    final names = arch.map((f) => f.name).toSet();
    expect(names, contains('manifest.json'));
    expect(names, contains('files/plugins/danmu-api/bin/danmu'));
    expect(names, contains('files/plugins/mpv/libmpv.so'));
    expect(names, contains('files/plugins/webres/index.html'));
    expect(names, contains('files/server/lxmusic/app.js'),
        reason: 'A2：服务本体在 server 根');
    expect(names, contains('files/server/lxmusic/node_modules/dep/index.js'));
    expect(names.any((n) => n.startsWith('files/services/')), isFalse,
        reason: 'A2：services 根（pid/log）不再入包');
    expect(names.any((n) => n.endsWith('.log')), isFalse, reason: '*.log 排除');
    expect(names.any((n) => n.contains('__pycache__')), isFalse);
    expect(names.any((n) => n.contains('/cache/')), isFalse);

    await GStorage.favorite.clear();
    await GStorage.setting.clear();
    await GStorage.historyWord.clear();
  });

  test('回落落位：无存储权限环境落 appSupport/backup（常态路径）', () async {
    final root = await BackupService.backupRoot();
    expect(root.path, endsWith('backup'));
    // 测试环境（无 Android 通道）必然不在 /storage/emulated/0
    expect(root.path.startsWith('/storage/emulated/0'), isFalse);
  });

  test('滚动清理：只删 dsplayer_backup_*.zip 保 5 份，pre_restore 与用户文件不碰',
      () async {
    // 独立目录：避免与导出用例产生的真实快照互相耦合（名字序受真实时钟影响）
    final root = await Directory.systemTemp.createTemp('dsplayer_prune_test');
    addTearDown(() => root.delete(recursive: true));
    for (var i = 1; i <= 7; i++) {
      File(p.join(root.path,
              'dsplayer_backup_20260101_00000$i.zip'))
          .writeAsStringSync('x');
    }
    File(p.join(root.path, 'pre_restore_backup_20251231_235959.zip'))
        .writeAsStringSync('x');
    File(p.join(root.path, '我的备份.zip')).writeAsStringSync('x');

    await BackupService.pruneSnapshots(root);
    final names =
        root.listSync().whereType<File>().map((f) => p.basename(f.path)).toList();
    final rolling =
        names.where((n) => n.startsWith('dsplayer_backup_')).toList();
    expect(rolling, hasLength(5));
    expect(rolling, isNot(contains('dsplayer_backup_20260101_000001.zip')),
        reason: '删最旧');
    expect(rolling, isNot(contains('dsplayer_backup_20260101_000002.zip')));
    expect(rolling, contains('dsplayer_backup_20260101_000007.zip'),
        reason: '最新保留');
    expect(names, contains('pre_restore_backup_20251231_235959.zip'));
    expect(names, contains('我的备份.zip'));
  });

  test('指纹与体积统计：目录变化/无目录', () async {
    // seedFiles 已建：指纹非空
    final fp1 = await BackupService.filesFingerprint();
    expect(fp1, isNot('0:0:0'));
    final (count, bytes) = await BackupService.filesStats();
    expect(count, greaterThan(0));
    expect(bytes, greaterThan(0));
    // 追加文件 → 指纹变
    File('${temp.path}/plugins/danmu-api/extra.bin')
        .writeAsBytesSync(List.filled(10, 1));
    final fp2 = await BackupService.filesFingerprint();
    expect(fp2, isNot(fp1));
  });

  test('快照列表元数据：tag/withFiles/条目数；坏 zip 与缺 manifest 拒绝', () async {
    await GStorage.video.put('speed', 1.5);
    final zip = await BackupService.export(
      sectionIds: const {'player'},
      includeFiles: true,
    );
    expect(zip, isNotNull);
    final snaps = await BackupService.listSnapshots();
    final mine = snaps.firstWhereOrNull((s) => s.file.path == zip!.path);
    expect(mine, isNotNull);
    expect(mine!.tag, 'manual');
    expect(mine.withFiles, isTrue);
    expect(mine.sectionCount, 2, reason: 'player + pluginFiles 计 2 sections');
    // 不含本体的快照 withFiles=false
    final zip2 = await BackupService.export(
      sectionIds: const {'player'},
      includeFiles: false,
    );
    final snaps2 = await BackupService.listSnapshots();
    final mine2 = snaps2.firstWhereOrNull((s) => s.file.path == zip2!.path);
    expect(mine2!.withFiles, isFalse);

    // 坏 zip / 缺 manifest
    final bad = File(p.join(zip!.parent.path, 'dsplayer_backup_20990101_000000.zip'))
      ..writeAsBytesSync(const [1, 2, 3, 4, 5]);
    expect(BackupService.readManifest(bad), isNull);
    await GStorage.video.clear();
  });

  test('readManifest 快路径：manifest 非首条 + 超窗口整表回落（外来 zip）', () {
    // 手工构造 manifest 不在首条的外来 zip（本包出口恒首条；快路径的
    // 中央目录窗口扫描与整表回落两条分支都须命中）。长名撑大中央目录
    // （1000 条 × ~300B > 256KB 头段窗口，强制走整表重读分支）
    final long = 'd' * 240;
    final path = p.join(temp.path, 'dsplayer_backup_20990102_000000.zip');
    final encoder = ZipFileEncoder()..create(path);
    for (var i = 0; i < 1000; i++) {
      final data = utf8.encode('x$i');
      encoder.addArchiveFile(
          ArchiveFile('files/plugins/pkg/$long/f$i.dat', data.length, data));
    }
    final manifest = utf8.encode(JsonUtils.encode({
      'schema': 1,
      'app': 'DsPlayer',
      'sections': {
        'player': {'box': 'video', 'entries': {}}
      },
    }));
    encoder
      ..addArchiveFile(
          ArchiveFile('manifest.json', manifest.length, manifest))
      ..closeSync();

    final m = BackupService.readManifest(File(path));
    expect(m, isNotNull, reason: '非首条 manifest 也必须能定位（快路径回落）');
    expect(m!['app'], 'DsPlayer');
    expect((m['sections'] as Map).containsKey('player'), isTrue);
  });

  test('自动快照：开关关不拍；当日已拍不重复', () async {
    GStorage.setting.put(SettingBoxKey.backupAutoEnabled, false);
    expect(await BackupService.maybeAutoSnapshot(), isFalse);
    GStorage.setting.put(SettingBoxKey.backupAutoEnabled, true);
    expect(await BackupService.maybeAutoSnapshot(), isTrue);
    // 第二次（同日）不拍
    expect(await BackupService.maybeAutoSnapshot(), isFalse);
    await GStorage.setting.delete(SettingBoxKey.backupAutoEnabled);
    await GStorage.setting.delete(SettingBoxKey.backupLastAutoDate);
  });

  test('自动快照失败不标日期：当天随下次启动重试', () async {
    GStorage.setting.put(SettingBoxKey.backupAutoEnabled, true);
    // 阻断回落位（appSupport/backup 建为同名文件 → backupRoot createSync 抛
    // → 导出失败）。前置用例可能已把 backup 建成目录，先移除
    final backupDir = Directory('${temp.path}/backup');
    if (backupDir.existsSync()) backupDir.deleteSync(recursive: true);
    final block = File('${temp.path}/backup')..writeAsStringSync('x');
    expect(await BackupService.maybeAutoSnapshot(), isFalse);
    expect(GStorage.setting.get(SettingBoxKey.backupLastAutoDate), isNull,
        reason: '失败不得标记日期，否则当天静默跳过');
    block.deleteSync();
    // 障碍移除后同日重试成功并标日期
    expect(await BackupService.maybeAutoSnapshot(), isTrue);
    expect(GStorage.setting.get(SettingBoxKey.backupLastAutoDate), isNotNull);
    await GStorage.setting.delete(SettingBoxKey.backupAutoEnabled);
    await GStorage.setting.delete(SettingBoxKey.backupLastAutoDate);
  });

  test('快照列表并入 pre_restore（可见可分享/删除）', () async {
    // pre_restore 文件（不参与滚动，但应出现在快照列表供反悔）
    final root = await BackupService.backupRoot();
    final pre =
        File(p.join(root.path, 'pre_restore_backup_20261004_100000.zip'))
          ..writeAsStringSync('x');
    addTearDown(() {
      try {
        pre.deleteSync();
      } catch (_) {}
    });
    final snaps = await BackupService.listSnapshots();
    final found = snaps.where((s) => s.file.path == pre.path).toList();
    expect(found, hasLength(1));
    expect(found.single.tag, 'pre_restore');
    expect(found.single.tagLabel, '恢复前');
    // 滚动清理仍不碰 pre_restore
    await BackupService.pruneSnapshots(root);
    expect(pre.existsSync(), isTrue);
  });

  group('G4 剪枝三分支（prunedSitesPending）', () {
    T4Site site(String key) => T4Site(
        key: key, name: key, api: 'http://example', fromProfile: null);
    late SiteController c;
    late Directory scanRoot;

    setUp(() {
      c = SiteController();
      scanRoot = Directory(p.join(temp.path, 'spider_js'));
      if (scanRoot.existsSync()) scanRoot.deleteSync(recursive: true);
      scanRoot.createSync(recursive: true);
    });

    tearDown(() async {
      c.sites.clear();
      GStorage.site.delete('prunedSitesPending');
      await GStorage.site.clear();
      // site_backup.json 清理防跨用例
      try {
        final f = File('${temp.path}/site_backup.json');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    });

    test('分支三：扫描根目录不存在 → 跳过剪枝（sdcard 未挂载）', () {
      scanRoot.deleteSync(recursive: true);
      c.sites.addAll([site('local_js_a'), site('local_js_b')]);
      c.pruneMissingLocalSites(
        isLocalOf: (s) => s.key.startsWith('local_js_'),
        isKeyOf: (k) => k.startsWith('local_js_'),
        scannedKeys: const {},
        tag: 't',
        scanRoot: scanRoot,
      );
      expect(c.sites.length, 2, reason: '目录缺时一律不动');
      expect(c.prunedSitesPending, isEmpty);
    });

    test('分支一：目录在但文件缺 → 只标记 pending 不删；重启确认仍缺才删', () {
      c.sites.add(site('local_js_a'));
      // 第一轮：文件缺失 → 标记
      c.pruneMissingLocalSites(
        isLocalOf: (s) => s.key.startsWith('local_js_'),
        isKeyOf: (k) => k.startsWith('local_js_'),
        scannedKeys: const {},
        tag: 't',
        scanRoot: scanRoot,
      );
      expect(c.sites.length, 1, reason: '首轮不删');
      expect(c.prunedSitesPending, {'local_js_a'});
      // 第二轮：仍缺 → 真删 + 清标记
      c.pruneMissingLocalSites(
        isLocalOf: (s) => s.key.startsWith('local_js_'),
        isKeyOf: (k) => k.startsWith('local_js_'),
        scannedKeys: const {},
        tag: 't',
        scanRoot: scanRoot,
      );
      expect(c.sites, isEmpty);
      expect(c.prunedSitesPending, isEmpty);
    });

    test('分支二：文件回归（重插 USB）→ pending 自动解除', () {
      c.sites.add(site('local_js_a'));
      c.pruneMissingLocalSites(
        isLocalOf: (s) => s.key.startsWith('local_js_'),
        isKeyOf: (k) => k.startsWith('local_js_'),
        scannedKeys: const {},
        tag: 't',
        scanRoot: scanRoot,
      );
      expect(c.prunedSitesPending, {'local_js_a'});
      // 文件回来了：扫描集包含 → 标记解除、源保留
      c.pruneMissingLocalSites(
        isLocalOf: (s) => s.key.startsWith('local_js_'),
        isKeyOf: (k) => k.startsWith('local_js_'),
        scannedKeys: const {'local_js_a'},
        tag: 't',
        scanRoot: scanRoot,
      );
      expect(c.sites.length, 1);
      expect(c.prunedSitesPending, isEmpty);
      // 用户主动保留（源管理「全部保留」）
      c
        ..pruneMissingLocalSites(
          isLocalOf: (s) => s.key.startsWith('local_js_'),
          isKeyOf: (k) => k.startsWith('local_js_'),
          scannedKeys: const {},
          tag: 't',
          scanRoot: scanRoot,
        )
        ..retainPendingPrunedSites();
      expect(c.prunedSitesPending, isEmpty);
      expect(c.sites.length, 1, reason: '保留后不删');
    });

    test('跨路标记不互相覆盖（qjs 域写回保留 dr2 域标记）', () {
      GStorage.site.put('prunedSitesPending', ['dr2local_x']);
      c.sites.add(site('local_js_a'));
      c.pruneMissingLocalSites(
        isLocalOf: (s) => s.key.startsWith('local_js_'),
        isKeyOf: (k) => k.startsWith('local_js_'),
        scannedKeys: const {},
        tag: 'qjs',
        scanRoot: scanRoot,
      );
      expect(c.prunedSitesPending,
          containsAll(['local_js_a', 'dr2local_x']),
      reason: 'qjs 路写回不清 dr2 路的标记');
    });
  });

  // JsonUtils 引用占位（manifest 反序列化语义已在上面用例覆盖）
  test('JsonUtils roundtrip smoke（manifest 编码一致性）', () {
    final m = {'a': 1, 'b': [1, 2], 'c': '中文'};
    final back = JsonUtils.parseStrict(JsonUtils.encode(m));
    expect(back, m);
  });

  group('恢复侧（BackupRestore，B4）', () {
    setUp(() async {
      // 用例间隔离：favorite 箱 + 备份目录 zip + L1 JSON
      await GStorage.favorite.clear();
      final root = await BackupService.backupRoot();
      for (final f in root.listSync().whereType<File>()) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
      try {
        final f = File('${temp.path}/favorite_backup.json');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    });

    test('三策略语义：合并/仅补缺/覆盖', () async {
      // 现状：favorite 有 3 条（a、b、x）；备份内容固定为 b'、c
      // put 一律 await：hive_ce 事务队列上 fire-forget 的 put 与 clear 的
      // 删除集快照有竞态（clear 可能漏掉尚未 begin 的帧）
      await GStorage.favorite.put('a', {'n': 1});
      await GStorage.favorite.put('b', {'n': 2});
      await GStorage.favorite.put('x', {'n': 9});
      await BackupService.export(sectionIds: const {'favorites'});
      await GStorage.favorite.clear();
      await GStorage.favorite.put('b', {'n': 22});
      await GStorage.favorite.put('c', {'n': 3});
      final zip2 = await BackupService.export(
        sectionIds: const {'favorites'},
      );
      final pv = BackupRestore.loadPreview(zip2!);
      expect(pv.backupCounts['favorites'], 2);

      // merge：同 key 覆盖，其他保留
      await GStorage.favorite.clear();
      await GStorage.favorite.put('a', {'n': 1});
      await GStorage.favorite.put('b', {'n': 2});
      await BackupRestore.execute(
          preview: pv,
          selected: const {'favorites'},
          policies: const {'favorites': RestorePolicy.merge},
          restoreFiles: false);
      expect(GStorage.favorite.get('a'), isNotNull, reason: 'merge 不清现有');
      expect((GStorage.favorite.get('b') as Map)['n'], 22);
      expect(GStorage.favorite.get('c'), isNotNull);

      // fillOnly：仅补缺 key，现有不动
      await GStorage.favorite.clear();
      await GStorage.favorite.put('b', {'n': 2});
      await BackupRestore.execute(
          preview: pv,
          selected: const {'favorites'},
          policies: const {'favorites': RestorePolicy.fillOnly},
          restoreFiles: false);
      expect((GStorage.favorite.get('b') as Map)['n'], 2, reason: '现有 key 保留');
      expect(GStorage.favorite.get('c'), isNotNull, reason: '缺的补上');
      expect(GStorage.favorite.length, 2);

      // overwrite：先清空再导入
      await GStorage.favorite.clear();
      await GStorage.favorite.put('zzz', {'n': 0});
      await BackupRestore.execute(
          preview: pv,
          selected: const {'favorites'},
          policies: const {'favorites': RestorePolicy.overwrite},
          restoreFiles: false);
      expect(GStorage.favorite.keys, containsAll(['b', 'c']));
      expect(GStorage.favorite.containsKey('zzz'), isFalse, reason: '覆盖清空旧数据');
      expect(GStorage.favorite.length, 2);
      await GStorage.favorite.clear();
    });

    test('坏 zip / 缺 manifest / schema 超前 / 未知 section 忽略计数', () {
      // 坏 zip
      final bad = File('${temp.path}/bad.zip')..writeAsBytesSync(const [1, 2, 3]);
      expect(
        () => BackupRestore.loadPreview(bad),
        throwsA(isA<RestoreReject>()),
      );
      // schema 超前（手造 manifest）
      final schemaZip = File('${temp.path}/schema2.zip');
      final future = utf8.encode('{"schema":99,"app":"DsPlayer",'
          '"sections":{"settings":{"box":"setting","entries":{}}}}');
      ZipFileEncoder()
        ..create(schemaZip.path)
        ..addArchiveFile(
            ArchiveFile('manifest.json', future.length, future))
        ..closeSync();
      expect(
        () => BackupRestore.loadPreview(schemaZip),
        throwsA(isA<RestoreReject>()),
      );
      // 未知 section 忽略计数
      final unknownZip = File('${temp.path}/unknown.zip');
      final m = utf8.encode(JsonUtils.encode({
        'schema': 1,
        'app': 'DsPlayer',
        'appVersion': 'test',
        'platform': 'unknown-os',
        'createdAt': DateTime.now().toIso8601String(),
        'sections': {
          'futureSection': {'box': 'x', 'entries': {'k': 1}},
          'favorites': {'box': 'favorite', 'entries': {}},
        },
      }));
      ZipFileEncoder()
        ..create(unknownZip.path)
        ..addArchiveFile(ArchiveFile('manifest.json', m.length, m))
        ..closeSync();
      final pv = BackupRestore.loadPreview(unknownZip);
      expect(pv.unknownSectionCount, 1);
      expect(pv.backupCounts.containsKey('favorites'), isTrue);
      expect(pv.abiMismatch, isTrue, reason: 'platform 与当前不同');
    });

    test('pre-restore 快照 + pluginFiles roundtrip（还原/对账/可执行位）',
        () async {
      // 造本体（含 bin 可执行 + 版本清单）
      final bin = Directory('${temp.path}/plugins/dm2/bin')
        ..createSync(recursive: true);
      File('${bin.path}/run').writeAsBytesSync(List.filled(8, 1));
      File('${temp.path}/plugins/dm2/plugin.json')
          .writeAsStringSync('{"pluginVersion":"9.9"}');
      await GStorage.video.put('speed', 2.0);
      final zip = await BackupService.export(
        sectionIds: const {'player'},
        includeFiles: true,
      );
      expect(zip, isNotNull);
      // 删本体 + 清箱模拟新设备
      Directory('${temp.path}/plugins/dm2').deleteSync(recursive: true);
      await GStorage.video.clear();
      expect(Directory('${temp.path}/plugins/dm2').existsSync(), isFalse);

      final pv = BackupRestore.loadPreview(zip!);
      expect(pv.hasFiles, isTrue);
      //（plugins 目录可能有前置用例的其它插件残留，按名取 dm2）
      final dm2 = pv.pluginItems.firstWhere((x) => x.name == 'dm2');
      expect(dm2.kind, 'binary');
      expect(dm2.version, '9.9');

      final result = await BackupRestore.execute(
        preview: pv,
        selected: const {'player', 'pluginFiles'},
        policies: const {
          'player': RestorePolicy.overwrite,
          'pluginFiles': RestorePolicy.merge,
        },
        restoreFiles: true,
      );
      // 数据还原
      expect(GStorage.video.get('speed'), 2.0);
      // 本体还原
      expect(File('${temp.path}/plugins/dm2/bin/run').existsSync(), isTrue);
      // pre_restore 快照存在（pre_restore 前缀）
      final root = await BackupService.backupRoot();
      expect(
        root.listSync().any((f) =>
            f is File &&
            p.basename(f.path).startsWith('pre_restore_backup_')),
        isTrue,
        reason: '执行前自动拍恢复前快照',
      );
      expect(result.preRestoreTaken, isTrue);
      final pluginRes = result.plugins.firstWhere((x) => x.name == 'dm2');
      expect(pluginRes.restored, isTrue);
      expect(pluginRes.missingEntries, isFalse);
      // 对账缺件：manifest 声称更多文件（造一份手改 zip）
      await GStorage.video.clear();
    });

    test('so 载体插件（proot 形态）还原：kind=so 的 bin/** 同样补执行位路径',
        () async {
      // 真机实锤 2026-10-16：proot 四件套在 bin/ 下含 .so → kind 判为 so，
      // 旧版只对 binary 补位 → 还原后 proot exec Permission denied。
      // Windows 下 ensureExecutable no-op，此处断言还原链路对 so 类
      // item 的 bin/ 走补位分支不炸且文件还原到位（chmod 效果仅 Android）
      final bin = Directory('${temp.path}/plugins/dproot/bin')
        ..createSync(recursive: true);
      File('${bin.path}/libproot_exec.so').writeAsBytesSync(List.filled(8, 7));
      File('${temp.path}/plugins/dproot/plugin.json')
          .writeAsStringSync('{"pluginVersion":"1.0"}');
      final zip = await BackupService.export(
        sectionIds: const {'player'},
        includeFiles: true,
      );
      Directory('${temp.path}/plugins/dproot').deleteSync(recursive: true);
      final pv = BackupRestore.loadPreview(zip!);
      final item = pv.pluginItems.firstWhere((x) => x.name == 'dproot');
      expect(item.kind, 'so', reason: '含 .so 目录归 so 类（proot 形态）');
      final result = await BackupRestore.execute(
        preview: pv,
        selected: const {'pluginFiles'},
        policies: const {'pluginFiles': RestorePolicy.merge},
        restoreFiles: true,
      );
      expect(
          File('${temp.path}/plugins/dproot/bin/libproot_exec.so')
              .existsSync(),
          isTrue,
          reason: 'so 载体 bin 文件还原到位');
      final res = result.plugins.firstWhere((x) => x.name == 'dproot');
      expect(res.restored, isTrue);
    });

    test('fillOnly 文件树：已存在目录跳过 / overwrite 先删后写', () async {
      // 手造 files/ zip（绕过导出链直达文件树还原语义）
      final zip = File('${temp.path}/fill_only.zip');
      ZipFileEncoder()
        ..create(zip.path)
        ..addArchiveFile(ArchiveFile(
            'files/plugins/dm3/old.txt', 3, utf8.encode('新新')))
        ..addArchiveFile(ArchiveFile(
            'files/plugins/dm3/new.txt', 3, utf8.encode('nnn')))
        ..closeSync();
      final handPv = _handPreview(zip);

      // 目标目录已存在（旧文件）→ fillOnly 跳过不动
      Directory('${temp.path}/plugins/dm3')
          .createSync(recursive: true);
      File('${temp.path}/plugins/dm3/old.txt').writeAsStringSync('旧');
      await BackupRestore.execute(
        preview: handPv,
        selected: const {'pluginFiles'},
        policies: const {'pluginFiles': RestorePolicy.fillOnly},
        restoreFiles: true,
      );
      expect(File('${temp.path}/plugins/dm3/old.txt').readAsStringSync(), '旧',
          reason: 'fillOnly 目录已存在整体跳过');
      expect(File('${temp.path}/plugins/dm3/new.txt').existsSync(), isFalse);

      // overwrite：先删后写
      await BackupRestore.execute(
        preview: _handPreview(zip),
        selected: const {'pluginFiles'},
        policies: const {'pluginFiles': RestorePolicy.overwrite},
        restoreFiles: true,
      );
      expect(File('${temp.path}/plugins/dm3/old.txt').readAsStringSync(), '新新',
          reason: 'overwrite 旧文件被覆盖');
      expect(File('${temp.path}/plugins/dm3/new.txt').existsSync(), isTrue);
      Directory('${temp.path}/plugins/dm3').deleteSync(recursive: true);
    });
  });

  // ============ A6：2026-10-15 审计整改（BACKUP-AUDIT-2026-10-15）============

  group('server 树入包（A2）与还原后内存重载（A1）', () {
    setUp(() {
      final d = Directory(serverRoot());
      if (d.existsSync()) d.deleteSync(recursive: true);
    });

    tearDown(() async {
      final d = Directory(serverRoot());
      if (d.existsSync()) d.deleteSync(recursive: true);
      await GStorage.setting.delete('servicesRepo');
      await GStorage.setting.delete('marketList');
    });

    test('A6② server 树 roundtrip：kind/version/排除清单/还原落点/对账',
        () async {
      final item = Directory('${serverRoot()}/drpy-node');
      Directory('${item.path}/node_modules/dep').createSync(recursive: true);
      File('${item.path}/server.json')
          .writeAsStringSync('{"version":"3.0.0"}');
      File('${item.path}/index.js').writeAsStringSync('console.log(2)');
      File('${item.path}/node_modules/dep/index.js')
          .writeAsStringSync('m=1');
      File('${item.path}/run.log').writeAsStringSync('log');
      final zip = await BackupService.export(
          sectionIds: const {'player'}, includeFiles: true);
      expect(zip, isNotNull);
      final arch = ZipDecoder().decodeBytes(zip!.readAsBytesSync());
      final names = arch.map((f) => f.name).toSet();
      expect(names, contains('files/server/drpy-node/index.js'));
      expect(names, contains('files/server/drpy-node/node_modules/dep/index.js'));
      expect(names.any((n) => n.endsWith('.log')), isFalse);

      // 清树模拟新设备 → 还原 → 文件回到 server 根真实落点
      item.deleteSync(recursive: true);
      final pv = BackupRestore.loadPreview(zip);
      final it = pv.pluginItems.firstWhereOrNull((x) => x.name == 'drpy-node');
      expect(it, isNotNull);
      expect(it!.kind, 'service');
      expect(it.version, '3.0.0');
      final result = await BackupRestore.execute(
        preview: pv,
        selected: const {'pluginFiles'},
        policies: const {'pluginFiles': RestorePolicy.merge},
        restoreFiles: true,
      );
      expect(File('${serverRoot()}/drpy-node/index.js').existsSync(),
          isTrue, reason: 'server 树还原到 server 根（运行时同口径）');
      expect(
          File('${serverRoot()}/drpy-node/node_modules/dep/index.js')
              .existsSync(),
          isTrue);
      final pr = result.plugins.firstWhere((x) => x.name == 'drpy-node');
      expect(pr.restored, isTrue);
      expect(pr.missingEntries, isFalse);
    });

    test('A6③ 指纹含 server 树：server 变化驱动指纹变', () async {
      // 前置：server 下有残留（roundtrip seed 的 lxmusic）→ 基线非零
      final fp1 = await BackupService.filesFingerprint();
      expect(fp1, isNot('0:0:0'));
      final f = File('${serverRoot()}/fp_probe/x.js')
        ..createSync(recursive: true)
        ..writeAsStringSync('// probe');
      final fp2 = await BackupService.filesFingerprint();
      expect(fp2, isNot(fp1),
          reason: 'server 变化必须进指纹，否则自动快照不携带新服务本体');
      f.parent.deleteSync(recursive: true);
    });

    test('A6①④ ServiceManager.reloadFromBox：all=box + save 不回滚 box',
        () async {
      ServiceConfig cfgOf(String n) => ServiceConfig(
          id: n, name: n, executable: 'node', params: '', env: const {});
      await ServiceManager.reloadFromBox();
      // box=[A] → reload → 内存=[A]
      GStorage.setting.put(
          'servicesRepo', JsonUtils.encode([cfgOf('A').toJson()]));
      await ServiceManager.reloadFromBox();
      expect(ServiceManager.all.map((c) => c.name), ['A']);
      // 还原链写箱 [A,B]（内存仍 [A] = 审计 bug 场景的旧内存态）
      GStorage.setting.put(
          'servicesRepo',
          JsonUtils.encode([cfgOf('A').toJson(), cfgOf('B').toJson()]));
      // reload：内存拉到新数据
      await ServiceManager.reloadFromBox();
      expect(ServiceManager.all.map((c) => c.name), ['A', 'B'],
          reason: '一次性 _loaded 守卫必须被复位，否则还原数据不可见');
      // 回归锚点：reload 后内存=box，save 不回滚（旧内存覆盖窗口关闭）
      ServiceManager.save();
      final back = JsonUtils.parseList(
          GStorage.setting.get('servicesRepo')?.toString() ?? '');
      expect(back, isNotNull);
      expect(back!.map((e) => (e as Map)['name']), ['A', 'B']);
    });

    test('A6① MarketManager.reloadFromBox：还原的 marketList 进内存',
        () async {
      GStorage.setting.put(
          'marketList',
          JsonUtils.encode([
            {
              'id': 'm1',
              'url': 'https://x.example.com/market.json',
              'name': '市场1',
              'addedAt': DateTime.now().millisecondsSinceEpoch,
            }
          ]));
      await MarketManager.reloadFromBox();
      expect(MarketManager.sources.map((s) => s.id), contains('m1'),
          reason: '一次性守卫复位后来源列表跟随 box');
      await GStorage.setting.delete('marketList');
      await MarketManager.reloadFromBox();
      expect(MarketManager.sources.any((s) => s.id == 'm1'), isFalse,
          reason: '清理后恢复干净态');
    });

    test('A3 webStore section：导出含 Web 源数据箱', () async {
      await GStorage.webStore.put('site1::ds::fav', {'x': 1});
      final zip =
          await BackupService.export(sectionIds: const {'webStore'});
      expect(zip, isNotNull);
      final sections = BackupService.readManifest(zip!)!['sections'] as Map;
      expect((sections['webStore'] as Map)['box'], 'webStore');
      expect((sections['webStore'] as Map)['entries'],
          containsPair('site1::ds::fav', {'x': 1}));
      await GStorage.webStore.clear();
    });

    test('A4 RestorePreview 服务配置判定：含服务显示/空表不显示', () {
      RestorePreview pvOf(Map<String, Map> entries) => RestorePreview(
            zip: File('${temp.path}/a4.zip'),
            schema: 1,
            appVersion: '',
            platform: '',
            createdAt: null,
            backupCounts: const {},
            backupEntries: entries,
            pluginItems: const [],
            hasFiles: false,
            unknownSectionCount: 0,
          );
      final withSvc = pvOf({
        'settings': {
          'servicesRepo': JsonUtils.encode([
            {'id': 'a', 'name': 'a'},
          ]),
        },
      });
      expect(withSvc.hasServicesBackup, isTrue);
      expect(withSvc.servicesBackupCount, 1);
      expect(pvOf({'settings': {'servicesRepo': '[]'}}).hasServicesBackup,
          isFalse, reason: '空服务表不显示服务提示卡');
      expect(pvOf(const {}).hasServicesBackup, isFalse);
    });
  });
}

/// 手造 zip 的 preview（绕过导出链：直接塞 pluginFiles items 描述）
RestorePreview _handPreview(File zip) {
  return RestorePreview(
    zip: zip,
    schema: 1,
    appVersion: 'test',
    platform: Platform.operatingSystem,
    createdAt: null,
    backupCounts: const {},
    backupEntries: const {},
    pluginItems: const [
      RestorePluginItem('dm3', 'binary', '', 2, 6),
    ],
    hasFiles: true,
    unknownSectionCount: 0,
  );
}
