// parser_manage 测试族共享 fixture（T5 拆自 parser_manage_test.dart）：
// 环境初始化 + 用例间清场 + newManager 构造器。
// ignore_for_file: cascade_invocations
import 'package:ds_player/services/t4/parse_manager.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_env.dart';

/// 环境初始化（进程级一次）+ 用例间清场（每用例调用）
Future<void> parserTestSetup() async {
  await initTestEnv();
}

Future<void> parserTestReset() async {
  // 用例间隔离（同进程共享 Hive box）
  await GStorage.setting.delete(SettingBoxKey.parsers);
  await GStorage.setting.delete(SettingBoxKey.parserLastSelected);
  // 内置解析播种默认视为已播，避免 2.2.63 播种污染既有用例的
  // 列表长度断言；播种本身由专用用例删标记后单独验。
  await GStorage.setting.put(SettingBoxKey.builtinParsersSeeded, true);
  await GStorage.site.clear();
}

ParseManager newManager() {
  final m = ParseManager();
  m.onInit();
  return m;
}
