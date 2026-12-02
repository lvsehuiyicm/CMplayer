import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:flutter_test/flutter_test.dart';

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
      expect(DeviceAbis.supported(IjkPluginDescriptor.id.supportedAbis), isTrue);
      expect(
          DeviceAbis.supported(FfmpegPluginDescriptor.id.supportedAbis), isTrue);
    });

    test('arm32 进程：arm64-only 插件不支持（MPV 回退 Exo 的前提同理）', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "android_arm"';
      expect(
          DeviceAbis.supported(IjkPluginDescriptor.id.supportedAbis), isFalse);
    });

    test('x86_64 进程：arm64-only 插件不支持', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "android_x64"';
      expect(
          DeviceAbis.supported(IjkPluginDescriptor.id.supportedAbis), isFalse);
    });

    test('进程 ABI 未知（桌面）放行', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "windows_x64"';
      expect(DeviceAbis.supported(IjkPluginDescriptor.id.supportedAbis), isTrue);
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

    test('ABI 矩阵基线：剩余插件均为 arm64-only，binary 不限', () {
      expect(IjkPluginDescriptor.id.supportedAbis, {'arm64-v8a'});
      expect(FfmpegPluginDescriptor.id.supportedAbis, {'arm64-v8a'});
      expect(PythonPluginDescriptor.id.supportedAbis, {'arm64-v8a'});
      expect(bundlePluginIdentity.supportedAbis, isEmpty);
    });

    test('files 目录与 so 载体一致性：无 files 通道的插件无 so 目录语义', () {
      expect(IjkPluginDescriptor.id.soName, 'libijkplayer.so');
      expect(PythonPluginDescriptor.id.filesDir, isNull,
          reason: 'py 引擎 installMode=apk，无 files 导入通道');
    });
  });
}
