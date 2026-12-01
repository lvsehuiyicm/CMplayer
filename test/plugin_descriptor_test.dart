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
    test('arm64 进程：mpv（arm64+x86_64）与 arm64-only 插件均支持', () {
      DeviceAbis.versionSource =
          () => '3.47.2 (stable) on "android_arm64"';
      expect(DeviceAbis.supported(MpvPluginDescriptor.id.supportedAbis), isTrue);
      expect(DeviceAbis.supported(QjsPluginDescriptor.id.supportedAbis), isTrue);
    });

    test('arm32 进程：qjs 支持（v7a 补位包），mpv 等 arm64-only 不支持'
        '（MPV 回退 Exo 的前提）', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "android_arm"';
      expect(DeviceAbis.supported(MpvPluginDescriptor.id.supportedAbis), isFalse);
      // qjs 双架构（2026-10-14，MARKET-ABI-ADAPT-DESIGN §七）：qjs-arm32
      // 补位包上架后 32 位壳可用（列表按条目 abis 区分 arm64/v7a 包）
      expect(DeviceAbis.supported(QjsPluginDescriptor.id.supportedAbis), isTrue);
    });

    test('x86_64 进程：仅 mpv 支持（唯一 ABI 例外）', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "android_x64"';
      expect(DeviceAbis.supported(MpvPluginDescriptor.id.supportedAbis), isTrue);
      expect(DeviceAbis.supported(QjsPluginDescriptor.id.supportedAbis), isFalse);
    });

    test('进程 ABI 未知（桌面）放行', () {
      DeviceAbis.versionSource = () => '3.47.2 (stable) on "windows_x64"';
      expect(DeviceAbis.supported(QjsPluginDescriptor.id.supportedAbis), isTrue);
    });
  });

  group('插件身份注册表', () {
    test('包名统一命名空间 + 唯一性', () {
      final pkgs = PluginDescriptors.all.map((d) => d.package).toSet();
      expect(pkgs.length, PluginDescriptors.all.length);
      for (final d in PluginDescriptors.all) {
        expect(d.package, startsWith('com.dsplayer.plugin.'),
            reason: '${d.displayName} 包名必须在插件命名空间内');
      }
    });

    test('ABI 矩阵基线：qjs 双架构（arm64+v7a），mpv 唯一 +x86_64，其余 arm64-only',
        () {
      expect(MpvPluginDescriptor.id.supportedAbis,
          {'arm64-v8a', 'x86_64'});
      // qjs 双架构（2026-10-14，MARKET-ABI-ADAPT-DESIGN §七，qjs-arm32 上架）
      expect(QjsPluginDescriptor.id.supportedAbis,
          {'arm64-v8a', 'armeabi-v7a'});
      expect(PythonPluginDescriptor.id.supportedAbis, {'arm64-v8a'});
      expect(bundlePluginIdentity.supportedAbis, isEmpty);
    });

    test('files 目录与 so 载体一致性：无 files 通道的插件无 so 目录语义', () {
      expect(MpvPluginDescriptor.id.soName, 'libmpv.so');
      expect(PythonPluginDescriptor.id.filesDir, isNull,
          reason: 'py 引擎 installMode=apk，无 files 导入通道');
    });
  });
}
