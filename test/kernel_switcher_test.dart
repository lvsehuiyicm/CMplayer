import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'helpers/fake_player_kernel.dart';
import 'helpers/test_env.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/services/player/kernel_switcher.dart';
import 'package:ds_player/services/player/kernel_bridge.dart';
import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';

/// 内核无缝切换流程单测（docs/player/CONTROL-BAR-UNIFY-DESIGN.md §4.2 P3）：
/// 守卫 / Pref 写回（D2）/ 失败回退（复活原内核原位续播）。
String get rawPref => GStorage.setting.get(SettingBoxKey.playerKernel) ?? '';

void main() {
  setUpAll(initTestEnv);

  setUp(() async {
    // 每用例从干净基线开始
    await resetAllBoxes();
    KernelSwitcher.mpvLoadCheck = () async => null;
    KernelSwitcher.notify = (_) {};
  });

  tearDown(() {
    KernelSwitcher.mpvLoadCheck = KernelPluginManager.ensureMpvLoaded;
    KernelSwitcher.ijkLoadCheck = KernelBridgeManager.ensureBridgeLoaded;
    KernelSwitcher.notify = SmartDialog.showToast;
  });

  test('IJK 加载守卫拒绝：toast 原因且不写 Pref、不建内核', () async {
    final toasts = <String>[];
    KernelSwitcher.notify = toasts.add;
    addTearDown(() => KernelSwitcher.notify = (m) {});
    KernelSwitcher.ijkLoadCheck = () async => 'IJK 内核加载失败：模拟失败';
    addTearDown(() => KernelSwitcher.ijkLoadCheck =
        KernelBridgeManager.ensureBridgeLoaded);
    await GStorage.setting.put(SettingBoxKey.playerKernel, 'exo');
    await KernelSwitcher.switchKernel(
      current: FakeKernel('exo'),
      target: KernelId.ijk,
      currentKey: KernelId.exo,
      create: (_) async => throw StateError('不应创建'),
      resume: (_) async {},
    );
    expect(toasts, contains('IJK 内核加载失败：模拟失败'));
    expect(rawPref, 'exo', reason: '守卫拒绝后不写 Pref');
  });

  test('目标 == 当前设置：no-op（不写 Pref、不建新内核）', () async {
    await GStorage.setting.put(SettingBoxKey.playerKernel, 'exo');
    var created = 0;
    await KernelSwitcher.switchKernel(
      current: FakeKernel('exo'),
      target: KernelId.exo,
      currentKey: KernelId.exo,
      create: (_) => throw StateError('不应创建'),
      resume: (_) => throw StateError('不应续播'),
    );
    expect(created, 0);
    expect(rawPref, 'exo');
  });

  test('成功切换：停旧 → 写回 Pref（D2）→ resume 收到新实例', () async {
    await GStorage.setting.put(SettingBoxKey.playerKernel, 'exo');
    final old = FakeKernel('exo');
    FakeKernel? resumedWith;
    await KernelSwitcher.switchKernel(
      current: old,
      target: KernelId.mpv,
      currentKey: KernelId.exo,
      create: (key) async => FakeKernel(key.name),
      resume: (fresh) async {
        resumedWith = fresh as FakeKernel;
        resumedWith!.resumeCalls++;
      },
    );
    expect(rawPref, 'mpv');
    expect(old.pauseCalls, 1);
    expect(old.releaseCalls, 1);
    expect(resumedWith?.kernelKey, 'mpv');
    expect(resumedWith?.resumeCalls, 1);
  });

  test('resume 失败：回滚 Pref 并按原内核复活续播', () async {
    await GStorage.setting.put(SettingBoxKey.playerKernel, 'exo');
    final old = FakeKernel('exo');
    final createdKeys = <KernelId>[];
    var resumeCalls = 0;
    await KernelSwitcher.switchKernel(
      current: old,
      target: KernelId.mpv,
      currentKey: KernelId.exo,
      create: (key) async {
        createdKeys.add(key);
        return FakeKernel(key.name);
      },
      resume: (fresh) async {
        resumeCalls++;
        if (resumeCalls == 1) {
          // 新内核续播失败（如 setDataSource 异常）
          throw StateError('fresh resume failed');
        }
        (fresh as FakeKernel).resumeCalls++;
      },
    );
    expect(createdKeys, [KernelId.mpv, KernelId.exo],
        reason: '回退时按原内核 key 复活');
    expect(rawPref, 'exo', reason: '持久化回滚（D2）');
    expect(resumeCalls, 2);
    expect(old.releaseCalls, 1);
  });
}

