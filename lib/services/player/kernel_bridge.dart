import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter/services.dart'
    show MethodChannel, PlatformException;

import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:ds_player/utils/platform_utils.dart';

/// 桥接事件（原生 KernelBridgeHost 'event' 回包的轻封装）。
/// [type] ∈ prepared / position / state / buffering / completed / error /
/// videoSize / firstFrame（与 IKernelBridge.kt 注释约定一致）。
class KernelBridgeEvent {
  final String type;
  final Map<Object?, Object?> raw;
  const KernelBridgeEvent(this.type, this.raw);

  static KernelBridgeEvent of(Map<Object?, Object?> args) =>
      KernelBridgeEvent(args['type']?.toString() ?? '', args);

  int get positionMs => (raw['ms'] as num?)?.toInt() ?? 0;
  int get durationMs => (raw['duration'] as num?)?.toInt() ?? 0;
  int get width => (raw['w'] as num?)?.toInt() ?? 0;
  int get height => (raw['h'] as num?)?.toInt() ?? 0;
  int get percent => (raw['percent'] as num?)?.toInt() ?? 0;
  String get message => raw['msg']?.toString() ?? '';

  /// state 事件的值：prepared/started/paused/stopped（对齐 IMediaPlayer 状态）
  String get state => raw['value']?.toString() ?? '';
}

/// 桥接式内核管理（docs/player/BRIDGE-KERNEL-DESIGN.md）。
///
/// 适用播放器 API 在 Java 层的内核（IJK）：Stage 5c 起桥实现类
/// IjkKernelBridge 随主程序打包，原生侧（KernelBridgeHost）直接实例化，
/// 视频帧经 SurfaceProducer 进 Flutter Texture。与 so-dlopen 型
/// （KernelPluginManager）的本质差异：桥接内核的播放器 API 在 Java 层，
/// 不经 DynamicLibrary 加载。
abstract final class KernelBridgeManager {
  static const MethodChannel _channel =
      MethodChannel('com.dsplayer/kernel_bridge');

  /// IJK 内置支持的进程 ABI 集（原插件描述符的 supportedAbis 缺省值
  /// {'arm64-v8a'}；Stage 5c 描述符删除后落在此处，内核工厂的 ABI 门控
  /// 与本判定共用）。
  static const Set<String> ijkSupportedAbis = {'arm64-v8a'};

  static final StreamController<KernelBridgeEvent> _events =
      StreamController.broadcast();

  static bool _loaded = false;
  static bool _listening = false;

  /// 插件事件流（broadcast；IjkKernel 订阅）
  static Stream<KernelBridgeEvent> get events => _events.stream;

  /// IJK 可用性单点判定（内核面板/设置页统一消费；判定序与
  /// [ensureBridgeLoaded] 一致：桌面不可用（桥仅 Android）→ ABI 门控。
  /// Stage 5c 起 IJK 内置，不再有停用开关与 APK 探测。）
  static Future<({bool usable, String? reason})> ijkAvailability() async {
    if (PlatformUtils.isDesktop) {
      return (usable: false, reason: 'IJK 内核仅 Android 支持');
    }
    if (!DeviceAbis.supported(ijkSupportedAbis)) {
      return (
        usable: false,
        reason: DeviceAbis.unsupportedReason(ijkSupportedAbis),
      );
    }
    return (usable: true, reason: null);
  }

  /// 加载内置 IJK 桥（幂等；桥 = 进程内单例，内核会话间复用）。
  /// 成功返回 null；失败返回用户可读原因（调用方直接 toast/回退）。
  /// Stage 5c 起桥随主程序打包，原生侧直接实例化，不再传 package/lib/
  /// className 参数，也不再有停用开关与 APK 探测。
  static Future<String?> ensureBridgeLoaded() async {
    if (_loaded) return null;
    if (!Platform.isAndroid) return 'IJK 内核仅 Android 支持';
    try {
      await _channel.invokeMethod<Object>('load');
      _loaded = true;
      _listenOnce();
      return null;
    } on PlatformException catch (e) {
      debugPrint('[bridge] load failed: $e');
      return 'IJK 内核加载失败：${e.message ?? e.code}';
    } catch (e) {
      debugPrint('[bridge] load failed: $e');
      return 'IJK 内核加载失败：$e';
    }
  }

  static void _listenOnce() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'event') {
        final args = call.arguments;
        if (args is Map) {
          _events.add(KernelBridgeEvent.of(args.cast<Object?, Object?>()));
        }
      }
      return null;
    });
  }

  /// 创建画面纹理（SurfaceProducer；返回 textureId 供 Texture widget 渲染）
  static Future<int?> createTexture() async {
    try {
      final res = await _channel.invokeMethod<Object>('createTexture');
      if (res is Map) return (res['id'] as num?)?.toInt();
    } catch (e) {
      debugPrint('[bridge] createTexture failed: $e');
    }
    return null;
  }

  static Future<void> releaseTexture() async {
    try {
      await _channel.invokeMethod<Object>('releaseTexture');
    } catch (_) {}
  }

  static Future<void> attachSurface() async {
    try {
      await _channel.invokeMethod<Object>('attachSurface');
    } catch (_) {}
  }

  /// 失败抛 PlatformException（内核状态机据此置 error；与 Exo 对齐）
  static Future<void> setDataSource({
    required String url,
    Map<String, String> headers = const {},
    Map<String, Object?> options = const {},
  }) async {
    await _channel.invokeMethod<Object>('setDataSource', {
      'url': url,
      'headers': headers,
      'options': options,
    });
  }

  static Future<void> play() async {
    try {
      await _channel.invokeMethod<Object>('play');
    } catch (e) {
      if (kDebugMode) debugPrint('[bridge] play: $e');
    }
  }

  static Future<void> pause() async {
    try {
      await _channel.invokeMethod<Object>('pause');
    } catch (e) {
      if (kDebugMode) debugPrint('[bridge] pause: $e');
    }
  }

  static Future<void> seekTo(int ms) async {
    try {
      await _channel.invokeMethod<Object>('seekTo', {'ms': ms});
    } catch (e) {
      if (kDebugMode) debugPrint('[bridge] seekTo: $e');
    }
  }

  static Future<void> setSpeed(double speed) async {
    try {
      await _channel.invokeMethod<Object>('setSpeed', {'speed': speed});
    } catch (e) {
      if (kDebugMode) debugPrint('[bridge] setSpeed: $e');
    }
  }

  /// 释放桥内播放器实例（桥对象保留，下次 setDataSource 懒重建）
  static Future<void> release() async {
    try {
      await _channel.invokeMethod<Object>('release');
    } catch (_) {}
  }
}
