// 四箱 L1 防损通用层检查（lib/utils/box_backup.dart，G2）。
// 场景 = hive_ce 静默清空（强杀撞写盘）后整箱还原；范式照 history_backup_test。
// 覆盖：拍/空箱不拍/discard 闭环/节流/saveNow 绕节流/snapshotEmpty 特例/
// extra 附带键/rescue 子目录不干扰开箱。
import 'dart:io';

import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory temp;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('dsplayer_boxbak_test');
    await GStorage.init(dir: temp.path);
  });

  tearDownAll(() async {
    await Hive.close();
    await temp.delete(recursive: true).catchError((_) => temp);
  });

  test('拍快照→整箱清空→还原；discard 后不复活；再写再拍恢复工作', () async {
    final bak = BoxBackup('favorite');
    expect(bak.restoreIfNeeded(), 0); // 无备份时不动作

    GStorage.favorite.put('a', {'name': 'A'});
    GStorage.favorite.put('b', {'name': 'B'});
    bak.saveNow();
    await bak.flush();
    expect(bak.loadEntries(), isNotNull);

    // 模拟 hive_ce 静默清空 → 整箱还原
    await GStorage.favorite.clear();
    expect(bak.restoreIfNeeded(), 2);
    expect((GStorage.favorite.get('a') as Map)['name'], 'A');

    // 用户清空语义：discard 后 restore 不复活
    await GStorage.favorite.clear();
    bak.discard();
    expect(bak.restoreIfNeeded(), 0);
    expect(GStorage.favorite.isEmpty, isTrue);

    // discard 后再写（用户重新收藏）→ 快照恢复工作
    GStorage.favorite.put('c', {'name': 'C'});
    bak.saveNow();
    await bak.flush();
    await GStorage.favorite.clear();
    expect(bak.restoreIfNeeded(), 1);
  });

  test('空箱不拍（默认）：空箱 save 不落文件，旧备份保留', () async {
    final bak = BoxBackup('history');
    // 先造一份有效备份
    GStorage.history.put('t1', {'title': 'X'});
    bak.saveNow();
    await bak.flush();
    final f = File('${temp.path}/history_backup.json');
    expect(f.existsSync(), isTrue);

    // 清空后再拍：空箱不落盘，备份文件保留旧内容（供损坏恢复）
    await GStorage.history.clear();
    bak.saveNow();
    await bak.flush();
    expect(f.existsSync(), isTrue);
    await GStorage.history.clear();
    expect(bak.restoreIfNeeded(), 1, reason: '空箱拍被跳过，旧备份仍可还原');
  });

  test('snapshotEmpty 特例（SiteBackup 语义）：空箱也拍空备份防复活', () async {
    final bak = BoxBackup('video', snapshotEmpty: true);
    GStorage.video.put('speed', 2.0);
    bak.saveNow();
    await bak.flush();
    // 清空（用户主动删光）→ 拍空 → 下次 restore 无可还原（防复活闭环）
    await GStorage.video.clear();
    bak.saveNow();
    await bak.flush();
    expect(bak.restoreIfNeeded(), 0);
  });

  test('节流：窗口内 save 跳过，saveNow 无条件；窗口过后恢复', () async {
    final bak = BoxBackup('historyWord', throttle: const Duration(milliseconds: 300));
    GStorage.historyWord.put('w1', '旧');
    bak.save();
    await bak.flush();
    // 窗口内改数据再 save：被节流跳过，备份仍是旧值
    GStorage.historyWord.put('w1', '新');
    bak.save();
    await bak.flush();
    expect((bak.loadEntries()!['w1']), '旧');
    // saveNow 绕节流：立即拍到新值
    bak.saveNow();
    await bak.flush();
    expect((bak.loadEntries()!['w1']), '新');
    // 窗口过后 save 恢复生效
    GStorage.historyWord.put('w1', '更旧');
    await Future<void>.delayed(const Duration(milliseconds: 350));
    bak.save();
    await bak.flush();
    expect((bak.loadEntries()!['w1']), '更旧');
    await GStorage.historyWord.clear();
  });

  test('extra 附带键随 payload 顶层持久化（SiteBackup customLiveUrl 同款）', () async {
    final bak = BoxBackup(
      'localCache',
      extra: () => {'customLiveUrl': 'http://live.example/x.m3u'},
    );
    GStorage.localCache.put('bk1', {'title': '书'});
    bak.saveNow();
    await bak.flush();
    final raw = bak.loadRaw();
    expect(raw, isNotNull);
    expect(raw!['customLiveUrl'], 'http://live.example/x.m3u');
    expect((raw['entries'] as Map)['bk1'], isNotNull);
    await GStorage.localCache.clear();
  });

  test('rescue 子目录存在不干扰开箱（G1 rescue 残留兼容）', () async {
    // 模拟 G1 三开 rescue 路径留下的 hive/<name>.rescue/ 目录：
    // 目录名带后缀不会被当成 box 文件，init/open 正常
    final rescueDir = Directory('${temp.path}/hive/setting.rescue')
      ..createSync(recursive: true);
    File('${rescueDir.path}/setting.hive.rescue-1790000000000')
        .writeAsBytesSync(const [1, 2, 3]);
    await Hive.close();
    await GStorage.init(dir: temp.path); // 重开不受影响
    expect(GStorage.setting.isEmpty, isTrue);
    expect(rescueDir.existsSync(), isTrue); // 现场保留
  });
}
