import 'dart:async' show Timer;

import 'package:ds_player/plugin/player_kernel/player_sheet_callbacks.dart'
    show PlayerSheetCallbacks;
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/common/widgets/custom_icon.dart'
    show CustomIcons;
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_icons.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_osd_overlay.dart';
import 'package:ds_player/services/cast/cast_service.dart';
import 'package:ds_player/services/subtitle/external_sub_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 弹幕开关统一收口：切基类 Rx + 回写 Pref（设置页 player_tab 同键联动）
void toggleDanmakuOf(PlayerKernel kernel) {
  final v = !kernel.enableShowDanmaku.value;
  kernel.enableShowDanmaku.value = v;
  GStorage.setting.put(SettingBoxKey.enableShowDanmaku, v);
}

/// mockup 激活/选中主色（.ibtn.on / 已播进度）
const _kMockupBlue = Color(0xFF1677FF);

/// mockup 文字 dim：rgba(245,246,248,.72)
const _kDim = Color(0xB8F5F6F8);

/// 统一播放器顶栏（P5 视觉规格按 docs/player/control-bar-mockup.html 渲染值，
/// docs/player/CONTROLBAR-VISUAL-REWORK.md §2.3）：
/// `[← 返回] [标题 Expanded 13px] [时钟(仅横屏全屏，D9)] [弹幕开关]
/// [弹幕列表(全屏)] [弹幕设置(全屏)] [PiP(移动端)] [三点]`，行高 44、
/// 按钮壳 36×36 / radius 8 / gap 4 / hover 白 12%、图标 19px 线性族。
///
/// 弹幕开关常驻（2.1.24）：有弹幕源 = 开/关切换，无弹幕源 = 置灰点开
/// 弹幕列表手动搜索；弹幕列表/设置钮仍只在有弹幕源 + 全屏时出现。
/// 弹幕开关开启态着色 #1677FF（.ibtn.on）。
class KernelTopBar extends StatefulWidget {
  const KernelTopBar({
    super.key,
    required this.kernel,
    required this.title,
    this.danmuWidget,
    this.sheets,
    this.onEnterPip,
    this.externalSub,
    this.episodeLabel,
  });

  final PlayerKernel kernel;
  final String title;

  /// 弹幕层（非 null = 有弹幕源）
  final Widget? danmuWidget;

  /// 播放器面板入口组（弹幕列表/设置/三点），null 不显示对应按钮
  final PlayerSheetCallbacks? sheets;

  /// 移动端画中画
  final VoidCallback? onEnterPip;

  /// 字幕轨状态（横屏全屏字幕钮显隐判定：active/entries/embedded 任一
  /// 非空 = 面板里有轨可选）；null / sheets.showSubtitle null 不显示
  final ExternalSubController? externalSub;

  /// 集数标签 getter（2.1.24 中央控制）：「第12集」或 null；标题旁
  /// 琥珀色显示（多集才传）
  final String? Function()? episodeLabel;

  @override
  State<KernelTopBar> createState() => _KernelTopBarState();
}

class _KernelTopBarState extends State<KernelTopBar> {
  Timer? _clockTimer;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _clockTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted) {
        setState(() => _now = DateTime.now());
      }
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  String get _timeText =>
      '${_now.hour.toString().padLeft(2, '0')}:${_now.minute.toString().padLeft(2, '0')}';

  /// 顶栏按钮壳（mockup .ibtn）：36×36 / radius 8 / hover 白 12% / 图标 19px。
  /// TV 遥控：DsFocusable 接入焦点系统（遍历可达 + focused 视觉 + OK 激活）；
  /// 禁用钮不参与遍历；触摸路径不变
  Widget _ibtn(String tooltip, Widget icon, VoidCallback? onTap,
          {
          // ignore: unused_element_parameter
          bool active = false}) {
    final core = Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        hoverColor: Colors.white.withValues(alpha: 0.12),
        splashColor: Colors.white.withValues(alpha: 0.12),
        highlightColor: Colors.white.withValues(alpha: 0.12),
        onTap: onTap,
        child: SizedBox(
          width: 36,
          height: 36,
          child: Center(child: icon),
        ),
      ),
    );
    return Tooltip(
      message: tooltip,
      child: onTap == null
          ? core
          : DsFocusable(
              borderRadius: 8,
              showBadge: false,
              onActivate: onTap,
              child: core,
            ),
    );
  }

  Widget _iconBtn(String tooltip, IconData icon, VoidCallback? onTap,
          {Color? color}) =>
      _ibtn(tooltip, Icon(icon, size: 19, color: color ?? Colors.white), onTap);

  @override
  Widget build(BuildContext context) {
    final kernel = widget.kernel;
    final hasDanmaku =
        widget.danmuWidget != null && widget.sheets != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
      child: Obx(
        () {
          final fullScreen = kernel.isFullScreen.value;
          // D9：时钟仅横屏全屏；竖屏沉浸式系统状态栏自带时间，省出宽度给标题
          final showClock = fullScreen && !kernel.isVertical.value;
          return Row(
            spacing: 4,
            children: [
              // 返回：全屏 = pop 全屏路由回内嵌；非全屏 = 宿主语义返回
              //（onHostBackRequest：电视=销毁+切点播 tab；null 回退 pop 宿主路由）
              _iconBtn(
                fullScreen ? '退出全屏' : '返回',
                Icons.arrow_back_ios_new,
                fullScreen
                    ? kernel.onExitFullScreenRequest
                    : (kernel.onHostBackRequest ?? () => Get.back<void>()),
              ),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    // 2.1.24 集数标签：标题旁琥珀色「第12集」，多集才传；
                    // 内层 Obx 读 getter 里的 playIndex，切集即跟随
                    if (widget.episodeLabel != null)
                      Obx(() {
                        final label = widget.episodeLabel!();
                        if (label == null) {
                          return const SizedBox.shrink();
                        }
                        return Padding(
                          padding: const EdgeInsets.only(left: 4),
                          child: Text(
                            label,
                            maxLines: 1,
                            style: TextStyle(
                              color: AppColors.warning,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        );
                      }),
                  ],
                ),
              ),
              if (showClock)
                Text(
                  _timeText,
                  style: const TextStyle(
                    color: _kDim,
                    fontSize: 12,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              // 弹幕开关（2.1.24 常驻）：有弹幕源 = 开/关切换；无弹幕源 =
              // 置灰，点它打开弹幕列表面板手动搜索。列表/设置钮仍只在
              // 有弹幕源 + 全屏时出现（见下）。
              if (widget.sheets != null)
                Obx(
                  () => _ibtn(
                    'player.danmu',
                    Icon(
                      kernel.enableShowDanmaku.value
                          ? CustomIcons.dm_on
                          : CustomIcons.dm_off,
                      size: 19,
                      // mockup .ibtn.on：开启态着色主蓝；无弹幕源置灰
                      color: !hasDanmaku
                          ? Colors.white.withValues(alpha: 0.38)
                          : kernel.enableShowDanmaku.value
                              ? _kMockupBlue
                              : Colors.white,
                    ),
                    hasDanmaku
                        ? () => toggleDanmakuOf(kernel)
                        : widget.sheets!.showDanmakuList,
                  ),
                ),
              // 字幕轨道（2026-10-10 用户需求）：横屏全屏直达钮——有字幕轨
              // 才显示（active=字幕显示中 / entries=本会话外挂 / embedded=
              // 面板已见内嵌轨，任一非空）；弹幕开关同款激活态着色。竖屏
              // 全屏不放（顶栏宽度紧，走三点面板），预览态不放
              if (widget.externalSub != null &&
                  widget.sheets?.showSubtitle != null)
                Obx(
                  () {
                    final sub = widget.externalSub!;
                    final has = sub.active.value != null ||
                        sub.entries.isNotEmpty ||
                        sub.embedded.isNotEmpty;
                    if (!fullScreen || kernel.isVertical.value || !has) {
                      return const SizedBox.shrink();
                    }
                    return _ibtn(
                      'player.subtitle',
                      Icon(
                        Icons.subtitles_outlined,
                        size: 19,
                        color: sub.active.value != null
                            ? _kMockupBlue
                            : Colors.white,
                      ),
                      widget.sheets!.showSubtitle!,
                    );
                  },
                ),
              // 屏显 OSD 总开关（2.1.6）：字幕钮同款 _ibtn + 激活态着色，
              // 常驻（不依赖字幕/弹幕源）；点一下开关整个屏显。图标不用
              // ⓘ——用户不知道那是什么意思，改成汉字「显」（屏显的显）
              Obx(
                () => _ibtn(
                  'player.osd',
                  Text(
                    '显',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: PlayerOsd.enabled.value
                          ? _kMockupBlue
                          : Colors.white,
                    ),
                  ),
                  PlayerOsd.toggleEnabled,
                ),
              ),
              if (hasDanmaku && fullScreen) ...[
                _ibtn(
                  'player.danmu_list',
                  KernelIcons.playlist(size: 19),
                  widget.sheets!.showDanmakuList,
                ),
                _iconBtn('player.danmu_settings', CustomIcons.dm_settings,
                    widget.sheets!.showDanmakuSettings),
              ],
              if (PlatformUtils.isMobile)
                _iconBtn('player.pip', Icons.picture_in_picture_outlined,
                    widget.onEnterPip),
              // DLNA 投屏（PiP 与三点之间——输出目标类动作相邻，§3/§4）：
              // TV/盒子自己就是被投目标，isMobile 单条件不够（TV 是 Android
              // 恒 true），必须叠 !isTv；会话 active 高亮主题色
              if (PlatformUtils.isMobile &&
                  !PlatformUtils.isTv &&
                  widget.sheets?.showCast != null)
                Obx(
                  () {
                    final casting = CastService.to.linkState.value ==
                        CastLinkState.casting;
                    return _iconBtn(
                      'player.cast',
                      Icons.cast,
                      widget.sheets!.showCast,
                      color: casting ? Theme.of(context).colorScheme.primary : null,
                    );
                  },
                ),
              if (widget.sheets != null)
                _iconBtn(
                    'player.more', Icons.more_horiz, widget.sheets!.showSettings),
            ],
          );
        },
      ),
    );
  }
}
