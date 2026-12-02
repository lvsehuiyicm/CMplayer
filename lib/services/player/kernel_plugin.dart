import 'dart:async';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io' show Directory, File, Platform;

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:media_kit/media_kit.dart' show MediaKit;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'package:ds_player/services/plugin_center/plugin_descriptor.dart'
    show DeviceAbis;
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';

/// MPV 内置 so 信息：libDir + 版本双概念（docs/plugin/PY-PLUGIN-DESIGN.md）
/// - pluginVersion：插件包自身迭代版本（内置形态为空——so 无独立版本）
/// - componentVersion：插件承载的 mpv 内核版本（内置形态为空——由 media_kit
///   fork 依赖钉死版本，见 pubspec）
class MpvPluginInfo {
  final String libDir;
  final String versionName;
  final String pluginVersion;
  final String componentVersion;
  const MpvPluginInfo({
    required this.libDir,
    required this.versionName,
    this.pluginVersion = '',
    this.componentVersion = '',
  });

  /// 插件版本（旧插件无元数据时回退 versionName）
  String get effectivePluginVersion =>
      pluginVersion.isNotEmpty ? pluginVersion : versionName;
}

/// MPV 内核管理（docs/plugin/PLUGIN-DESIGN.md）。
///
/// Stage 5b 起 MPV 内置：libmpv.so / libmedia_kit_native_event_loop.so 随主
/// 程序打包（gradle packaging.jniLibs.excludes 不再剔除），不再走独立安装的
/// MPV 插件 APK。
/// 加载：dlopen 主程序自己 nativeLibraryDir 下的 so（系统解压目录，
/// 只读可执行——不受 W^X 数据目录限制）。
abstract final class KernelPluginManager {
  /// 内置 MPV so 名
  static const String builtinSoName = 'libmpv.so';

  /// 内置 MPV 支持的进程 ABI 集（唯一 x86_64 例外：供模拟器原生进程播放测试）
  static const Set<String> mpvSupportedAbis = {'arm64-v8a', 'x86_64'};

  static const MethodChannel _channel = MethodChannel(
    'com.dsplayer/kernel_plugin',
  );

  /// 主程序自己的包名（release com.zhulong.tv；debug 带 .debug 后缀）——
  /// 内置形态下 so 探测改查本包（PackageInfo 读实际包名，debug 亦可用）；
  /// 本包证书即 PINNED 证书，queryNativeLibDir 的信任校验直接通过。
  static String? _hostPackage;
  static Future<String> _hostPackageName() async {
    final cached = _hostPackage;
    if (cached != null) return cached;
    final info = await PackageInfo.fromPlatform();
    return _hostPackage = info.packageName;
  }

  static MpvPluginInfo? _info;
  static bool _mpvLoaded = false;

  /// 渲染开关（hwRender）变更标志：设置页置位，KernelFactory.create()
  /// 发现且 MPV 单例存活时先销毁重建（免重启，docs/player/MPV-RENDER-DESIGN.md §3.2）
  static bool renderDirty = false;

  static bool get mpvLoaded => _mpvLoaded;

  /// 内置 MPV 是否就位（主程序 nativeLibraryDir/libmpv.so 存在）
  static Future<bool> isInstalled() async => await mpvPluginInfo() != null;

  /// 清除插件信息缓存（插件管理页「重新检测」用：装/卸插件后重查通道）
  static void invalidateInfo() => _info = null;

  /// 通用包安装探测（通道复用）：整合包安装器横幅消费
  /// （bundle 已装且有未就位插件时引导，docs/plugin/PLUGIN-BUNDLE-DESIGN.md §五）。
  /// 返回 versionName，未装返回 null。
  static Future<String?> queryPackageVersion(String pkg) async {
    if (!Platform.isAndroid) return null;
    try {
      final res = await _channel.invokeMethod<Object>('isPackageInstalled', {
        'package': pkg,
      });
      if (res is Map && res['installed'] == true) {
        return res['versionName']?.toString();
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[plugin] isPackageInstalled failed: $e');
    }
    return null;
  }

  /// 通用插件信息查询（fjs 等纯 so 提供者插件复用本通道；不会走 MPV 的
  /// files 目录优先逻辑）。[lib] 是存在性校验的 so 名，必须与目标插件实际
  /// 承载的 so 一致（原生侧缺省按 libmpv.so 校验）。
  /// 返回 {libDir, versionName, pluginVersion, component, componentVersion}，
  /// 未装/非 Android 返回 null。
  static Future<Map<String, dynamic>?> queryPluginInfoOf(
    String pkg, {
    String lib = 'libmpv.so',
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      final res = await _channel.invokeMethod<Object>('queryNativeLibDir', {
        'package': pkg,
        'lib': lib,
      });
      if (res is Map) {
        final dir = res['libDir']?.toString() ?? '';
        if (dir.isNotEmpty) return res.cast<String, dynamic>();
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[plugin] queryNativeLibDir($pkg) failed: $e');
    }
    return null;
  }

  /// 通用 nativeLibraryDir 查询（[queryPluginInfoOf] 的 libDir 便捷形态）。
  static Future<String?> queryNativeLibDirOf(
    String pkg, {
    String lib = 'libmpv.so',
  }) async {
    final info = await queryPluginInfoOf(pkg, lib: lib);
    return info?['libDir']?.toString();
  }

  /// 插件签名信任状态（2026-10-22 插件劫持防护的 UI 侧）。
  ///
  /// verdict 三态：
  /// - `ok` → 官方签名或用户已授权，正常加载；
  /// - `foreign` → 装了但签名未获信任 → **加载会被拒**，卡片要标警告并给
  ///   「信任并启用」出口（`pluginTrustAccept`）；
  /// - `absent` → 未安装。
  ///
  /// 非 Android / 通道异常返回 null（桌面无 APK 概念，不做此判定）。
  static Future<({String verdict, List<String> certs, List<String> recorded})?>
      pluginTrustState(String pkg) async {
    if (!Platform.isAndroid) return null;
    try {
      final res = await _channel
          .invokeMethod<Map>('pluginTrustState', {'package': pkg});
      if (res == null) return null;
      return (
        verdict: res['verdict']?.toString() ?? 'absent',
        certs: [
          for (final c in (res['certs'] as List? ?? const [])) c.toString(),
        ],
        recorded: [
          for (final c in (res['recorded'] as List? ?? const [])) c.toString(),
        ],
      );
    } catch (e) {
      if (kDebugMode) debugPrint('[plugin] pluginTrustState($pkg) failed: $e');
      return null;
    }
  }

  /// 信任当前**已安装**的插件版本（用户点「信任并启用」）。
  ///
  /// 为什么需要手动出口：装机时的自动记录（TOFU）只覆盖「经本应用安装」
  /// 的包；文件管理器直装 / 商店更新 / 用户自编译 三种情况没有记录，加载
  /// 会被拒。这里让用户显式授权一次（记录的是**当前包的证书**，之后若被
  /// 换成别的签名仍会重新拦截）。
  static Future<bool> pluginTrustAccept(String pkg) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel
              .invokeMethod<bool>('pluginTrustAccept', {'package': pkg}) ??
          false;
    } catch (e) {
      if (kDebugMode) debugPrint('[plugin] pluginTrustAccept($pkg) failed: $e');
      return false;
    }
  }

  /// FFmpeg 软解 so 跨包加载（plugin_ffmpeg 载体包）：原生侧幂等 System.load
  /// 8 个 so（FfmpegDecoderLoader），成功后 fork media3 的
  /// FfmpegLibrary.isAvailable()=true → DefaultRenderersFactory 自动挂
  /// FfmpegAudio/VideoRenderer 软解；未装插件/失败/停用开关返回 false，Exo
  /// 回落官方 MediaCodec 路径。失败不缓存（后装插件场景可重试），每次 Exo
  /// setDataSource 前调用——必须早于首次 supportsFormat（isAvailable 有
  /// 进程级否定缓存）。
  static Future<bool> ensureFfmpegLoaded() async {
    if (!Platform.isAndroid || !Pref.pluginFfmpegEnabled) return false;
    try {
      return await _channel.invokeMethod<bool>('loadFfmpegDecoder') ?? false;
    } catch (e) {
      if (kDebugMode) debugPrint('[plugin] loadFfmpegDecoder failed: $e');
      return false;
    }
  }

  /// MPV 可用性单点判定（内核面板/设置页统一消费，禁止各自再查）。
  /// 判定序与 [ensureMpvLoaded] 完全一致：桌面探 mpv-win 市场插件 →
  /// ABI 门控 → 内置 so 存在性；[reason] 不可用时为可直接展示的文案，
  /// [fromFiles] 仅 usable 且 Android 时有意义（内置形态恒 false）。
  static Future<({bool usable, String? reason, bool fromFiles})>
  mpvAvailability() async {
    if (PlatformUtils.isDesktop) {
      // PC 拆包 §6.2：libmpv 已随空壳 override 剔出本体，探市场插件
      // plugins/mpv-win/bin/libmpv-2.dll
      if (await _mpvWinDllPath() != null) {
        return (usable: true, reason: null, fromFiles: false);
      }
      return (
        usable: false,
        reason: '未安装 MPV 内核插件，可在「插件-市场」页安装',
        fromFiles: false,
      );
    }
    // ABI 门控（宿主三 ABI 出包前提）：进程 ABI 不在内置 MPV 支持矩阵内时
    // 直接判不可用（dlopen 硬前提 = so 架构与进程 ABI 一致）
    if (!DeviceAbis.supported(mpvSupportedAbis)) {
      return (
        usable: false,
        reason: DeviceAbis.unsupportedReason(mpvSupportedAbis),
        fromFiles: false,
      );
    }
    if (await isInstalled()) {
      return (usable: true, reason: null, fromFiles: false);
    }
    return (
      usable: false,
      reason: 'MPV 内核不可用（安装包缺失 libmpv.so）',
      fromFiles: false,
    );
  }

  /// 一键转换收尾：跳系统卸载确认页移除插件 APK（app 无静默卸载权限，
  /// 用户在系统页点一次确认）。[package] 缺省卸 MPV 插件（原生缺省），
  /// 其他插件传各自包名。返回 null=已跳转，否则为错误提示。
  static Future<String?> requestUninstallApk({String? package}) async {
    if (!Platform.isAndroid) return '仅 Android 支持';
    try {
      await _channel.invokeMethod<Object>(
        'uninstallPluginApk',
        package == null ? null : {'package': package},
      );
      return null;
    } catch (e) {
      return '跳转卸载失败：$e';
    }
  }

  /// 拉起目标包的主界面（约定类名 `<pkg>.MainActivity`，与各插件工程一致）。
  /// 返回 null=已跳转，否则为错误提示。
  static Future<String?> launchPackageMain(String pkg) async {
    if (!Platform.isAndroid) return '仅 Android 支持';
    try {
      await _channel.invokeMethod<Object>('launchMainActivity', {
        'package': pkg,
      });
      return null;
    } catch (e) {
      return '跳转失败：$e';
    }
  }

  // ======== 市场安装 APK 直装通道（docs/plugin/PLUGIN-MARKET-DESIGN.md §6.2）========

  /// 经 FileProvider 拉起系统安装器安装 [path]（cache 内 APK）。
  /// 返回 null=已拉起，否则为错误提示。
  static Future<String?> installApkFromCache(String path) async {
    if (!Platform.isAndroid) return '仅 Android 支持 APK 安装';
    try {
      await _channel.invokeMethod<Object>('installApkFromCache', {
        'path': path,
      });
      return null;
    } catch (e) {
      return '拉起安装器失败：$e';
    }
  }

  /// 是否已授予「安装未知应用」权限
  static Future<bool> canInstallUnknownApps() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('canInstallUnknownApps') == true;
    } catch (_) {
      return false;
    }
  }

  /// 跳系统「安装未知应用」授权页（本 app 项）。
  /// 返回是否成功跳转——TV 盒子普遍裁掉了该设置页（当贝 DBBOX5C 实测
  /// No activities found），调用方须区分：失败时不可让用户干等授权。
  static Future<bool> openUnknownAppSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      await _channel.invokeMethod<Object>('openUnknownAppSettings');
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 内置 MPV so 信息（libDir + 版本双概念，缓存）。Stage 5b 起查主程序
  /// 自己的 nativeLibraryDir（libmpv.so 存在即内置就位）；版本字段恒空
  /// （内置 so 无独立插件版本，内核版本由 media_kit fork 依赖钉死）。
  static Future<MpvPluginInfo?> mpvPluginInfo() async {
    if (_info != null) return _info;
    if (!Platform.isAndroid) return null;
    try {
      final libDir =
          await queryNativeLibDirOf(await _hostPackageName(), lib: builtinSoName);
      if (libDir != null && libDir.isNotEmpty) {
        _info = MpvPluginInfo(libDir: libDir, versionName: '');
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[plugin] query failed: $e');
    }
    return _info;
  }

  /// 确保内置 MPV so 按依赖序加载完成，并让 media_kit 绑定主程序内 libmpv.so。
  /// 成功返回 null；失败返回用户可读原因（调用方直接 toast），避免
  /// 「未安装」与「装了但 dlopen 失败」混为一谈。
  /// 加载来源（Stage 5b 内置后）：主程序自己的 nativeLibraryDir。
  /// 桌面（PC 拆包 §六）：探市场插件 mpv-win 的 libmpv-2.dll，命中后经
  /// `MediaKit.ensureInitialized(libmpv:)` 显式路径直载（fork 的
  /// NativeLibrary 原生支持该参数——比设计稿的 SetDllDirectoryW 注入
  /// 更简，与 Android 插件路径同款范式）。
  static Future<String?> ensureMpvLoaded() async {
    if (_mpvLoaded) return null;
    if (PlatformUtils.isDesktop) {
      final dll = await _mpvWinDllPath();
      if (dll == null) {
        debugPrint('[plugin] MPV 插件未安装（mpv-win）');
        return '未安装 MPV 内核插件，可在「插件-市场」页安装';
      }
      try {
        MediaKit.ensureInitialized(libmpv: dll);
        _mpvLoaded = true;
        return null;
      } catch (e) {
        debugPrint('[plugin] mpv-win bind failed: $e');
        return 'MPV 插件加载失败，请更新插件包后重试';
      }
    }
    if (!Platform.isAndroid) return 'MPV 插件仅 Android 支持';
    final info = await mpvPluginInfo();
    if (info == null) {
      debugPrint('[plugin] MPV 内置 so 缺失');
      return 'MPV 内核不可用（安装包缺失 libmpv.so）';
    }
    final libDir = info.libDir;
    final ok = await _loadAllSoOrdered(libDir);
    if (!ok) {
      debugPrint('[plugin] so 加载失败，libDir=$libDir');
      return 'MPV 内核加载失败，请重新安装应用后重试';
    }

    // 绑定 media_kit 到主程序内 libmpv.so（官方支持自定义路径）
    final libmpv = '$libDir/$builtinSoName';
    try {
      MediaKit.ensureInitialized(libmpv: libmpv);
      _mpvLoaded = true;
      return null;
    } catch (e) {
      debugPrint('[plugin] media_kit bind failed: $e');
      return 'MPV 内核绑定失败：$e';
    }
  }

  /// mpv-win 市场插件 dll 绝对路径（Windows 专属，PC 拆包 §6.2）：
  /// `plugins/mpv-win/bin/libmpv-2.dll`；未装返回 null
  static Future<String?> _mpvWinDllPath() async {
    if (!Platform.isWindows) return null;
    try {
      final support = await getApplicationSupportDirectory();
      final f = File('${support.path}/plugins/mpv-win/bin/libmpv-2.dll');
      return f.existsSync() ? f.path : null;
    } catch (_) {
      return null;
    }
  }

  /// MPV 家族 so 判定（内置形态的 _loadAllSoOrdered 过滤用）：
  /// libmpv / event_loop / ffmpeg 系；宿主自有 so（libflutter/libapp 等）
  /// 不在此列。ffmpeg 系目前无独立 so（静态链进 libmpv.so），留作
  /// 未来 AAR 带独立 av* so 时的兼容。
  static bool _isMpvFamilySo(String p) {
    final n = p.toLowerCase();
    return n.contains('mpv') ||
        n.contains('event_loop') ||
        n.contains('avutil') ||
        n.contains('swresample') ||
        n.contains('avcodec') ||
        n.contains('swscale') ||
        n.contains('avformat') ||
        n.contains('avfilter') ||
        n.contains('avdevice') ||
        n.contains('ffmpegjni');
  }

  /// 反复按依赖序尝试 dlopen，直至全部成功或一轮无进展。
  /// 内置形态：[dir] 是主程序自己的 nativeLibraryDir，里面还有
  /// libflutter/libapp 等宿主 so——只 dlopen MPV 家族（libmpv/event_loop
  /// 及 ffmpeg 系），其余一律跳过（宿主 so 由 Flutter 引擎自行加载）。
  static Future<bool> _loadAllSoOrdered(String dir) async {
    final dirEntity = Directory(dir);
    final files = dirEntity
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.so'))
        .where((f) => _isMpvFamilySo(f.path))
        // libmediakitandroidhelper 是 JNI 库（Java 侧 System.loadLibrary 加载、
        // 随本体打包），dlopen 它无法向 JVM 注册 native 方法，跳过
        .where((f) => !f.path.toLowerCase().contains('androidhelper'))
        .map((f) => f.path)
        .toList();
    if (files.isEmpty) return false;

    // 依赖库排前，libmpv 与 event_loop 收尾
    int rank(String p) {
      final n = p.toLowerCase();
      if (n.contains('avutil')) return 0;
      if (n.contains('swresample')) return 1;
      if (n.contains('avcodec')) return 2;
      if (n.contains('swscale')) return 3;
      if (n.contains('avformat')) return 4;
      if (n.contains('avfilter')) return 5;
      if (n.contains('avdevice')) return 6;
      if (n.contains('event_loop')) return 8;
      if (n.contains('mpv')) return 7;
      return 10;
    }

    files.sort((a, b) => rank(a).compareTo(rank(b)));

    var pending = List<String>.from(files);
    var round = 0;
    while (pending.isNotEmpty && round <= files.length) {
      round++;
      final failed = <String>[];
      for (final path in pending) {
        try {
          DynamicLibrary.open(path);
          if (kDebugMode) {
            debugPrint('[plugin] loaded ${path.split('/').last}');
          }
        } catch (e) {
          failed.add(path);
          // dlopen 失败的具体原因（缺依赖/符号不兼容）全在异常文本里
          debugPrint('[plugin] defer ${path.split('/').last}: $e');
        }
      }
      if (failed.length == pending.length && failed.isNotEmpty) {
        debugPrint('[plugin] load stalled: $failed');
        return false;
      }
      pending = failed;
    }
    return pending.isEmpty;
  }
}
