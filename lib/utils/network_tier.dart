import 'package:connectivity_plus/connectivity_plus.dart';

/// 网络分档（2.1.4 播放缓冲调优，Exo/MPV 共用）：WiFi/有线 = 快起步档
/// （起播缓冲小、首帧更快），其余（蜂窝/VPN/无网/未知/超时）= 保守档
/// （沿用旧缓冲量，弱网不因档位选择本身再降质）。
///
/// 一次 platform channel 调用，300ms 超时回落保守档——档位判断本身不
/// 能成为新的起播等待；任何异常都回落保守档，绝不炸播放。
abstract final class NetworkTier {
  static Future<bool> isFastStart() async {
    try {
      final results = await Connectivity().checkConnectivity().timeout(
            const Duration(milliseconds: 300),
            onTimeout: () => const [ConnectivityResult.none],
          );
      return results.contains(ConnectivityResult.wifi) ||
          results.contains(ConnectivityResult.ethernet);
    } catch (_) {
      return false;
    }
  }
}
