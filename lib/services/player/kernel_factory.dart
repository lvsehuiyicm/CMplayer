import 'package:ds_player/plugin/player_kernel/exo_kernel.dart';
import 'package:ds_player/plugin/player_kernel/ijk_kernel.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/mpv_kernel/mpv_kernel.dart' show MpvKernel;
import 'package:ds_player/services/diag/play_diag.dart';
import 'package:ds_player/services/player/kernel_bridge.dart';
import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

/// 内核创建共享 helper（docs/player/LIVE-DESIGN.md：detail 与 live 共用，修共享点不复制）
abstract final class KernelFactory {
  static bool _emulatorToastShown = false;

  /// 按设置创建内核：Android 默认 ExoPlayer（轻量），MPV 需已安装插件；
  /// 插件缺失/加载失败自动回退 Exo（toast 带具体原因）。桌面缺省 Exo 通道
  /// （Windows 经 fvp=MDK），MPV 可选（PC 拆包 §4.2）。
  ///
  /// MPV 唯一实现 = 自研 MpvKernel（De-GPL B3，2026-10-19：media_kit MIT
  /// 直写自研；平台层全在 PlayerKernel 基类，行为契约对齐）
  static Future<PlayerKernel> create() async {
    final (k, id) = await _createWithId();
    // 播放诊断 kernel.load（HARMONY-DIAG-DESIGN §4.3）：会话前事件，
    // 下一次 sessionStart 冲入；插件回退结论一并留痕（H 假设前置）
    PlayDiag.preset('kernel.load', id.name);
    return k;
  }

  /// 按指定内核创建（KernelSwitcher 的参数化 create 消费，D2 回退复用同路径）：
  /// mpv → 插件加载失败抛异常（switcher 有回滚链）；ijk → 桥加载失败抛异常
  ///（同走回滚链）；exo → 直建（桌面 = fvp/MDK 后端，全平台可用）。
  static Future<PlayerKernel> createByKernel(KernelId id) async {
    if (id == KernelId.mpv) {
      final err = await KernelPluginManager.ensureMpvLoaded();
      if (err != null) throw StateError(err);
      return MpvKernel.getInstance();
    }
    if (id == KernelId.ijk) {
      final err = await KernelBridgeManager.ensureBridgeLoaded();
      if (err != null) throw StateError(err);
      return IjkKernel.getInstance();
    }
    return ExoKernel.getInstance();
  }

  /// D1 降级（HARMONY-DIAG-DESIGN §5.1）：mpv 硬解→软解重建。关 hwRender
  /// （Android 上 hwRender=硬解开关，docs/player/MPV-RENDER-DESIGN.md；与设置页
  /// 「硬件直渲」同键）后销毁 mpv 单例按设置重建——新实例以软解配置创建。
  /// 关硬解是运行期全局变更（非按源），按源记忆由 PlayDiag.memo 承担；
  /// 连续降级 2 次上限由宿主状态机兜底
  static Future<PlayerKernel> rebuildSoftDecode() {
    GStorage.setting.put(SettingBoxKey.hwRender, false);
    MpvKernel.disposeIfAlive();
    return create();
  }

  /// 返回 (内核实例, 实际内核身份)——身份由分支显式给出，分叉点不做
  /// 具体内核类型判断（全仓 is 具体内核仅剩 kernel_view 分叉点）
  static Future<(PlayerKernel, KernelId)> _createWithId() async {
    if (PlatformUtils.isAndroid) {
      // IJK 插件分支：ABI 门控（桥接 so 与进程 ABI 同构是加载硬前提）+
      // 停用开关 + APK 探测，失败一律回退 Exo（语义与 MPV 分支一致）
      if (Pref.playerKernel == KernelId.ijk) {
        if (!DeviceAbis.supported(IjkPluginDescriptor.id.supportedAbis)) {
          SmartDialog.showToast(
              '${DeviceAbis.unsupportedReason(IjkPluginDescriptor.id.supportedAbis)}，已使用 ExoPlayer 播放');
          return (ExoKernel.getInstance(), KernelId.exo);
        }
        final err = await KernelBridgeManager.ensureBridgeLoaded();
        if (err == null) {
          return (IjkKernel.getInstance(), KernelId.ijk);
        }
        SmartDialog.showToast('$err，已使用 ExoPlayer 播放');
      }
      if (Pref.playerKernel == KernelId.mpv) {
        // ABI 门控（宿主三 ABI 出包前提）：进程 ABI 不在内置 MPV 支持矩阵
        //（arm64/x86_64）时跳过 dlopen 直接回退——arm32 也必拒
        //（so 架构与进程 ABI 一致是 dlopen 硬前提，e_machine 62 历史坑）
        if (!DeviceAbis.supported(KernelPluginManager.mpvSupportedAbis)) {
          SmartDialog.showToast(
              '${DeviceAbis.unsupportedReason(KernelPluginManager.mpvSupportedAbis)}，已使用 ExoPlayer 播放');
          return (ExoKernel.getInstance(), KernelId.exo);
        }
        // 模拟器 MPV 双 native 坑（Surface id=0 / GL 桥 SIGTRAP）明示不拦截，
        // 每会话只提示一次
        if (PlatformUtils.isEmulator && !_emulatorToastShown) {
          _emulatorToastShown = true;
          SmartDialog.showToast('模拟器上 MPV 内核存在黑屏已知问题，建议使用 ExoPlayer');
        }
        // hwRender 变更后销毁旧单例：「从设置页返回播放页」免重启生效
        if (KernelPluginManager.renderDirty) {
          KernelPluginManager.renderDirty = false;
          MpvKernel.disposeIfAlive();
        }
        final err = await KernelPluginManager.ensureMpvLoaded();
        if (err == null) {
          return (MpvKernel.getInstance(), KernelId.mpv);
        }
        SmartDialog.showToast('$err，已使用 ExoPlayer 播放');
      }
      return (ExoKernel.getInstance(), KernelId.exo);
    }
    if (KernelPluginManager.renderDirty) {
      KernelPluginManager.renderDirty = false;
      MpvKernel.disposeIfAlive();
    }
    // 桌面（PC 拆包 §4.2/§6.2）：跟随用户内核选择——缺省/回退 = exo 通道
    // （Windows 经 fvp=MDK）；已选 mpv 但 mpv-win 插件未装 → 静默降级 MDK
    // （对齐 Android 插件缺失回退语义，不持久化改写用户选择）
    if (Pref.playerKernel == KernelId.mpv) {
      final err = await KernelPluginManager.ensureMpvLoaded();
      if (err == null) {
        return (MpvKernel.getInstance(), KernelId.mpv);
      }
      SmartDialog.showToast('$err，已使用 MDK 播放');
    }
    return (ExoKernel.getInstance(), KernelId.exo);
  }
}
