import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:flutter_test/flutter_test.dart';

/// 本地测试身份：arm64-only 默认矩阵（与已删的 py 插件身份同构）——
/// Stage 5d 起 py 引擎内置，不再有 PythonPluginDescriptor，ABI 门控
/// 测试改用此本地身份。
const _arm64Only = PluginIdentity(
  package: 'com.zhulong.plugin.test',
  displayName: '测试插件',
);

void main() {
  group('DeviceAbis.abiFromVersion', () {
    test('Android 各进程 ABI 映射', () {
      expect(
        DeviceAbis.abiFromVersion(
            '3.47.2 (stable) (abc) on "android_arm64"'),
        'arm64-v8a',
      );
      expect(
        DeviceAbis.abiFromVersion(
            '3.47.2 (stable) (abc) on "android_arm"'),
        'armeabi-v7a',
      );
      expect(
        DeviceAbis.abiFromVersion(
            '3.47.2 (stable) (abc) on "android_x64"'),
        'x86_64',
      );
    });

    test('非 Android 返回 null（桌面不受 ABI 门控）', () {
      expect(
        DeviceAbis.abiFromVersion(
            '3.47.2 (stable) (abc) on "windows_x64"'),
        isNull,
      );
    });
  });

  group('DeviceAbis.supported（进程 ABI ∈ 插件支持矩阵）', () {
    test('arm64 进程：arm64-only 插件均支持', () {
      DeviceAbis.versionSource =
          () => '3.47.2 (stable) on "android_arm64"';
      expect(DeviceAbis.supported(_arm64Only.supportedAbis), isTrue);
    });

    test('arm32 进程：arm64-only 插件不支持（MPV 回退 Exo 的前提同理）', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "android_arm"';
      expect(DeviceAbis.supported(_arm64Only.supportedAbis), isFalse);
    });

    test('x86_64 进程：arm64-only 插件不支持', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "android_x64"';
      expect(DeviceAbis.supported(_arm64Only.supportedAbis), isFalse);
    });

    test('进程 ABI 未知（桌面）放行', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "windows_x64"';
      expect(DeviceAbis.supported(_arm64Only.supportedAbis), isTrue);
    });
  });

  group('插件身份注册表', () {
    test('包名统一命名空间 + 唯一性', () {
      final pkgs = PluginDescriptors.all.map((d) => d.package).toSet();
      expect(pkgs.length, PluginDescriptors.all.length);
      for (final d in PluginDescriptors.all) {
        // 插件 APK 包名在 com.zhulong.plugin.* 命名空间；binary 是类别身份
        //（com.dsplayer.plugin.binary），两者都算合法
        expect(
          d.package.startsWith('com.zhulong.plugin.') ||
              d.package == 'com.dsplayer.plugin.binary',
          isTrue,
          reason: '${d.displayName} 包名不在插件命名空间内',
        );
      }
    });

    test('ABI 矩阵基线：剩余插件均为 arm64-only 或不限，binary 不限', () {
      for (final d in PluginDescriptors.all) {
        expect(
          d.supportedAbis.isEmpty || d.supportedAbis == {'arm64-v8a'},
          isTrue,
          reason: '${d.displayName} 的 ABI 矩阵不在基线内',
        );
      }
      expect(_arm64Only.supportedAbis, {'arm64-v8a'});
      expect(bundlePluginIdentity.supportedAbis, isEmpty);
    });

    test('files 目录与 so 载体一致性：无 files 通道的插件无 so 目录语义', () {
      expect(_arm64Only.filesDir, isNull,
          reason: 'arm64-only 默认身份无 files 导入通道');
    });
  });
}
