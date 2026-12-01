import 'dart:io' show Platform;

import 'package:ds_player/services/agent/agent_ui_manager.dart';
import 'package:ds_player/services/player/kernel_bridge.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/services/plugin_center.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';

/// 插件身份常量（编译期 const）：包名 / so 名 / files 目录 / 展示名 /
/// ABI 支持矩阵的**单一事实源**（原散落 10+ 处的裸字符串收敛于此，
/// docs/infra/REUSE-AUDIT.md §C1/C2/M4）。调用点以 `<Descriptor>.id.package`
/// 等 const 引用，保持编译期常量语义。
class PluginIdentity {
  /// 插件 APK 包名（com.zhulong.plugin.*）
  final String package;

  /// 标志性 so 名（APK 探测校验与 files 导入落盘的依据）；null = 无 so 载体
  final String? soName;

  /// files 导入通道的子目录名（PluginCenter.filesPluginDir(plugin:)）；
  /// null = 不支持 files 导入通道（如 py 引擎 installMode=apk）
  final String? filesDir;

  final String displayName;

  /// 支持的**进程 ABI** 集（dlopen 匹配基准是宿主进程 ABI，不是设备 abilist）。
  /// 基线矩阵（2026-09-14 拍板）：插件体系仅保 arm64-v8a，唯一例外 mpv 追加
  /// x86_64（模拟器原生 x86_64 进程播放测试）；空集 = 不限（纯资源/安装器壳）。
  final Set<String> supportedAbis;

  /// 市场条目 id（官方市场 market.json 条目短名）。null = 无市场条目
  ///（descriptorIdOf 回退返回完整包名）。**新增内置插件必须在此声明**——
  /// 漏声明则市场 UI 恒判「未安装」（probeLocal 结果按此 id 匹配条目；
  /// ijk 实锤：物理已装、探测正常，仅 id 对不上）。
  final String? marketId;

  const PluginIdentity({
    required this.package,
    this.soName,
    this.filesDir,
    required this.displayName,
    this.supportedAbis = const {'arm64-v8a'},
    this.marketId,
  });
}

/// 当前 Flutter 进程 ABI 探测（可注入 [versionSource] 便于单测）。
class DeviceAbis {
  DeviceAbis._();

  /// Platform.version 源（测试替换）
  static String Function() versionSource = () => Platform.version;

  /// 当前进程 ABI；非 Android 返回 null（桌面不受 ABI 门控）。
  static String? processAbi() => abiFromVersion(versionSource());

  /// Platform.version 中的进程 ABI 解析。Android 形如
  /// `… on "android_arm64"`（VM 构建目标 = 进程 ABI）。
  static String? abiFromVersion(String version) {
    if (!version.contains('android')) return null;
    if (version.contains('arm64')) return 'arm64-v8a';
    if (RegExp(r'arm(?!64)').hasMatch(version)) return 'armeabi-v7a';
    if (version.contains('x64') || version.contains('x86_64')) {
      return 'x86_64';
    }
    return null;
  }

  /// 进程 ABI 是否被 [supported] 覆盖（空集 = 不限；进程 ABI 未知 = 放行）。
  static bool supported(Set<String> supported) {
    final abi = processAbi();
    if (abi == null) return true;
    return supported.isEmpty || supported.contains(abi);
  }

  /// 不支持时的诊断文案（插件中心降级卡 / 内核回退 toast 共用口径）
  static String unsupportedReason(Set<String> supported) {
    final abi = processAbi() ?? '未知架构';
    return '当前设备架构（$abi）不受该插件支持'
        '${supported.isEmpty ? '' : '（需要 ${supported.join('/')}）'}';
  }
}

/// 插件探测结果（APK + files 双通道 + ABI 门控，插件中心卡片统一消费）
class PluginStatus {
  final bool apkInstalled;
  final bool filesInstalled;

  /// APK 通道元数据（libDir/versionName/pluginVersion/componentVersion…）
  final Map<String, dynamic>? apkMeta;

  /// files 通道随包元数据（无 plugin.json 时为空 [PluginMeta]）
  final PluginMeta filesMeta;

  /// 当前进程 ABI 是否在插件支持矩阵内（桌面/未知架构恒 true）
  final bool abiSupported;

  /// **APK 已装但签名未获信任**（2026-10-22 插件劫持防护）。
  ///
  /// 语义：包装着、元数据读得到，但加载会被 [PluginTrust] 拒（既非官方签名、
  /// 也没经过本应用装机记录）。三方插件包/自编译包/文件管理器直装的包会落到
  /// 这里——卡片要显示「签名未信任」并给「信任并启用」出口，**不能**报成
  /// 「未安装」（那会让用户以为装失败了，反复重装）。
  final bool apkUntrusted;

  const PluginStatus({
    this.apkInstalled = false,
    this.filesInstalled = false,
    this.apkMeta,
    this.filesMeta = const PluginMeta(),
    this.abiSupported = true,
    this.apkUntrusted = false,
  });

  /// 「装了」（含不可信态）：卡片据此决定是否显示卸载/信任按钮
  bool get installed => apkInstalled || filesInstalled || apkUntrusted;

  /// 可直接使用（files 通道不受 APK 签名约束，故任一可用即可）
  bool get usable => apkInstalled || filesInstalled;
}

/// 统一插件抽象：身份常量 + 探测/失效/卸载。五个 Manager 的对外能力经
/// 各自 Descriptor 收敛后供插件中心遍历消费（docs/infra/REUSE-AUDIT.md §B1/B2）。
abstract class PluginDescriptor {
  const PluginDescriptor();

  PluginIdentity get identity;

  String get package => identity.package;
  String? get soName => identity.soName;
  String? get filesDir => identity.filesDir;
  String get displayName => identity.displayName;
  /// 市场条目短 id（内置插件必填——probeLocal/插件卡置顶锚共用；历史
  /// 已下架条目为 null）
  String? get marketId => identity.marketId;
  Set<String> get supportedAbis => identity.supportedAbis;

  /// 探测双通道安装状态 + ABI 门控
  Future<PluginStatus> probe();

  /// APK 侧探测 + 签名信任判定的组合（2026-10-22 插件劫持防护的 UI 侧）。
  ///
  /// **为什么必须成对**：原生 `queryNativeLibDir` 对「签名未信任」返回 null
  /// ——那是加载路径的安全门（不返回 libDir 就不会被 dlopen）。但单看它会把
  /// 「装了但不可信」报成「未安装」，用户以为装失败、反复重装。
  ///
  /// [info] 非空 = 可信且可用；[untrusted] = 装着但需用户授权。
  Future<({Map<String, dynamic>? info, bool untrusted})> probeApk(
    String pkg,
    String lib,
  ) async {
    final info = await KernelPluginManager.queryPluginInfoOf(pkg, lib: lib);
    if (info != null) return (info: info, untrusted: false);
    final st = await KernelPluginManager.pluginTrustState(pkg);
    return (info: null, untrusted: st?.verdict == 'foreign');
  }

  /// 失效探测缓存（装/卸插件后「重新检测」用；无缓存的实现为空操作）
  void invalidate();

  /// 跳系统卸载确认页移除插件 APK。返回 null=已跳转，否则为错误/不支持文案。
  Future<String?> requestUninstallApk() async => '该插件不支持应用内卸载';

  /// 是否有启用/停用开关（统一卡片头部开关位；2026-09-14 统一卡片）
  bool get hasToggle => true;

  /// 是否支持「固化并卸载」（APK 组件复制到应用内目录后跳系统卸载；
  /// 纯资源壳/仅 APK 直装的插件不支持）
  bool get supportsSolidify => false;

  /// 是否可被插件整合包一键安装（binary 插件走 zip 导入通道，bundle 不含）
  bool get installableByBundle => true;
}

class MpvPluginDescriptor extends PluginDescriptor {
  const MpvPluginDescriptor();

  /// 身份常量（精确类型，调用点/默认参数直接引用保持 const 语义）
  static const pkg = 'com.zhulong.plugin.mpv';
  static const so = 'libmpv.so';
  static const dir = 'mpv';

  /// 唯一 ABI 例外：x86_64 供模拟器原生进程播放测试（jniLibs 现成 so）
  static const id = PluginIdentity(
    package: pkg,
    soName: so,
    filesDir: dir,
    displayName: 'MPV 内核',
    marketId: 'mpv',
    supportedAbis: {'arm64-v8a', 'x86_64'},
  );

  @override PluginIdentity get identity => id;

  @override Future<PluginStatus> probe() async {
    final apk = Platform.isAndroid ? await KernelPluginManager.mpvPluginInfo() : null;
    final files = Platform.isAndroid &&
        await PluginCenter.detectFilesInstall(plugin: dir, libName: so);
    return PluginStatus(
      apkInstalled: apk != null,
      filesInstalled: files,
      apkMeta: apk == null
          ? null
          : {
              'libDir': apk.libDir,
              'versionName': apk.versionName,
              'pluginVersion': apk.pluginVersion,
              'componentVersion': apk.componentVersion,
            },
      filesMeta: await PluginCenter.filesMeta(plugin: dir),
      abiSupported: DeviceAbis.supported(supportedAbis),
      apkUntrusted: apk == null &&
          (await KernelPluginManager.pluginTrustState(pkg))?.verdict ==
              'foreign',
    );
  }

  @override void invalidate() => KernelPluginManager.invalidateInfo();

  @override Future<String?> requestUninstallApk() =>
      KernelPluginManager.requestUninstallApk();

  @override bool get supportsSolidify => true;
}

class QjsPluginDescriptor extends PluginDescriptor {
  const QjsPluginDescriptor();

  static const pkg = 'com.zhulong.plugin.qjs';
  static const so = 'libquickjs_bridge.so';
  static const dir = 'qjs';

  static const id = PluginIdentity(
    package: pkg,
    soName: so,
    filesDir: dir,
    displayName: 'QJS 爬虫引擎',
    marketId: 'qjs',
    // 双架构（2026-10-14，MARKET-ABI-ADAPT-DESIGN §七）：64 位用市场条目
    // 'qjs'（arm64 包），32 位用补位条目 'qjs-arm32'（v7a 包）——两者落盘
    // 同 plugins/qjs，插件中心按本矩阵判定可用性（32 位壳装了不再误判停用）；
    // 桌面 dll（qjs-win）processAbi=null 不受门控
    supportedAbis: {'arm64-v8a', 'armeabi-v7a'},
  );

  @override PluginIdentity get identity => id;

  @override Future<PluginStatus> probe() async {
    final m = QjsPluginManager.instance;
    final files = await m.isFilesInstalled();
    // 内置 dll（PC debug 开发态，PC-PLUGIN-DESIGN §4.1）与市场插件 qjs-win
    // （PC 拆包 §5.2，release 正式分发形态）计入 files 系已装态——
    // probe 内部已 await _probe()，缓存就绪可同步读
    final bundled = m.isBundledInstalled;
    final market = m.isMarketInstalled;
    final apk = await m.pluginInfo();
    return PluginStatus(
      apkInstalled: apk != null,
      filesInstalled: files || bundled || market,
      apkMeta: apk,
      filesMeta: await PluginCenter.filesMeta(plugin: dir),
      abiSupported: DeviceAbis.supported(supportedAbis),
      apkUntrusted: apk == null &&
          (await KernelPluginManager.pluginTrustState(pkg))?.verdict ==
              'foreign',
    );
  }

  @override void invalidate() => QjsPluginManager.instance.invalidateInfo();

  @override Future<String?> requestUninstallApk() =>
      QjsPluginManager.instance.requestUninstallApk();

  @override bool get supportsSolidify => true;
}

class IjkPluginDescriptor extends PluginDescriptor {
  const IjkPluginDescriptor();

  static const pkg = 'com.zhulong.plugin.ijk';
  static const so = 'libijkplayer.so';

  /// 插件桥类全名（PathClassLoader 加载入口，docs/player/BRIDGE-KERNEL-DESIGN.md）
  static const bridgeClass = 'com.dsplayer.plugin.ijk.IjkKernelBridge';

  // 播放器 API 在 Java 层：dex 是载体一部分，必须 APK 安装，无 files 导入通道
  static const id = PluginIdentity(
    package: pkg,
    soName: so,
    displayName: 'IJK 内核',
    marketId: 'ijk',
  );

  @override PluginIdentity get identity => id;

  @override Future<PluginStatus> probe() async {
    final apk = await KernelBridgeManager.pluginInfo();
    return PluginStatus(
      apkInstalled: apk != null,
      apkMeta: apk,
      abiSupported: DeviceAbis.supported(supportedAbis),
      apkUntrusted: apk == null &&
          (await KernelPluginManager.pluginTrustState(pkg))?.verdict ==
              'foreign',
    );
  }

  @override void invalidate() => KernelBridgeManager.invalidateInfo();

  @override Future<String?> requestUninstallApk() =>
      KernelPluginManager.requestUninstallApk(package: IjkPluginDescriptor.pkg);
}

class FfmpegPluginDescriptor extends PluginDescriptor {
  const FfmpegPluginDescriptor();

  static const pkg = 'com.zhulong.plugin.ffmpeg';
  static const so = 'libffmpegJNI.so';

  static const id = PluginIdentity(
    package: pkg,
    soName: so,
    displayName: 'FFmpeg 软解',
    marketId: 'ffmpeg',
  );

  @override PluginIdentity get identity => id;

  @override Future<PluginStatus> probe() async {
    final apk = await probeApk(pkg, so);
    return PluginStatus(
      apkInstalled: apk.info != null,
      apkMeta: apk.info,
      abiSupported: DeviceAbis.supported(supportedAbis),
      apkUntrusted: apk.untrusted,
    );
  }

  // queryPluginInfoOf 每次实查通道，无缓存
  @override void invalidate() {}

  @override Future<String?> requestUninstallApk() =>
      KernelPluginManager.requestUninstallApk(
          package: FfmpegPluginDescriptor.pkg);
}

class AgentUiPluginDescriptor extends PluginDescriptor {
  const AgentUiPluginDescriptor();

  static const pkg = 'com.zhulong.plugin.agent';
  static const dir = 'agent_ui';

  static const id = PluginIdentity(
    package: pkg,
    filesDir: dir,
    displayName: 'AI 助手界面',
    marketId: 'agent',
    // 纯 Web 资源壳无 so 载体：全 ABI 可用
    supportedAbis: {},
  );

  @override PluginIdentity get identity => id;

  @override Future<PluginStatus> probe() async {
    final m = AgentUiManager.instance;
    final files = await m.isFilesInstalled();
    final apk = await m.apkInfo();
    return PluginStatus(
      apkInstalled: apk != null,
      filesInstalled: files,
      apkMeta: apk,
      filesMeta: await m.filesMeta(),
      abiSupported: DeviceAbis.supported(supportedAbis),
      apkUntrusted: apk == null &&
          (await KernelPluginManager.pluginTrustState(pkg))?.verdict ==
              'foreign',
    );
  }

  @override void invalidate() => AgentUiManager.instance.invalidate();

  @override Future<String?> requestUninstallApk() =>
      AgentUiManager.instance.requestUninstallApk();

  // 资源型载体（assets/www 落应用内目录）同样可固化更新
  @override bool get supportsSolidify => true;
}

class PythonPluginDescriptor extends PluginDescriptor {
  const PythonPluginDescriptor();

  static const pkg = 'com.zhulong.plugin.python';

  // 运行时组件必须以 APK 形态安装（installMode=apk），无 files 导入通道
  static const id = PluginIdentity(
    package: pkg,
    displayName: 'Python 爬虫引擎',
    marketId: 'py',
  );

  @override PluginIdentity get identity => id;

  @override Future<PluginStatus> probe() async {
    final installed = await PyPluginManager.isInstalled();
    return PluginStatus(
      apkInstalled: installed,
      apkMeta: installed
          ? {
              'versionName': PyPluginManager.version ?? '',
              'pluginVersion': PyPluginManager.pluginVersion ?? '',
              'componentVersion': PyPluginManager.componentVersion ?? '',
            }
          : null,
      abiSupported: DeviceAbis.supported(supportedAbis),
      apkUntrusted: !installed &&
          (await KernelPluginManager.pluginTrustState(pkg))?.verdict ==
              'foreign',
    );
  }

  // PyPluginManager.isInstalled 每次实查通道，无缓存
  @override void invalidate() {}

  @override Future<String?> requestUninstallApk() =>
      PyPluginManager.requestUninstallApk();
}

/// 二进制服务插件（docs/plugin/BINARY-PLUGIN-DESIGN.md）：可执行 ELF/PE 以
/// zip 导入固化到 files，宿主 Process.start 子进程拉起（mediaProxy 首适配）。
/// 身份是「类别」而非单包——具体插件数由 BinaryPluginManager.scan() 运行时
/// 决定，插件页按扫描结果渲染一卡一插件。
class BinaryPluginDescriptor extends PluginDescriptor {
  const BinaryPluginDescriptor();

  static const pkg = 'com.dsplayer.plugin.binary';

  static const id = PluginIdentity(
    package: pkg,
    displayName: '二进制服务插件',
    // binaries 按平台键落盘（arm64 ELF），进程 ABI 门控交给导入期平台
    // 匹配 + exec 报错，不在此卡死（模拟器转译环境也能装能用）
    supportedAbis: {},
  );

  @override PluginIdentity get identity => id;

  @override Future<PluginStatus> probe() async {
    final list = await BinaryPluginManager.scan();
    final first = list.isEmpty ? null : list.first;
    return PluginStatus(
      filesInstalled: list.isNotEmpty,
      filesMeta: first == null
          ? const PluginMeta()
          : PluginMeta(name: first.name, version: first.version, raw: null),
      abiSupported: DeviceAbis.supported(supportedAbis),
    );
  }

  @override void invalidate() => BinaryPluginManager.invalidateScan();

  // binary 插件由 zip 导入通道分发，整合包不含此项
  @override bool get installableByBundle => false;
}

/// 整合包安装器壳身份（安装器不是功能插件，不进 [PluginDescriptors.all]，
/// 仅供横幅引导/包名常量消费；docs/plugin/PLUGIN-BUNDLE-DESIGN.md）
const bundlePluginIdentity = PluginIdentity(
  package: 'com.dsplayer.plugin.bundle',
  displayName: '插件整合包',
  supportedAbis: {},
);

/// 插件注册表：插件中心遍历渲染的**唯一**数据源（新增插件 = 在此 +1 行）。
abstract final class PluginDescriptors {
  static const mpv = MpvPluginDescriptor();
  static const py = PythonPluginDescriptor();
  static const qjs = QjsPluginDescriptor();
  static const ijk = IjkPluginDescriptor();
  static const ffmpeg = FfmpegPluginDescriptor();
  static const binary = BinaryPluginDescriptor();
  static const agent = AgentUiPluginDescriptor();

  /// 卡片展示顺序即此顺序（binary 卡位于 ffmpeg 与 agent 之间，对齐原型）
  static const List<PluginDescriptor> all =
      [mpv, py, qjs, ijk, ffmpeg, binary, agent];
}
