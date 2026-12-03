/// 播放器节条目构造（三点面板「播放器」节，§七 7.1）：
/// 内核专属条目（超分辨率/音量/翻转/听视频）全部经 KernelCapabilities
/// 能力位与基类 no-op API 驱动（AUDIT §D2/M6），本层零内核类型判断——
/// Exo 等无该能力的内核自动隐藏对应条目，通用条目保留。
library;

import 'package:ds_player/pages/common/focus/tv_slider.dart';
import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/models/common/super_resolution_type.dart';
import 'package:ds_player/plugin/player_kernel/models/video_fit_type.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_osd_overlay.dart';
import 'package:ds_player/services/player/background_play.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
// material_ui fork 的 Theme 是独立 InheritedWidget：flutter/material 的
// Theme.of 拿不到主题会回落 M3 默认紫（深色下对话框仍白底），主题相关组件必须走 material_ui
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 播放器节条目列表。[refresh] = 面板 StatefulBuilder 的 setState（条目
/// 变更后实时反映副标题/chips 选中态）。
List<Widget> buildPlayerSection(
  BuildContext context, {
  required PlayerKernel kernel,
  required VoidCallback refresh,
  required PlayRepeatMode repeatMode,
  required ValueChanged<PlayRepeatMode> onSelectRepeatMode,
  required VoidCallback? onEditSkip,
  required String skipLabel,
}) {
  Widget chipsRow(List<Widget> chips) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Row(spacing: 8, children: chips),
      );

  return [
    // 超分辨率（capabilities.superResolution，setShader 基类 no-op 缺省）
    if (kernel.capabilities.superResolution)
      ListTile(
        dense: true,
        leading: const Icon(Icons.stay_current_landscape_outlined, size: 20),
        title: const Text('超分辨率', style: TextStyle(fontSize: 14)),
        subtitle: Text(
          '当前：${kernel.superResolutionType.value.label}',
          style: const TextStyle(fontSize: 12),
        ),
        onTap: () async {
          final picked = await showEnumDialog<SuperResolutionType>(
            context,
            title: '超分辨率',
            values: SuperResolutionType.values,
            label: (v) => v.label,
            current: kernel.superResolutionType.value,
          );
          if (picked != null) {
            await kernel.setShader(picked);
            refresh();
          }
        },
      ),

    // 画面比例（capabilities.videoFit，三内核通用：VideoFitType 基类 Rx，
    // 全局记忆；与底栏 _fitMenu 同一 toggleVideoFit 收口）
    if (kernel.capabilities.videoFit)
      ListTile(
        dense: true,
        leading: const Icon(Icons.aspect_ratio, size: 20),
        title: const Text('画面比例', style: TextStyle(fontSize: 14)),
        subtitle: Text(
          '当前：${kernel.videoFit.value.desc}',
          style: const TextStyle(fontSize: 12),
        ),
        onTap: () async {
          final picked = await showEnumDialog<VideoFitType>(
            context,
            title: '画面比例',
            values: VideoFitType.values,
            label: (v) => v.desc,
            current: kernel.videoFit.value,
          );
          if (picked != null) {
            kernel.toggleVideoFit(picked);
            refresh();
          }
        },
      ),

    // 播放器音量（capabilities.playerVolume，0~maxVolume 滑条；
    // 桌面走系统音量条不提供）
    if (kernel.capabilities.playerVolume && PlatformUtils.isMobile)
      ListTile(
        dense: true,
        leading: const Icon(Icons.volume_up, size: 20),
        title: const Text('播放器音量', style: TextStyle(fontSize: 14)),
        subtitle: Text(
          '当前：${(kernel.volume.value * 100).toStringAsFixed(0)}%',
          style: const TextStyle(fontSize: 12),
        ),
        onTap: () async {
          final v = await _showVolumeSliderDialog(
            context,
            current: kernel.volume.value,
            max: kernel.maxVolume,
          );
          if (v != null) {
            await kernel.setVolume(v, showIndicator: false);
            refresh();
          }
        },
      ),

    // 播放顺序（宿主驱动：DetailController.selectRepeatMode，无随机态）
    ListTile(
      dense: true,
      leading: Icon(repeatMode.icon, size: 20),
      title: const Text('播放顺序', style: TextStyle(fontSize: 14)),
      subtitle: Text(
        '当前：${repeatMode.title}',
        style: const TextStyle(fontSize: 12),
      ),
      onTap: () async {
        final picked = await showEnumDialog<PlayRepeatMode>(
          context,
          title: '播放顺序',
          values: PlayRepeatMode.values,
          label: (v) => v.title,
          current: repeatMode,
        );
        if (picked != null) {
          onSelectRepeatMode(picked);
          refresh();
        }
      },
    ),

    // 跳过片头/片尾（宿主 onEditSkip = 既有 editSkipPrompt 对话框）
    if (onEditSkip != null)
      ListTile(
        dense: true,
        leading: const Icon(Icons.skip_next, size: 20),
        title: const Text('跳过片头/片尾', style: TextStyle(fontSize: 14)),
        subtitle: Text(skipLabel, style: const TextStyle(fontSize: 12)),
        onTap: () {
          Navigator.of(context).pop();
          onEditSkip();
        },
      ),

    // chips 行：画面翻转（capabilities.flip，基类占位字段）
    if (kernel.capabilities.flip)
      chipsRow([
        FilterChip(
          label: const Text('左右翻转', style: TextStyle(fontSize: 13)),
          selected: kernel.flipX.value,
          onSelected: (_) {
            kernel.flipX.toggle();
            refresh();
          },
        ),
        FilterChip(
          label: const Text('上下翻转', style: TextStyle(fontSize: 13)),
          selected: kernel.flipY.value,
          onSelected: (_) {
            kernel.flipY.toggle();
            refresh();
          },
        ),
      ]),

    // chips 行：听视频（capabilities.listenVideo；T4 单轨用 vid=no 方案，
    // 换集保持，电视隐藏）
    if (kernel.capabilities.listenVideo && !kernel.isLive)
      chipsRow([
        Obx(
          () => FilterChip(
            label: const Text('听视频', style: TextStyle(fontSize: 13)),
            selected: kernel.onlyPlayAudio.value,
            onSelected: (on) async {
              await kernel.setOnlyPlayAudio(on);
              SmartDialog.showToast(on ? '已关闭画面，仅播放声音' : '已恢复画面');
              refresh();
            },
          ),
        ),
      ]),

    // chips 行：后台播放 + 播放失败自动切换内核（通用，双向同步写 Pref，
    // 两入口同语义，§三-6）。切换内核闸门 = Pref.autoSwitchKernel，关后
    // Exo 失败直接落错误态不静默换 MPV（用户要求可关）
    chipsRow([
      FilterChip(
        label: const Text('后台播放', style: TextStyle(fontSize: 13)),
        selected: Pref.backgroundPlay,
        onSelected: (on) {
          GStorage.setting.put(SettingBoxKey.backgroundPlay, on);
          if (kernel.continuePlayInBackground.value != on) {
            kernel.setContinuePlayInBackground();
          }
          // FGS 跟随开关：播放页已打开时切开关，保活前台服务须即时
          // 启停（此前只在播放页打开时机启停，中途开开关 FGS 不会补启）
          on ? BackgroundPlay.startIfEnabled() : BackgroundPlay.stop();
          SmartDialog.showToast(on ? '后台播放已开启' : '后台播放已关闭');
          refresh();
        },
      ),
      FilterChip(
        label: const Text('自动切换内核', style: TextStyle(fontSize: 13)),
        selected: Pref.autoSwitchKernel,
        onSelected: (on) {
          Pref.autoSwitchKernel = on;
          SmartDialog.showToast(
            on ? '已开启：Exo 播不动时自动换 MPV' : '已关闭：播放失败直接报错',
          );
          refresh();
        },
      ),
    ]),

    // 屏显 OSD（2.1.6）：总开关 + 五个分项各一行开关；总开关关时分项
    // 置灰不可点（开总开关才生效）。开关即时写 Pref + Rx，画面上浮层
    // 同步变；面板内刷新靠 refresh()
    SwitchListTile(
      dense: true,
      title: const Text('屏显', style: TextStyle(fontSize: 14)),
      subtitle: const Text(
        '画面四角常显标题 / 分辨率 / 时钟 / 进度 / 网速，控制栏隐藏时仍在',
        style: TextStyle(fontSize: 12),
      ),
      value: PlayerOsd.enabled.value,
      onChanged: (on) {
        PlayerOsd.setEnabled(on);
        refresh();
      },
    ),
    _osdItemRow(
      title: '标题',
      subtitle: '左上角第一行',
      value: PlayerOsd.showTitle.value,
      masterOn: PlayerOsd.enabled.value,
      onChanged: (on) {
        PlayerOsd.setShowTitle(on);
        refresh();
      },
    ),
    _osdItemRow(
      title: '分辨率',
      subtitle: '左上角第二行，如 1920 x 798',
      value: PlayerOsd.showResolution.value,
      masterOn: PlayerOsd.enabled.value,
      onChanged: (on) {
        PlayerOsd.setShowResolution(on);
        refresh();
      },
    ),
    _osdItemRow(
      title: '时钟',
      subtitle: '右上角，如 21:55:02',
      value: PlayerOsd.showClock.value,
      masterOn: PlayerOsd.enabled.value,
      onChanged: (on) {
        PlayerOsd.setShowClock(on);
        refresh();
      },
    ),
    _osdItemRow(
      title: '进度时间',
      subtitle: '左下角，如 01:39 / 13:09',
      value: PlayerOsd.showProgress.value,
      masterOn: PlayerOsd.enabled.value,
      onChanged: (on) {
        PlayerOsd.setShowProgress(on);
        refresh();
      },
    ),
    _osdItemRow(
      title: '网速',
      subtitle: '右下角，如 6.3 MB/s',
      value: PlayerOsd.showSpeed.value,
      masterOn: PlayerOsd.enabled.value,
      onChanged: (on) {
        PlayerOsd.setShowSpeed(on);
        refresh();
      },
    ),
  ];
}

/// 屏显分项开关行（总开关关时置灰不可点）
Widget _osdItemRow({
  required String title,
  required String subtitle,
  required bool value,
  required bool masterOn,
  required ValueChanged<bool> onChanged,
}) =>
    SwitchListTile(
      dense: true,
      title: Text(title, style: const TextStyle(fontSize: 14)),
      subtitle: Text(subtitle, style: const TextStyle(fontSize: 12)),
      value: value,
      onChanged: masterOn ? onChanged : null,
    );

/// 通用枚举选择对话框（SimpleDialog，当前值高亮主题色）
Future<T?> showEnumDialog<T>(
  BuildContext context, {
  required String title,
  required List<T> values,
  required String Function(T) label,
  required T current,
}) {
  return showDialog<T>(
    context: context,
    builder: (context) => SimpleDialog(
      title: Text(title, style: const TextStyle(fontSize: 16)),
      children: [
        for (final v in values)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, v),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    label(v),
                    style: TextStyle(
                      fontSize: 14,
                      color: v == current
                          ? Theme.of(context).colorScheme.primary
                          : null,
                      fontWeight:
                          v == current ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
                if (v == current)
                  Icon(Icons.check,
                      size: 18, color: Theme.of(context).colorScheme.primary),
              ],
            ),
          ),
      ],
    ),
  );
}

/// 音量滑条对话框（简化等价：100% 步进）
Future<double?> _showVolumeSliderDialog(
  BuildContext context, {
  required double current,
  required double max,
}) {
  var value = current;
  return showDialog<double>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: const Text('播放器音量', style: TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('${(value * 100).toStringAsFixed(0)}%'),
            TvSlider(
              min: 0,
              max: max,
              // 移动端 max=1.0（0-1 制）：round() 后 divisions=1 会让显示值
              // 吸附到 0/100 两档（Material Slider 对传入 value 也走
              // _discretize）——系统音量 <50% 时 thumb 恒贴最左（真机实锤）。
              // 0-1 域取 100 档与副标题百分数对齐；桌面 130 制维持 1 档/单位。
              divisions: max <= 1.0 ? 100 : max.round(),
              value: value.clamp(0, max),
              onChanged: (v) => setState(() => value = v),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(
              '取消',
              style: TextStyle(color: Theme.of(context).colorScheme.outline),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, value),
            child: const Text('确认'),
          ),
        ],
      ),
    ),
  );
}
