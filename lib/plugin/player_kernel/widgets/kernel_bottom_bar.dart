import 'package:ds_player/models/common/super_resolution_type.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/models/t4/t4.dart' show T4Quality;
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/plugin/mpv_kernel/models/video_fit_type.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_bar_layout.dart';
import 'package:ds_player/plugin/player_kernel/widgets/play_pause_btn.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/player_scene.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_icons.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_progress_bar.dart'
    show KernelTimeLabel;
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart' show Obx, RxInt;
import 'package:material_ui/material_ui.dart';

/// 统一底栏（P5 视觉规格按 docs/player/control-bar-mockup.html 渲染值，
/// docs/player/CONTROLBAR-VISUAL-REWORK.md §2.1）：
/// PlayerBar 左右两段式 + 溢出整体等比缩放；按钮行 padding `2px 8px 6px`。
/// 按钮壳 36 高 / min-width 36 / padding 0 8 / radius 8 / hover 白 12%；
/// 图标 18px 线性族；icon+label 组合 11px 标签、gap 5；文字钮 12px。
///
/// 左组（MPV 原序）：[播放/暂停] [时间胶囊 12px] [上一集] [下一集]
/// 右组横屏（MPV 原序）：[超分*] [选集] [画质] [循环] [解析**] [画面比例*]
/// ‖6px‖ [1.0X] [内核名*** ⌄] ‖6px‖ [⛶ 全屏]；竖屏紧凑（D7，isVertical 或
/// 宽 < 500）右组精选 [1.0X] [选集] [解析] [内核名] [全屏]（无分组间隙）。
///
/// \* 超分/画面比例按 capabilities 能力位渲染（Exo 上消失）；画面比例沿用
/// MPV 空间条件：isFullScreen || isDesktopPip || maxWidth >= 500。
/// \** 解析 = 条件渲染（宿主 showParserButton && onParserTap 非空）。
/// \*** 内核切换文字钮（D6）：mockup 着色 #1677FF，onSwitchKernel 非空才可点
/// （桌面恒 MPV 只显示不可点）。
///
/// scene == live 时场景专属钮（选集/画质/循环/解析）裁掉（D10）；

/// 时间标签按 duration>0 运行时判定，真电视回落 LIVE 徽标；倍速恒显
/// （电视倍速与 MPV 假电视形态对齐，追帧行为内核自理）。
class KernelBottomBar extends StatelessWidget {
  const KernelBottomBar({
    super.key,
    required this.kernel,
    required this.maxWidth,
    required this.isFullScreen,
    required this.onToggleFullScreen,
    this.scene = PlayerScene.vod,
    this.kernelLabel,
    this.isVertical = false,
    this.onPrev,
    this.onNext,
    this.onShowEpisodes,
    this.onRecordIntroSkip,
    this.onRecordOutroSkip,
    this.onClearIntroSkip,
    this.onClearOutroSkip,
    this.headSkipRx,
    this.tailSkipRx,
    this.qualities,
    this.qualityIndex,
    this.onQualityChanged,
    this.repeatIcon,
    this.repeatLabel,
    this.onCycleRepeat,
    this.onSpeedChanged,
    this.showParserButton = false,
    this.onParserTap,
    this.onKernelPick,
    this.firstButtonFocusNode,
  });

  final PlayerKernel kernel;
  final double maxWidth;
  final bool isFullScreen;
  final VoidCallback onToggleFullScreen;
  final PlayerScene scene;
  final String? kernelLabel;
  final bool isVertical;

  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final VoidCallback? onShowEpisodes;

  /// 全屏「片头」「片尾」按钮回调（null = 不显示对应按钮；仅全屏渲染，见 _introSkipBtn/_outroSkipBtn）
  final VoidCallback? onRecordIntroSkip;
  final VoidCallback? onRecordOutroSkip;

  /// 全屏「片头」「片尾」按钮长按回调（null = 长按无动作）
  final VoidCallback? onClearIntroSkip;
  final VoidCallback? onClearOutroSkip;

  /// 全屏「片头」「片尾」按钮标签的实时值（Obx 订阅）：有值显示「片头 X秒」/
  /// 「片尾 X秒」，0 或 null 只显示「片头」/「片尾」
  final RxInt? headSkipRx;
  final RxInt? tailSkipRx;
  final List<T4Quality>? qualities;
  final int? Function()? qualityIndex;
  final ValueChanged<int>? onQualityChanged;

  /// 循环模式：图标视觉恒为 mockup 循环箭头（模式态经宿主 toast 反馈）；
  /// repeatIcon 非空仍是按钮显隐条件（宿主未启用循环时隐藏），null 不显示
  final IconData? Function()? repeatIcon;

  /// 播放模式名 getter（顺序播放/单个循环/列表循环…，与 repeatIcon 同源
  /// 同款 getter 防全屏静态快照）：按钮文字随模式实时变——图标早已实时
  /// 切换而文字恒「循环」名实不符（2026-10-09 用户实锤）；null 回落「循环」
  final String? Function()? repeatLabel;
  final VoidCallback? onCycleRepeat;

  /// 倍速变更收口（宿主层倍速记忆）
  final ValueChanged<double>? onSpeedChanged;

  final bool showParserButton;
  final VoidCallback? onParserTap;

  /// 内核直选（宿主注入 switchKernel；null = 按钮显示不可点——桌面恒
  /// MPV 语义由宿主不注入表达）。2026-10-08 由「弹切换面板」改为下拉
  /// 菜单直选（用户拍板：与倍速/画质/画面比例展开形态统一，电视/点播
  /// ×预览/全屏四场景一致）；不可用内核不灰置，点击由宿主兜底 toast
  final ValueChanged<KernelId>? onKernelPick;

  /// TV 遥控：控制栏弹出时宿主显式落焦的首按钮（播放/暂停）焦点节点；
  /// null = 播放钮不接焦点系统
  final FocusNode? firstButtonFocusNode;

  bool get _compact => isVertical || maxWidth < 500;

  @override
  Widget build(BuildContext context) {
    final caps = kernel.capabilities;
    // 场景专属钮：电视无（D10 矩阵）
    final showEpisodes = onShowEpisodes != null && scene == PlayerScene.vod;
    // 全屏「片头」「片尾」钮：仅全屏点播场景显示（内嵌预览不占位；live 场景无此概念）
    final showRecordIntroSkip =
        isFullScreen && onRecordIntroSkip != null && scene == PlayerScene.vod;
    final showRecordOutroSkip =
        isFullScreen && onRecordOutroSkip != null && scene == PlayerScene.vod;
    final showQuality =
        (qualities?.length ?? 0) > 1 && scene == PlayerScene.vod;
    final showRepeat =
        onCycleRepeat != null && repeatIcon != null && scene == PlayerScene.vod;
    final showParser =
        showParserButton && onParserTap != null && scene == PlayerScene.vod;
    // 画面比例沿用 MPV 既有空间条件
    final showFit = caps.videoFit &&
        (isFullScreen || kernel.isDesktopPip || maxWidth >= 500);
    // 全屏画面旋转（2026-10-17 用户需求）：仅全屏显示（内嵌预览不打扰）；
    // 退出全屏复位由内核 ever 统一处理
    final showRotate = isFullScreen;

    final leftGroup = <Widget>[
      PlayOrPauseButton(
        kernel: kernel,
        focusNode: firstButtonFocusNode,
      ),
      KernelTimeLabel(kernel: kernel, scene: scene),
      if (onPrev != null || onNext != null) ...[
        _BarBtn(
          tooltip: scene == PlayerScene.live ? '上一台' : '上一集',
          onTap: onPrev,
          // 横屏 icon+label 组合（mockup），竖屏左组纯图标
          child: _compact
              ? KernelIcons.skipPrev()
              : _iconLabel(
                  KernelIcons.skipPrev(),
                  scene == PlayerScene.live ? '上一台' : '上一集'),
        ),
        _BarBtn(
          tooltip: scene == PlayerScene.live ? '下一台' : '下一集',
          onTap: onNext,
          child: _compact
              ? KernelIcons.skipNext()
              : _iconLabel(
                  KernelIcons.skipNext(),
                  scene == PlayerScene.live ? '下一台' : '下一集'),
        ),
      ],
    ];

    // 倍速电视恒显（对齐 MPV「假电视」形态：Exo/IJK 真电视 duration=0
    // 曾把倍速一并裁掉，同频道下 MPV 有倍速 Exo 没有——布局分裂实锤
    // 2026-10-07；加速对电视流的追帧行为与 MPV 同构，内核自理）
    final rightGroup = _compact
        ? <Widget>[
            _speedMenu(context),
            if (showEpisodes) _episodeBtn(),
            if (showParser) _parserBtn(),
            _kernelMenu(context),
            _fullscreenBtn(),
          ]
        : <Widget>[
            if (caps.superResolution) _superResolutionMenu(context),
            if (showRecordIntroSkip) Obx(_introSkipBtn),
            if (showRecordOutroSkip) Obx(_outroSkipBtn),
            if (showEpisodes) _episodeBtn(),
            if (showQuality) _qualityMenu(context),
            if (showRepeat) _repeatBtn(),
            if (showParser) _parserBtn(),
            if (showFit) _fitMenu(context),
            if (showRotate) _rotateBtn(),
            // mockup 分组：功能组 ‖6px‖ 1.0X 内核 ⌄ ‖6px‖ 全屏（.bbtn.gap）
            const SizedBox(width: 6),
            _speedMenu(context),
            _kernelMenu(context),
            const SizedBox(width: 6),
            _fullscreenBtn(),
          ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
      child: KernelBarLayout(
        children: [
          Row(mainAxisSize: MainAxisSize.min, children: leftGroup),
          Row(mainAxisSize: MainAxisSize.min, children: rightGroup),
        ],
      ),
    );
  }

  // ===== 按钮壳与组合（mockup .bbtn：36 高/min 36/padding 0 8/radius 8） =====

  /// icon+label 组合：图标旁 11px 中文标签、gap 5
  Widget _iconLabel(Widget icon, String label) => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5,
        children: [
          icon,
          Text(
            label,
            style: const TextStyle(color: Colors.white, fontSize: 11),
          ),
        ],
      );

  /// 全屏「片头」钮（2026-12-03 用户定）：仅全屏点播场景渲染，
  /// 与「选集」同款式（图标+11px 标签）；点一下把当前位置记成本片的
  /// 片头跳过时间，设置里跟着变；记了时间后标签显示「片头 X秒」，
  /// 没记时间只显示「片头」。长按清除本片记下的片头时间（2026-12-05）。
  Widget _introSkipBtn() => _BarBtn(
        tooltip: '片头',
        onTap: onRecordIntroSkip,
        onLongPress: onClearIntroSkip,
        child: _iconLabel(
          const Icon(Icons.fast_forward, size: 18, color: Colors.white),
          headSkipRx != null && headSkipRx!.value > 0
              ? '片头 ${headSkipRx!.value}秒'
              : '片头',
        ),
      );

  /// 全屏「片尾」钮（2026-12-03 用户定）：同上；点一下把当前位置记成本片的
  /// 片尾跳过时间，设置里跟着变；记了时间后标签显示「片尾 X秒」，
  /// 没记时间只显示「片尾」。长按清除本片记下的片尾时间（2026-12-05）。
  Widget _outroSkipBtn() => _BarBtn(
        tooltip: '片尾',
        onTap: onRecordOutroSkip,
        onLongPress: onClearOutroSkip,
        child: _iconLabel(
          const Icon(Icons.skip_next, size: 18, color: Colors.white),
          tailSkipRx != null && tailSkipRx!.value > 0
              ? '片尾 ${tailSkipRx!.value}秒'
              : '片尾',
        ),
      );

  Widget _episodeBtn() => _BarBtn(
        tooltip: '选集',
        onTap: onShowEpisodes,
        child: _iconLabel(KernelIcons.playlist(), '选集'),
      );

  Widget _parserBtn() => _BarBtn(
        tooltip: 'player.parser',
        onTap: onParserTap,
        child: const Text(
          '解析',
          style: TextStyle(color: Colors.white, fontSize: 12),
        ),
      );

  /// 播放模式钮：图标+文字都随宿主播放模式实时切换（Obx 订阅 getter 内
  /// 的模式 Rx），图标为线性族（stop_circle_outlined/playlist_play/
  /// repeat/repeat_one），文字=模式名（顺序播放/单个循环…），视觉规格
  /// 不破坏（11px 标签）
  Widget _repeatBtn() => Obx(
        () => _BarBtn(
          tooltip: '播放模式',
          onTap: onCycleRepeat,
          child: _iconLabel(
            Icon(
              repeatIcon?.call() ?? Icons.repeat,
              size: 18,
              color: Colors.white,
            ),
            repeatLabel?.call() ?? '循环',
          ),
        ),
      );

  Widget _fullscreenBtn() => _BarBtn(
        tooltip: isFullScreen ? '退出全屏' : '全屏',
        onTap: onToggleFullScreen,
        onSecondaryTap: onToggleFullScreen,
        child: Icon(
          isFullScreen ? Icons.fullscreen_exit : Icons.fullscreen,
          size: 18,
          color: Colors.white,
        ),
      );

  /// 全屏画面旋转：点击循环 0°→90°→180°→270°（退出全屏自动复位）
  Widget _rotateBtn() => _BarBtn(
        tooltip: '旋转画面',
        onTap: kernel.cycleVideoRotation,
        child: const Icon(
          Icons.screen_rotation,
          size: 18,
          color: Colors.white,
        ),
      );

  /// 内核下拉直选（与画质/画面比例菜单同款形态）：当前项主题色高亮，
  /// 桌面 IJK 置灰（桥仅 Android；exo=MDK 缺省、MPV 可选）；触摸点开弹
  /// 原生下拉，TV OK 弹选单 sheet（焦点可导航）
  Widget _kernelMenu(BuildContext context) => _tvMenuBtn<KernelId>(
        onActivate: () => _showPickSheet<KernelId>(
          context,
          title: '播放内核',
          entries: [
            for (final id in const [KernelId.exo, KernelId.mpv, KernelId.ijk])
              (value: id, label: id.label),
          ],
          current: Pref.playerKernel,
          onPick: (id) => onKernelPick?.call(id),
        ),
        child: PopupMenuButton<KernelId>(
          tooltip: '内核切换',
          requestFocus: false,
          color: _menuColor,
          itemBuilder: (context) => [
            for (final id in const [KernelId.exo, KernelId.mpv, KernelId.ijk])
              PopupMenuItem<KernelId>(
                height: 35,
                padding: const EdgeInsets.only(left: 30),
                value: id,
                // 桌面平台矩阵（PC 拆包 §4.2）：exo 通道（Windows=MDK）缺省
                // + MPV 可选；IJK 桥仅 Android，桌面置灰
                enabled: !(PlatformUtils.isDesktop && id == KernelId.ijk),
                onTap: () => onKernelPick?.call(id),
                child: Text(
                  id.label,
                  style: TextStyle(
                    color: id == Pref.playerKernel
                        ? _primaryOf(context)
                        : Colors.white,
                    fontSize: 13,
                  ),
                ),
              ),
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                Text(
                  kernelLabel ?? '',
                  style: const TextStyle(
                    color: Color(0xFF1677FF),
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const Icon(
                  Icons.keyboard_arrow_down,
                  size: 14,
                  color: Color(0xFF1677FF),
                ),
              ],
            ),
          ),
        ),
      );

  static const _menuColor = Color(0xCC000000);

  /// 下拉菜单按钮 TV 包装：DsFocusable 提供焦点目标（遍历可达+描边+OK），
  /// PopupMenuButton 整体 ExcludeFocus（其内部焦点节点与 DsFocusable 同
  /// rect 并存会隐形截胡遍历——「焦点到不了选集」根因）。
  /// TV 主路径 = [onActivate] 弹选单 sheet（showAppSheet 焦点陷阱 + 选项
  /// 可聚焦，倍速范式的推广）：PopupMenu 弹出层不为 TV 抢焦点，遥控
  /// 上下仍在控制栏跑（2026-10-09 当贝实锤）——PopupMenu 只留触摸/长按
  /// 路径；触摸点按钮弹原生下拉、OK 走 sheet，两端各得其所
  Widget _tvMenuBtn<T>({
    required Widget child,
    required VoidCallback onActivate,
  }) =>
      DsFocusable(
        borderRadius: 8,
        showBadge: false,
        onActivate: onActivate,
        child: ExcludeFocus(child: child),
      );

  /// TV 选单 sheet（倍速面板范式泛化）：选项大 ListTile 可聚焦 + 当前项
  /// autofocus 落焦 + 对勾标识，OK 选定即关；矮视口 ListView 滚动不溢出
  void _showPickSheet<T>(
    BuildContext context, {
    required String title,
    required List<({T value, String label})> entries,
    required T current,
    required ValueChanged<T> onPick,
  }) {
    showAppSheet<void>(
      context,
      title: title,
      heightFactor: 0.45,
      child: ListView(
        children: [
          for (final e in entries)
            ListTile(
              autofocus: e.value == current,
              focusColor: Theme.of(context)
                  .colorScheme
                  .primary
                  .withValues(alpha: 0.2),
              title:
                  Text(e.label, style: const TextStyle(fontSize: 15)),
              trailing: e.value == current ? const Icon(Icons.check) : null,
              onTap: () {
                Navigator.of(context).pop();
                onPick(e.value);
              },
            ),
        ],
      ),
    );
  }



  Widget _superResolutionMenu(BuildContext context) => Obx(() {
        final type = kernel.superResolutionType.value;
        return _tvMenuBtn<SuperResolutionType>(
        onActivate: () => _showPickSheet<SuperResolutionType>(
          context,
          title: '超分辨率',
          entries: [
            for (final t in SuperResolutionType.values)
              (value: t, label: t.label),
          ],
          current: type,
          onPick: kernel.setShader,
        ),
        child: PopupMenuButton<SuperResolutionType>(
          tooltip: '超分辨率',
          requestFocus: false,
          initialValue: type,
          color: _menuColor,
          itemBuilder: (context) => [
            for (final t in SuperResolutionType.values)
              PopupMenuItem<SuperResolutionType>(
                height: 35,
                padding: const EdgeInsets.only(left: 30),
                value: t,
                onTap: () => kernel.setShader(t),
                child: Text(
                  t.label,
                  style: TextStyle(
                    color: t == type ? _primaryOf(context) : Colors.white,
                    fontSize: 13,
                  ),
                ),
              ),
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            // 2.1.24：光秃秃一个「禁用」会被认成弹幕开关——按 _fitMenu 同款
            // _iconLabel 加图标 +「超分：」前缀，菜单行为不动
            child: _iconLabel(
              const Icon(Icons.auto_fix_high, size: 18, color: Colors.white),
              '超分：${type.label}',
            ),
          ),
          ),
        );
      });

  Widget _qualityMenu(BuildContext context) => Obx(() {
        final qs = qualities ?? const <T4Quality>[];
        // getter 调用（内读宿主 Rx）：面板切画质后底栏显示跟随
        final idx = (qualityIndex?.call() ?? 0).clamp(0, qs.length - 1);
        return _tvMenuBtn<int>(
      onActivate: () => _showPickSheet<int>(
        context,
        title: '画质',
        entries: [
          for (var i = 0; i < qs.length; i++) (value: i, label: qs[i].name),
        ],
        current: idx,
        onPick: (i) => onQualityChanged?.call(i),
      ),
      child: PopupMenuButton<int>(
      tooltip: '画质',
      requestFocus: false,
      initialValue: idx,
      color: _menuColor,
      itemBuilder: (context) => [
        for (var i = 0; i < qs.length; i++)
          PopupMenuItem<int>(
            height: 35,
            value: i,
            onTap: () => onQualityChanged?.call(i),
            child: Text(
              qs[i].name,
              style: TextStyle(
                color: i == idx ? _primaryOf(context) : Colors.white,
                fontSize: 13,
              ),
            ),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Text(
          qs[idx].name,
          style: const TextStyle(color: Colors.white, fontSize: 12),
        ),
      ),
      ),
        );
      });

  Widget _fitMenu(BuildContext context) => Obx(() {
        final fit = kernel.videoFit.value;
        return _tvMenuBtn<VideoFitType>(
        onActivate: () => _showPickSheet<VideoFitType>(
          context,
          title: '画面比例',
          entries: [
            for (final f in VideoFitType.values)
              (value: f, label: f.desc),
          ],
          current: fit,
          onPick: kernel.toggleVideoFit,
        ),
        child: PopupMenuButton<VideoFitType>(
          tooltip: '画面比例',
          requestFocus: false,
          initialValue: fit,
          color: _menuColor,
          itemBuilder: (context) => [
            for (final f in VideoFitType.values)
              PopupMenuItem<VideoFitType>(
                height: 35,
                padding: const EdgeInsets.only(left: 30),
                value: f,
                onTap: () => kernel.toggleVideoFit(f),
                child: Text(
                  f.desc,
                  style: TextStyle(
                    color: f == fit ? _primaryOf(context) : Colors.white,
                    fontSize: 13,
                  ),
                ),
              ),
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            // 图标 + 档位名：纯档位名（「自动」）不可辨识——用户实锤以为
            // 没有画面比例功能
            child: _iconLabel(KernelIcons.aspectRatio(), fit.desc),
          ),
          ),
        );
      });

  /// 倍速钮：OK 弹选单 sheet（_showPickSheet 同款）；触摸长按仍弹原系统
  /// 下拉（PopupMenuButton）
  Widget _speedMenu(BuildContext context) => Obx(
        () => _tvMenuBtn<double>(
          onActivate: () => _showPickSheet<double>(
            context,
            title: '播放倍速',
            entries: [
              for (final speed in kernel.speedList)
                (value: speed, label: '${speed}X'),
            ],
            current: kernel.playbackSpeed,
            onPick: (speed) {
              kernel.setPlaybackSpeed(speed);
              onSpeedChanged?.call(speed);
            },
          ),
          child: PopupMenuButton<double>(
          tooltip: '倍速',
          requestFocus: false,
          initialValue: kernel.playbackSpeed,
          color: _menuColor,
          itemBuilder: (context) => [
            for (final speed in kernel.speedList)
              PopupMenuItem<double>(
                height: 35,
                padding: const EdgeInsets.only(left: 30),
                value: speed,
                onTap: () {
                  kernel.setPlaybackSpeed(speed);
                  onSpeedChanged?.call(speed);
                },
                child: Text(
                  '${speed}X',
                  style: TextStyle(
                    color: speed == kernel.playbackSpeed
                        ? _primaryOf(context)
                        : Colors.white,
                    fontSize: 13,
                  ),
                  semanticsLabel: '$speed倍速',
                ),
              ),
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              '${kernel.playbackSpeed}X',
              style: const TextStyle(color: Colors.white, fontSize: 12),
              semanticsLabel: '${kernel.playbackSpeed}倍速',
            ),
          ),
          ),
        ),
      );

  /// 速度选择面板：showAppSheet 底层弹层（焦点陷阱 P3 已统一），选项
  /// 大 ListTile 可聚焦，当前速度对勾标识；OK 选定即关
  Color _primaryOf(BuildContext context) {
    final cs = ColorScheme.of(context);
    return cs.brightness == Brightness.light ? cs.inversePrimary : cs.primary;
  }
}


/// 底栏按钮壳（mockup .bbtn）：高 36 / min-width 36 / padding 0 8 / radius 8 /
/// hover·按下 `rgba(255,255,255,.12)`。替代 ComBtn（其全局默认值不许动）。
class _BarBtn extends StatelessWidget {
  const _BarBtn({
    required this.child,
    this.tooltip,
    this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
  });

  final Widget child;
  final String? tooltip;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    // TV 遥控：DsFocusable 接入焦点系统（方向遍历可达 + focused 描边视觉 +
    // OK 三键激活 onActivate）；禁用钮（onTap null）不参与焦点遍历。
    // 触摸路径不变（InkWell onTap 原样）
    final core = Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        hoverColor: Colors.white.withValues(alpha: 0.12),
        splashColor: Colors.white.withValues(alpha: 0.12),
        highlightColor: Colors.white.withValues(alpha: 0.12),
        onTap: onTap,
        onLongPress: onLongPress,
        onSecondaryTap: onSecondaryTap,
        child: Container(
          height: 36,
          constraints: const BoxConstraints(minWidth: 36),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.center,
          child: child,
        ),
      ),
    );
    final btn = onTap == null
        ? core
        : DsFocusable(
            borderRadius: 8,
            showBadge: false,
            onActivate: onTap,
            child: core,
          );
    if (tooltip != null) {
      return Tooltip(message: tooltip, child: btn);
    }
    return btn;
  }
}
