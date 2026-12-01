import 'dart:async' show FutureOr;
import 'dart:io'
    show ContentType, Directory, FileSystemException, HttpServer, HttpRequest;

import 'package:ds_player/http/init.dart';
import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/history_backup.dart';
import 'package:ds_player/utils/path_utils.dart';
import 'package:ds_player/utils/site_backup.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

/// 单测公共环境：临时目录 Hive + T4Request（幂等，供多个测试文件复用）
bool _initialized = false;

Future<void> initTestEnv() async {
  if (_initialized) return;
  _initialized = true;
  Get.testMode = true;
  final dir = await Directory.systemTemp.createTemp('dsplayer_test');
  // path_utils 的 late final，进程内仅赋值一次
  appSupportDirPath = dir.path;
  await GStorage.init();
  T4Request.init();
}

/// 用例间隔离：清空给定 box（语义等同空箱，不删不建文件——per-test
/// createTemp + GStorage.init 的等价替代，AGILE-FOUNDATION-PLAN T3）。
/// L1 备份 JSON 同步清理：box 空 + 备份在 = SiteController 等启动链的
/// 还原触发条件，不清则上一用例数据经备份「复活」进下一用例。
/// 合法名 = GStorage 的 7 个静态 box 字段名。
Future<void> resetBoxes(List<String> names) async {
  final all = {
    'setting': GStorage.setting,
    'localCache': GStorage.localCache,
    'historyWord': GStorage.historyWord,
    'video': GStorage.video,
    'site': GStorage.site,
    'history': GStorage.history,
    'favorite': GStorage.favorite,
  };
  await Future.wait([for (final n in names) all[n]!.clear()]);
  // L1 备份同步作废（discard = 删文件 + 置位令排队快照跳过）：box 空 +
  // 备份在 = 启动链还原触发条件；且 fire-forget 的排队快照可能在删文件
  // 之后才落盘——同步删文件挡不住它，必须走 discard 语义
  for (final n in names) {
    switch (n) {
      case 'site':
        SiteBackup.discard();
      case 'history':
        HistoryBackup.discard();
      default:
        BoxBackups.byName(n)?.discard();
    }
  }
  // **必须等排空**（2026-10-22 定位的 flaky 根因，约 1/10 概率）：
  // discard 把「删文件」排进了各自的串行队列尾巴（清掉已越过 _discarded
  // 检查、正在写盘的那一份）。不 await 的话，下一个用例的
  // `SiteController.onInit()` → `_restoreFromBackupIfNeeded()` 会**同步**
  // 读备份文件，此时尾巴删除还没跑 → 读到刚被删掉的旧快照 → 整箱复活
  // （实测日志 `[site] site box 为空，已从 JSON 备份恢复 N 项配置`）。
  await Future.wait([
    SiteBackup.flush(),
    HistoryBackup.flush(),
    for (final n in names) ?BoxBackups.byName(n)?.flush(),
  ]);
}

/// 全 box 清空（判断本用例碰哪些 box 困难时的保守选项；空箱 clear 近零成本）。
/// GStorage.clear() 已随 G1 死代码清理删除，这里逐箱展开（语义不变）
Future<void> resetAllBoxes() => resetBoxes(const [
      'setting',
      'localCache',
      'historyWord',
      'video',
      'site',
      'history',
      'favorite',
      'novelShelf',
      'musicFav',
      'musicLocal',
    ]);

/// Windows 下删测试临时目录的 best-effort 退避重试：Hive.close() 的 Future
/// 完成后句柄释放仍可能未收尾，立即删会偶发 errno 32（进程占用）炸
/// tearDownAll（2026-12-01 CI 实证，site_trash_test）。~2s 内重试；仍占用
/// 则放弃——临时目录在系统临时区自然清理，别让清理环节误杀整组测试结果。
Future<void> deleteTempDirBestEffort(Directory dir) async {
  for (var i = 0; i < 10; i++) {
    try {
      dir.deleteSync(recursive: true);
      return;
    } on FileSystemException {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }
}

/// 起 mock HTTP 服务（随机端口，T3 收敛 7 处手写 HttpServer.bind 模式）：
/// [routes] 按 path 精确匹配，返回响应体字符串；[fallback] 兜底未命中路径。
/// 自动注册 tearDown 关闭。返回 (server, base)。
Future<(HttpServer, String)> spawnMockServer(
  Map<String, FutureOr<String> Function(HttpRequest req)> routes, {
  FutureOr<String> Function(HttpRequest req)? fallback,
}) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    try {
      final handler = routes[req.uri.path] ?? fallback;
      if (handler == null) {
        req.response.statusCode = 404;
      } else {
        final body = await handler(req);
        req.response.headers.contentType =
            ContentType('application', 'json', charset: 'utf-8');
        req.response.write(body);
      }
      await req.response.close();
    } catch (_) {
      req.response.statusCode = 500;
      await req.response.close();
    }
  });
  tearDown(server.close);
  return (server, 'http://127.0.0.1:${server.port}');
}
