import 'dart:async' show Timer, unawaited;

import 'package:ds_player/models/t4/t4.dart' show T4Quality;
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/plugin/player_kernel/models/play_status.dart'
    show PlayerStatus;
import 'package:ds_player/plugin/player_kernel/player_sheet_callbacks.dart'
    show PlayerSheetCallbacks;
import 'package:ds_player/plugin/mpv_kernel/models/video_fit_type.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/player_scene.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_bottom_bar.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_icons.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_info_overlay.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_osd_overlay.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_progress_bar.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_top_bar.dart';
import 'package:ds_player/services/subtitle/external_sub_controller.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/tv_keys.dart';
import 'package:flutter/services.dart'
    show KeyDownEvent, KeyRepeatEvent, KeyUpEvent;
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

export 'package:ds_player/plugin/player_kernel/player_scene.dart';

/// 共享控制层组合入口（docs/player/CONTROL-BAR-UNIFY-DESIGN.md §3.2）：
/// Stack(顶栏 + 信息浮层(D8) / 进度条 + 底栏) + 全屏常驻锁定悬浮钮（§2.6）。
/// 消费 kernel.showControls + [scene]（D10）；两内核视图瘦身为
/// 「视频 surface + 手势层 + 调用本层」。
///
/// 数据输入 = PlayerKernel（统一状态 Rx）+ buildKernelView 既有回调参数
/// 原样透传（宿主层不感知改造）；showParserButton/onParserTap/sheets 收敛
/// 进本层单一参数面。UiActions 语义 id 统一在本层注册（§2.10，owner =
/// [uiScope]，DebugAutomation `tap <id>` 两内核行为一致）。
class KernelControlLayer extends StatefulWidget {
  const KernelControlLayer({
    super.key,
    required this.kernel,
    required this.title,
    required this.onToggleFullScreen,
    required this.uiScope,
    this.scene = PlayerScene.vod,
    this.kernelLabel,
    this.topBarWrapper,
    this.onPrev,
    this.onNext,
    /// 集数标签 getter（2.1.24 中央控制）：「第12集」或 null（单集/直播
    /// 不传）；顶栏集数 + 中央集数条 + OSD 集数行共用
    this.episodeLabel,
    this.episodeIndex,
    this.episodeTotal,
    /// 首/末集判定 getter（中央三联钮置灰）
    this.hasPrevEpisode,
    this.hasNextEpisode,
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
    this.headSkip = 0,
    this.tailSkip = 0,
    this.onEnterPip,
    this.danmuWidget,
    this.sheets,
    this.externalSub,
    this.showParserButton = false,
    this.onParserTap,
    this.onKernelPick,
  });

  final PlayerKernel kernel;
  final String title;

  /// 全屏切换（全屏页 = 退出，内嵌 = 进全屏；内核视图各自实现路由）
  final VoidCallback onToggleFullScreen;

  /// UiActions owner 名（exo/exo_fs/mpv/mpv_fs，DebugAutomation 分域）
  final String uiScope;

  /// 播放场景（D10）：detail=vod、live=live，缺省 vod
  final PlayerScene scene;

  /// 当前内核名（底栏内核切换钮文案）
  final String? kernelLabel;

  /// 顶栏包装器（桌面 PiP 时宿主包窗口拖拽手势），null 直接渲染
  final Widget Function(Widget topBar)? topBarWrapper;

  final VoidCallback? onPrev;
  final VoidCallback? onNext;

  /// 集数标签 getter（2.1.24 中央控制）：「第12集」或 null
  final String? Function()? episodeLabel;

  /// 当前集下标 getter（0 起）与当前线路总集数 getter（集数进度条用）
  final int? Function()? episodeIndex;
  final int? Function()? episodeTotal;

  /// 首/末集判定 getter（中央三联钮置灰）
  final bool Function()? hasPrevEpisode;
  final bool Function()? hasNextEpisode;

  final VoidCallback? onShowEpisodes;

  /// 全屏「片头」「片尾」按钮回调（透传到底栏；null = 不显示对应按钮）
  final VoidCallback? onRecordIntroSkip;
  final VoidCallback? onRecordOutroSkip;

  /// 全屏「片头」「片尾」按钮长按回调（透传到底栏；null = 长按无动作）
  final VoidCallback? onClearIntroSkip;
  final VoidCallback? onClearOutroSkip;

  /// 全屏「片头」「片尾」按钮标签的实时值（透传到底栏）
  final RxInt? headSkipRx;
  final RxInt? tailSkipRx;
  final List<T4Quality>? qualities;
  final int? Function()? qualityIndex;
  final ValueChanged<int>? onQualityChanged;

  /// 循环模式按钮：图标 getter 实时取宿主当前模式，null 不显示
  final IconData? Function()? repeatIcon;

  /// 播放模式名 getter（文字随模式变，与 repeatIcon 同源；null 回落「循环」）
  final String? Function()? repeatLabel;
  final VoidCallback? onCycleRepeat;

  final ValueChanged<double>? onSpeedChanged;
  final int headSkip;
  final int tailSkip;
  final VoidCallback? onEnterPip;

  /// 弹幕层（非 null = 有弹幕源，顶栏弹幕三钮受此门控）
  final Widget? danmuWidget;
  final PlayerSheetCallbacks? sheets;

  /// 字幕轨状态（横屏全屏顶栏字幕钮显隐判定，透传 KernelTopBar）
  final ExternalSubController? externalSub;
  final bool showParserButton;
  final VoidCallback? onParserTap;

  /// 内核直选回调（null = 内核钮只显示不可点，如桌面恒 MPV）；2026-10-08
  /// 入口由「弹切换面板」改为底栏下拉菜单（与倍速/画质形态统一）
  final ValueChanged<KernelId>? onKernelPick;

  @override
  State<KernelControlLayer> createState() => _KernelControlLayerState();
}

class _KernelControlLayerState extends State<KernelControlLayer> {
  /// TV 遥控键位层（docs/ui/TV-FOCUS-NAV-DESIGN.md §六/§七 + FongMi 基准
  /// 两段式路由）：**仅全屏宿主实例**消费按键；内嵌（详情页）实例对一切
  /// 键 .ignored 放行——内嵌时按键语义由页面焦点决定（选集格移动高亮/
  /// OK 播放、播放器小窗 OK 进全屏），杜绝内嵌层抢焦把页面方向键当成
  /// 「上下切集」的串台（DBBOX5C 实锤：选集板移动即播放、未对准播放器
  /// 却操作到播放器）。
  final FocusNode _tvFocus = FocusNode(debugLabel: 'tvPlayerKeys');

  /// 宿主身份快照：本实例构建时 kernel 是否已处于全屏态（内嵌实例恒
  /// false；全屏页实例恒 true——push 前触发器已置位）。isFullScreen 是
  /// kernel 级共享 Rx，内嵌/全屏两实例都监听得到，不能用它们区分身份。
  late final bool _isFsHost = widget.kernel.isFullScreen.value;

  /// 长按 ←→ 连续进退（自计时，KeyRepeatEvent ROM 差异不可靠）。
  /// FongMi 基准：长按期间**预览累计**（驱动进度条即时跟随），松键一次
  /// 性提交真实 seek——避免每 200ms 一次真实 seek 打卡网络流。
  bool _steppingForward = false;

  /// 长按预览目标位置（秒）；null = 无进行中的长按预览
  int? _seekPreviewSec;

  /// seek 中央 OSD 可见（隐藏态左右键预览的目标时间反馈，1.2s 无更新
  /// 自动隐藏）
  bool _seekOsd = false;
  Timer? _osdTimer;

  /// OK 长按 = 临时倍速播放（YouTube TV 式）：按住 500ms 进入（复用内核
  /// setLongPressStatus：自动×2 或 longPressSpeed，含震动反馈），松开
  /// 恢复原速；未达阈值 = 单击播放/暂停
  Timer? _okHoldTimer;
  bool _okHoldActive = false;

  /// OSD 显示的目标位置（秒）：commitSeek 会清预览值，OSD 需独立持有
  /// 落点数字——否则松手瞬间文本读空显示 00:00（真机实锤）
  int _osdTargetSec = 0;

  void _showSeekOsd() {
    if (!mounted) return;
    setState(() => _seekOsd = true);
    _osdTimer?.cancel();
    _osdTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _seekOsd = false);
    });
  }

  /// 控制栏首按钮（播放/暂停）焦点节点：控制栏弹出时焦点**直接落它**——
  /// 落容器层（_tvFocus 全屏 rect）会让几何遍历无锚点、按钮永远收不到
  /// 焦点（用户实测「没法触发控制栏按钮焦点移动」根因）。FongMi 同款
  /// showControl(view) 语义
  final FocusNode _playBtnNode = FocusNode(debugLabel: 'ctrlPlayBtn');

  late final TvLongPressStepper _stepper = TvLongPressStepper(
    onRepeat: _stepSeek,
  );

  Worker? _ctrlWorker;
  Worker? _fsWorker;

  /// 控制栏弹出 → 焦点落首按钮；隐藏 → 焦点回键位层（隐藏态键位依赖）
  void _onControlsVisibility(bool visible) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (visible) {
        _playBtnNode.requestFocus();
      } else if (!_focusInSubtree) {
        _tvFocus.requestFocus();
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _bindActions();
    // 进全屏时确保键位层持焦（autofocus 是竞争请求，可能输给页面其它
    // 焦点——遥控键位全靠本层持焦，必须兜底）；**退全屏必须释放 OK 长按
    // 加压**：全屏路由销毁时遥控 KeyUp 收不到，加压会永久残留 3x
    //（2026-10-17 偶发「松手仍 3 倍速」通道之一）
    _fsWorker = ever<bool>(widget.kernel.isFullScreen, (fs) {
      if (!fs) {
        _releaseOkHold();
        return;
      }
      if (!_isFsHost) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_focusInSubtree) _tvFocus.requestFocus();
      });
    });
    // 控制栏显隐联动焦点（仅全屏宿主）
    _ctrlWorker = ever<bool>(widget.kernel.showControls, _onControlsVisibility);
  }

  /// 释放 OK 长按加压（幂等）：定时器取消 + 内核侧复位
  void _releaseOkHold() {
    _okHoldTimer?.cancel();
    _okHoldTimer = null;
    if (!_okHoldActive) return;
    _okHoldActive = false;
    unawaited(widget.kernel.cancelLongPressBoost());
  }

  @override
  void didUpdateWidget(covariant KernelControlLayer old) {
    super.didUpdateWidget(old);
    if (old.uiScope != widget.uiScope) {
      UiActions.unbindOwner(old.uiScope);
    }
    _bindActions();
  }

  @override
  void dispose() {
    _ctrlWorker?.dispose();
    _fsWorker?.dispose();
    _stepper.cancel();
    _osdTimer?.cancel();
    // 组件销毁时遥控 KeyUp 可能永不到达：优先释放加压（在 cancel 定时器
    // 之前调用，_okHoldActive 才是真实状态）
    _releaseOkHold();
    _okHoldTimer?.cancel();
    _playBtnNode.dispose();
    _tvFocus.dispose();
    UiActions.unbindOwner(widget.uiScope);
    super.dispose();
  }

  void _stepSeek() {
    final k = widget.kernel;
    final d = k.fastForBackwardDuration.inSeconds;
    final base = _seekPreviewSec ?? k.position.value;
    final total = k.duration.value;
    final target = (_steppingForward ? base + d : base - d)
        .clamp(0, total)
        .toInt();
    _seekPreviewSec = target;
    _osdTargetSec = target;
    // 预览：驱动 position Rx（控制栏可见时进度条跟随）；隐藏态由中央
    // OSD 反馈（不弹控制栏，保持沉浸——FongMi 同款）
    assert(() {
      debugPrint('[TVKEY] stepSeek to=$target');
      return true;
    }());
    k
      ..position.value = target
      ..isSeeking.value = true;
    _showSeekOsd();
  }

  /// 松键提交：把预览位置一次性落盘（长按结束后调用；无预览则空操作）
  void _commitSeek() {
    final target = _seekPreviewSec;
    _seekPreviewSec = null;
    if (target == null) return;
    final k = widget.kernel;
    _osdTargetSec = target;
    assert(() {
      debugPrint('[TVKEY] commitSeek to=$target');
      return true;
    }());
    k.seekTo(Duration(seconds: target), isSeek: false).whenComplete(k.play);
    k.onSeekEnd();
    _showSeekOsd();
  }

  /// 焦点是否在本层子树内（含控制层各钮）——OK 语义分岔依据：
  /// 子树内的焦点项 → 交默认激活（触发该钮）；否则播放/暂停或唤出控制栏
  bool get _focusInSubtree {
    FocusNode? n = FocusManager.instance.primaryFocus;
    while (n != null) {
      if (identical(n, _tvFocus)) return true;
      n = n.parent;
    }
    return false;
  }

  /// 控制栏可见态的左右移动 = **控制层内线性焦点前进/后退**（FongMi 按钮
  /// 排同款语义）。不用几何方向：底栏左右两组之间横跨大空白，几何遍历
  /// 找不到跨组候选会死角（用户实测：暂停→上一集→下一集 三钮循环）。
  /// 线性序 = traversalDescendants（顶栏钮 → 底栏钮 的视觉读序），
  /// 「下一集」的下一位就是「选集」。
  void _moveFocusLinearly(bool forward) {
    final current = FocusManager.instance.primaryFocus;
    if (current == null || !_focusInSubtree) {
      _playBtnNode.requestFocus();
      return;
    }
    final nodes = _tvFocus.traversalDescendants
        .where((n) => n.canRequestFocus && !n.skipTraversal)
        .toList();
    if (nodes.isEmpty) return;
    final i = nodes.indexOf(current);
    if (i < 0) {
      nodes.first.requestFocus();
      return;
    }
    // 端点回绕（用户拍板：到全屏钮继续右 = 回到暂停钮，循环遍历）
    final next = (i + (forward ? 1 : -1)) % nodes.length;
    nodes[next].requestFocus();
  }

  /// 播放器内键位（仅全屏宿主；设计稿 §七 播放器列 + FongMi 两段式路由）：
  /// - 内嵌实例：一切放行——页面焦点语义优先（选集格/播放器小窗 DsFocusable）
  /// - OK：焦点在控制层控件上=激活该项；否则显示时=播放/暂停、隐藏时=唤出
  /// - ↑↓：切上一/下一集（电视宿主传入切台回调同通道）
  /// - ←→：显示时短按移焦点（不同时 seek）；长按=预览累计、松键一次提交；
  ///   隐藏时短按=直接 seek 一步（TvLongPressStepper 自计时）
  /// - MENU：三点面板；媒体播放/暂停/快进快退键直达对应语义
  /// - 控制栏可见期间的任意按键重置自动隐藏计时（FongMi 同款）
  /// - BACK：不经此层（系统返回 → 全屏页 PopScope 退全屏 → 再退播放）
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!_isFsHost) return .ignored;
    final k = widget.kernel;
    final key = event.logicalKey;
    final isDown = event is KeyDownEvent;
    final isUp = event is KeyUpEvent;
    final visible = k.showControls.value && !k.controlsLock.value;
    if (visible) k.hideTaskControls();
    assert(() {
      debugPrint(
          '[TVKEY] $key ${event.runtimeType} host=$_isFsHost vis=$visible');
      return true;
    }());

    if (TvKeys.isOk(key)) {
      // YouTube TV 式语义：单击 = 播放/暂停；**按住 500ms = 临时倍速播
      // 放**（复用内核 setLongPressStatus：速度自动×2 或 longPressSpeed，
      // 松开恢复原速）。控制栏可见且焦点在控件上 = OK 激活该项
      if (visible && _focusInSubtree) return .ignored;
      if (event is KeyRepeatEvent) return .handled;
      if (isDown) {
        // 上一次按下没收到 KeyUp（焦点切换/路由变化吞键）就再按了 OK：
        // 先把残留加压放掉，否则新长按会把 3x 当成基准（永久卡 3x）
        _releaseOkHold();
        _okHoldTimer?.cancel();
        _okHoldTimer = Timer(const Duration(milliseconds: 500), () {
          if (!mounted) return;
          _okHoldActive = true;
          k.setLongPressStatus(true);
        });
        return .handled;
      }
      if (isUp) {
        final wasHolding = _okHoldActive;
        _releaseOkHold();
        // 未达长按阈值 = 单击播放/暂停（长按已在上一步释放并恢复原速）
        if (!wasHolding) k.replayOrToggle();
      }
      return .handled;
    }
    if (TvKeys.isUp(key) || TvKeys.isDown(key)) {
      // 用户拍板（对齐主流 TV/FongMi）：**上=隐藏控制栏（回沉浸态），
      // 下=显示控制栏并落焦首按钮**。可见态再按「下」=焦点重新落首按钮
      // （回「首页」）。切集走控制栏按钮或选集面板
      if (isDown) {
        if (TvKeys.isUp(key)) {
          if (visible) k.controls = false;
        } else {
          k.controls = true;
          _onControlsVisibility(true);
        }
      }
      return .handled;
    }
    if (TvKeys.isLeft(key) || TvKeys.isRight(key)) {
      _steppingForward = TvKeys.isRight(key);
      if (isDown) {
        _stepper.onKeyDown();
        // 显示时长按也进入 seek 预览（stepper 触发 _stepSeek）；单击才是
        // 线性移动焦点——预览开始后（_seekPreviewSec != null）不再移动
        if (visible && _seekPreviewSec == null) {
          _moveFocusLinearly(_steppingForward);
        }
        return .handled;
      }
      if (isUp) {
        final repeated = _stepper.onKeyUp();
        if (repeated) {
          _commitSeek();
        } else if (!visible) {
          // 隐藏态短按：直接 seek 一步（无预览过程）
          _stepSeek();
          _commitSeek();
        }
      }
      return .handled;
    }
    if (TvKeys.isMenu(key)) {
      if (isDown) widget.sheets?.showSettings.call();
      return .handled;
    }
    if (TvKeys.isPlayPause(key)) {
      if (isDown) k.replayOrToggle();
      return .handled;
    }
    if (TvKeys.isRewind(key) || TvKeys.isFastForward(key)) {
      if (isDown) {
        _steppingForward = TvKeys.isFastForward(key);
        _stepSeek();
      }
      return .handled;
    }
    return .ignored;
  }

  /// UiActions 语义 id 统一注册（§2.10）：DebugAutomation 远程点击两内核
  /// 行为完全一致；幂等覆盖
  void _bindActions() {
    final k = widget.kernel;
    final sheets = widget.sheets;
    final showCast = sheets?.showCast;
    UiActions.bindScope(widget.uiScope, {
      'player.play_pause': k.replayOrToggle,
      'player.prev': () => widget.onPrev?.call(),
      'player.next': () => widget.onNext?.call(),
      'player.episodes': () => widget.onShowEpisodes?.call(),
      'player.repeat': () => widget.onCycleRepeat?.call(),
      'player.danmu': () => toggleDanmakuOf(k),
      // 屏显 OSD 总开关（顶栏快捷钮同源；UiActions 泛化 tap 覆盖）
      'player.osd': PlayerOsd.toggleEnabled,
      'player.pip': () => widget.onEnterPip?.call(),
      // DLNA 投屏入口（sheets.showCast 可空：null 时顶栏不渲染按钮，
      // UiActions 同口径不注册——tap 提示不存在属预期）
      'player.cast': ?showCast,
      // 三点总面板（sheets 非空）→ 回退旧跳片头尾对话框
      'player.more': () => sheets?.showSettings.call(),
      if (widget.showParserButton && widget.onParserTap != null)
        'player.parser': () => widget.onParserTap!(),
      // 倍速/画质/比例：菜单钮的循环切换语义（DebugAutomation 无弹层依赖）
      'player.speed': () {
        final list = k.speedList;
        final i = list.indexOf(k.playbackSpeed);
        if (i >= 0) k.setPlaybackSpeed(list[(i + 1) % list.length]);
      },
      'player.quality': () {
        final qs = widget.qualities;
        if (qs != null && qs.length > 1) {
          widget.onQualityChanged?.call(
            ((widget.qualityIndex?.call() ?? 0) + 1) % qs.length,
          );
        }
      },
      'player.fit': () {
        const list = VideoFitType.values;
        final i = list.indexOf(k.videoFit.value);
        k.toggleVideoFit(list[(i + 1) % list.length]);
      },
      'player.lock': () => k.onLockControl(!k.controlsLock.value),
      'player.fullscreen': widget.onToggleFullScreen,
      'player.exit_fullscreen': widget.onToggleFullScreen,
      // 全屏画面旋转循环（0/90/180/270；按钮仅全屏显示，退全屏内核自复位）
      'player.rotate': k.cycleVideoRotation,
      // 唤起控制栏（自动化用）：busy 中手势层存活的验证入口（等价 tap 手势）
      'player.controls_show': () => k.controls = true,
      // 顶栏返回（2026-09-12 宿主语义返回）：全屏=退全屏；非全屏走
      // onHostBackRequest（电视=销毁+切点播），null 回退 pop 宿主路由
      'player.back': () {
        if (k.isFullScreen.value) {
          k.onExitFullScreenRequest?.call();
        } else {
          (k.onHostBackRequest ?? () => Get.back<void>())();
        }
      },
      if (widget.onKernelPick != null)
        // 自动化无参语义：循环切到下一个内核（exo→mpv→ijk，与
        // sheet.video_fit 循环切换范式同构）
        'player.kernel_switch': () {
          const order = [KernelId.exo, KernelId.mpv, KernelId.ijk];
          final cur = Pref.playerKernel;
          widget.onKernelPick!(
              order[(order.indexOf(cur) + 1) % order.length]);
        },
      if (sheets != null) ...{
        'player.danmu_list': sheets.showDanmakuList,
        'player.danmu_settings': sheets.showDanmakuSettings,
      },
      // 字幕轨道面板直达（横屏全屏顶栏钮同源；显隐由按钮 Obx 管，
      // 自动化通道恒注册——无字幕源点开面板即「加载本地」入口）
      if (sheets?.showSubtitle != null)
        'player.subtitle': sheets!.showSubtitle!,
    });
  }

  @override
  Widget build(BuildContext context) {
    // TV 键位层：仅全屏宿主 autofocus 抢焦（OK/菜单在无焦点态可用）；内嵌
    // 实例不抢焦不消费键（页面焦点语义优先）。控制层各钮聚焦后按键沿焦点
    // 链冒泡回本层统一判定
    return Focus(
      focusNode: _tvFocus,
      autofocus: _isFsHost,
      onKeyEvent: _onKey,
      child: LayoutBuilder(
      builder: (context, constraints) => Stack(
        children: [
          // 控制层主体：随 showControls 淡入淡出；锁定时整体失效。
          // isFullScreen 读基类 Rx（桌面全屏走 triggerFullScreen 时即时刷新）
          Positioned.fill(
            child: Obx(() {
              final fs = widget.kernel.isFullScreen.value;
              final visible = widget.kernel.showControls.value &&
                  !widget.kernel.controlsLock.value;
              return IgnorePointer(
                // ExcludeFocus：隐藏时整层不可聚焦——焦点遍历不得落进
                // 隐形按钮（Opacity 只是视觉隐藏，树还在）
                ignoring: !visible,
                child: ExcludeFocus(
                  excluding: !visible,
                  child: AnimatedOpacity(
                  opacity: visible ? 1 : 0,
                  duration: const Duration(milliseconds: 200),
                  child: SafeArea(
                    top: !widget.kernel.removeSafeArea,
                    bottom: !fs,
                    // 左右恒贴边：SafeArea 默认 left/right=true 会把顶/底栏
                    // 整层右推挖孔 inset（沉浸下系统栏归零但 displayCutout
                    // 不归零，横屏左孔机全屏控制栏左侧空一截，画面比例切
                    // 拉伸后画面贴满屏缘对比显形；荣耀/小米双机实锤）。
                    // 控制栏是临时叠加层，贴边是 mockup 设计（自带 8/10px
                    // padding），挖孔物理位置在左缘垂直中点、不与上下栏行
                    // 重叠；MPV 截图钮同款 left:false 先例
                    left: false,
                    right: false,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        // OSD 信息浮层紧贴顶栏下缘右对齐（D8）
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                        if (widget.topBarWrapper != null)
                          widget.topBarWrapper!(
                            KernelTopBar(
                                  kernel: widget.kernel,
                                  title: widget.title,
                                  episodeLabel: widget.episodeLabel,
                                  danmuWidget: widget.danmuWidget,
                                  sheets: widget.sheets,
                                  onEnterPip: widget.onEnterPip,
                                  externalSub: widget.externalSub,
                                ),
                              )
                            else
                              KernelTopBar(
                                kernel: widget.kernel,
                                title: widget.title,
                                episodeLabel: widget.episodeLabel,
                                danmuWidget: widget.danmuWidget,
                                sheets: widget.sheets,
                                onEnterPip: widget.onEnterPip,
                                externalSub: widget.externalSub,
                              ),
                            KernelInfoOverlay(
                              kernel: widget.kernel,
                            ),
                          ],
                        ),
                        // 底部渐变遮罩（mockup .bottom）：透明 → rgba(0,0,0,.62)
                        // @38%，覆盖进度行+按钮行区
                        DecoratedBox(
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [Colors.transparent, Color(0x9E000000)],
                              stops: [0.0, 0.38],
                            ),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              KernelProgressBar(
                              kernel: widget.kernel,
                              scene: widget.scene,
                              headSkip: widget.headSkip,
                              tailSkip: widget.tailSkip,
                            ),
                              KernelBottomBar(
                              kernel: widget.kernel,
                              maxWidth: constraints.maxWidth,
                              isFullScreen: fs,
                              onToggleFullScreen: widget.onToggleFullScreen,
                              scene: widget.scene,
                              kernelLabel: widget.kernelLabel,
                              isVertical: widget.kernel.isVertical.value,
                              // 仅全屏宿主把首按钮接入焦点系统（内嵌时
                              // 焦点归页面，播放钮不参与）
                              firstButtonFocusNode:
                                  _isFsHost ? _playBtnNode : null,
                              onPrev: widget.onPrev,
                              onNext: widget.onNext,
                              onShowEpisodes: widget.onShowEpisodes,
                              onRecordIntroSkip: widget.onRecordIntroSkip,
                              onRecordOutroSkip: widget.onRecordOutroSkip,
                              onClearIntroSkip: widget.onClearIntroSkip,
                              onClearOutroSkip: widget.onClearOutroSkip,
                              headSkipRx: widget.headSkipRx,
                              tailSkipRx: widget.tailSkipRx,
                              qualities: widget.qualities,
                              qualityIndex: widget.qualityIndex,
                              onQualityChanged: widget.onQualityChanged,
                              repeatIcon: widget.repeatIcon,
                              repeatLabel: widget.repeatLabel,
                              onCycleRepeat: widget.onCycleRepeat,
                              onSpeedChanged: widget.onSpeedChanged,
                              showParserButton: widget.showParserButton,
                              onParserTap: widget.onParserTap,
                              onKernelPick: widget.onKernelPick,
                            ),
                          ],
                            ),
                        ), // Container 底部渐变
                      ],
                      ),
                    ),
                  ),
                ),
              );
            }),
          ),
          // 屏显 OSD（2.1.6）：与控制层平级（不进上面 AnimatedOpacity），
          // 控制栏自动隐藏后仍在；显隐只认屏显开关。IgnorePointer：四角
          // 文字不参与命中，手势仍归视频层与控制层
          Positioned.fill(
            child: IgnorePointer(
              child: KernelOsdOverlay(
                kernel: widget.kernel,
                title: widget.title,
                episodeLabel: widget.episodeLabel,
              ),
            ),
          ),
          // 临时倍速 OSD（YouTube TV 式）：按住 OK 期间中央常显当前倍速
          // （longPressStatus Rx 驱动），松开恢复原速即消失；纯提示。
          // 2026-10-18 用户拍板：长按提示全局只留这一处——MPV 视图原有的
          // 顶栏小字「x倍速中」已删（重复且太小），这里不再限定全屏宿主，
          // 内嵌播放同样给出反馈
          Positioned.fill(
            child: Obx(() {
              // 先无条件读 Rx：若先按 _isFsHost 短路，Obx 零依赖即红屏
              final boosting = widget.kernel.longPressStatus.value;
              if (!boosting) {
                return const SizedBox.shrink();
              }
              return IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 24, vertical: 14),
                    decoration: BoxDecoration(
                      // 背景 55%（原 72%）：长按倍速是瞬时提示，不该大面积
                      // 压住画面（2026-10-18 用户要求，与刷剧 chrome 同款）
                      color: const Color(0x8C16161A),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                          color: Colors.white.withValues(alpha: 0.12)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.fast_forward,
                          color: Colors.white,
                          size: 28,
                        ),
                        const SizedBox(width: 12),
                        Text(
                          '${widget.kernel.playbackSpeed}X 倍速播放',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),
          ),
          // 中央暂停指示（FongMi 同款）：**仅 TV 形态**（遥控暂停后控制栏
          // 自动隐藏，防用户「以为卡住了」；2026-10-02 用户拍板手机不显示
          // ——手机暂停反馈靠底栏暂停钮，且切画质/换源等操作会把状态置
          // paused，控制栏 3s 自动隐藏后此图标会在操作中途冒出来扰人）。
          // 全屏暂停且控制栏隐藏时显示；控制栏可见时底栏暂停钮已表达状态，
          // 播放中/内嵌/completed 不显示
          Positioned.fill(
            child: Obx(() {
              final paused =
                  widget.kernel.playerStatus.value == PlayerStatus.paused;
              final controlsVisible = widget.kernel.showControls.value &&
                  !widget.kernel.controlsLock.value;
              if (!PlatformUtils.tvLike ||
                  !_isFsHost ||
                  !paused ||
                  controlsVisible) {
                return const SizedBox.shrink();
              }
              return IgnorePointer(
                child: Center(
                  child: Container(
                    width: 96,
                    height: 96,
                    decoration: BoxDecoration(
                      color: const Color(0xB816161A),
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: Colors.white.withValues(alpha: 0.16)),
                    ),
                    child: const Icon(
                      Icons.pause_rounded,
                      color: Colors.white,
                      size: 52,
                    ),
                  ),
                ),
              );
            }),
          ),
          // ======== 2.1.24 中央三联钮（方案 B）=======
          // 暂停 + 控制栏可见时出现；点播场景；单集只留中央播放键。
          // 不与「电视暂停指示」共享任何守卫（2026-10-02 决定：手机平时
          // 不显示中央暂停图标，指示不动）——仅在同一个 Stack 位置各
          // 自占位，互不影响。按钮自吞点击，空白处透传到底层手势层
          // （控制栏显隐切换照旧）；中央双击播/停逻辑不动。
          Positioned.fill(
            child: Obx(() {
              final kernel = widget.kernel;
              // 场景取自控制层自身的 widget.scene（KernelControlLayer 的
              // PlayerScene 字段，默认 vod；PlayerKernel 上没有 scene）
              final scene = widget.scene;
              // 响应式依赖先在同步段读齐（Obx 条件分支零依赖会红屏）。
              final paused =
                  kernel.playerStatus.value == PlayerStatus.paused;
              // 控制栏可见口径与 TV 指示、主控制层同款（showControls 且未锁定）
              final controlsVisible = kernel.showControls.value &&
                  !kernel.controlsLock.value;
              final label = widget.episodeLabel?.call();
              final idx = widget.episodeIndex?.call();
              final total = widget.episodeTotal?.call();
              final hasPrev = widget.hasPrevEpisode?.call() ?? false;
              final hasNext = widget.hasNextEpisode?.call() ?? false;
              final show = paused &&
                  controlsVisible &&
                  scene == PlayerScene.vod;
              return AnimatedOpacity(
                opacity: show ? 1 : 0,
                duration: const Duration(milliseconds: 150),
                child: IgnorePointer(
                  ignoring: !show,
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // 上一集：多集才显示，首集置灰（点它走原 toast）
                            if (total != null && total > 1)
                              _centerEpisodeBtn(
                                icon: KernelIcons.skipPrev(
                                  size: 20,
                                  color: Colors.white,
                                ),
                                enabled: hasPrev,
                                onTap: widget.onPrev,
                              ),
                            _centerEpisodeBtn(
                              icon: const Icon(
                                Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 28,
                              ),
                              size: 56,
                              circleSize: 56,
                              enabled: true,
                              onTap: kernel.replayOrToggle,
                            ),
                            // 下一集：多集才显示，末集置灰（点它走原 toast）
                            if (total != null && total > 1)
                              _centerEpisodeBtn(
                                icon: KernelIcons.skipNext(
                                  size: 20,
                                  color: Colors.white,
                                ),
                                enabled: hasNext,
                                onTap: widget.onNext,
                              ),
                          ],
                        ),
                        // 集数条（方案 B）：「第12集 · 共40集」+ 细进度条，
                        // 只在多集且集数数据齐全时出现。
                        if (label != null &&
                            idx != null &&
                            total != null &&
                            total > 1)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: _episodeProgressBar(
                              label: label,
                              index: idx,
                              total: total,
                            ),
                          ),
                        // 2.1.32 底部留白：把整坨往上抬。2.1.31 只改小了，
                        // 没挪位置——xu 2026-12-06 截图实锤：竖屏播放器矮，
                        // 「第1集 · 共5集」胶囊底边还是压在底栏正常进度条上。
                        // Center 按整列（含这段留白）居中，视觉上整坨上移
                        // 14dp，集数条底边离进度条留出空，上面也不碰顶栏；
                        // 全屏时只高 14dp，基本看不出来。大小一律不动。
                        const SizedBox(height: 28),
                      ],
                    ),
                  ),
                ),
              );
            }),
          ),
          // seek 中央 OSD（FongMi 同款）：隐藏态左右键的预览反馈——
          // 目标时间 + 方向图标，1.2s 无更新自动隐藏；纯提示不参与命中
          if (_seekOsd)
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 24, vertical: 14),
                    decoration: BoxDecoration(
                      color: const Color(0xB816161A),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                          color: Colors.white.withValues(alpha: 0.16)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _steppingForward
                              ? Icons.fast_forward
                              : Icons.fast_rewind,
                          color: Colors.white,
                          size: 28,
                        ),
                        const SizedBox(width: 12),
                        Text(
                          _osdTimeText,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          // TV 遥控提示卡（原型 04 .pv-hint）：**仅全屏**显示——详情页
          // 预览态控制栏只是触摸辅助，提示卡纯属画面遮挡（主流 TV 预览
          // 即「看一眼+OK 进全屏」的入口，不承载遥控操作）；桌面键盘操作
          // 与遥控同构（tvLike），全屏时同样显示；不参与命中
          if (widget.scene == PlayerScene.vod && PlatformUtils.tvLike)
            Positioned(
              right: 22,
              bottom: 96,
              child: Obx(() {
                final visible = widget.kernel.showControls.value &&
                    !widget.kernel.controlsLock.value &&
                    widget.kernel.isFullScreen.value;
                return IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: visible ? 1 : 0,
                    duration: const Duration(milliseconds: 200),
                    child: _tvKeyHintCard(),
                  ),
                );
              }),
            ),
          // 全屏悬浮钮组（2026-10-09 用户拍板）：横屏 = 右缘垂直居中，
          // 截图钮在锁钮左侧（样式尺寸一致 46 圆）；竖屏 = 左缘垂直居中
          // （右缘是返回手势区勿挡），锁钮靠外、截图钮朝屏幕内。
          // 显隐跟随控制层；锁钮锁定后保持可见（解锁入口），见 _lockButton
          if (widget.kernel.showFsLockBtn ||
              (widget.kernel.capabilities.screenshot &&
                  Pref.showFsScreenshotBtn))
            Positioned(
              right: 12,
              top: 0,
              bottom: 0,
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _screenshotButton(vertical: false),
                    if (widget.kernel.capabilities.screenshot &&
                        Pref.showFsScreenshotBtn &&
                        widget.kernel.showFsLockBtn)
                      const SizedBox(width: 8),
                    _lockButton(vertical: false),
                  ],
                ),
              ),
            ),
          if (widget.kernel.showFsLockBtn ||
              (widget.kernel.capabilities.screenshot &&
                  Pref.showFsScreenshotBtn))
            Positioned(
              left: 34,
              top: 0,
              bottom: 0,
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _lockButton(vertical: true),
                    if (widget.kernel.capabilities.screenshot &&
                        Pref.showFsScreenshotBtn &&
                        widget.kernel.showFsLockBtn)
                      const SizedBox(width: 8),
                    _screenshotButton(vertical: true),
                  ],
                ),
              ),
            ),
        ],
      ),
      ),
    );
  }

  /// seek OSD 文本：目标时间 / 总时长（mm:ss）
  String get _osdTimeText {
    final k = widget.kernel;
    String fmt(int sec) {
      final m = (sec ~/ 60).toString().padLeft(2, '0');
      final ss = (sec % 60).toString().padLeft(2, '0');
      return '$m:$ss';
    }

    return '${fmt(_osdTargetSec)} / ${fmt(k.duration.value)}';
  }

  /// 遥控键位提示卡内容（文案对齐 TvKeys 语义：←→ 移焦点/长按连续进退、
  /// ↑↓ 切集、OK 播放暂停、返回退全屏、菜单更多面板）
  /// 2.1.24 中央三联钮（2.1.31 改小：跳集 44、播放 56；播放键图标 28，
  /// 其余图标 20）：单个圆形按钮。原来跳集 56、播放 76，整坨太大，盖住
  /// 底栏正常进度条（xu 2026-12-06 截图实锤）。
  ///
  /// 结构：外层半透明圆底（点按命中区）+ 内层图标。置灰时图标 38% 透
  /// 明、圆底 50% 透明；点置灰按钮仍触发 onTap——首/末集靠宿主
  /// playPrev/playNext 的原有 toast（「已经是第一集了/最后一集了」），
  /// 这里不拦也不另弹。DsFocusable 包裹走 TV 焦点遍历（onActivate =
  /// 同一 onTap），手机端无焦点时与普通按钮等价。
  Widget _centerEpisodeBtn({
    required Widget icon,
    required bool enabled,
    required VoidCallback? onTap,
    double size = 44,
    double circleSize = 44,
  }) {
    final child = GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        child: Container(
          width: circleSize,
          height: circleSize,
          decoration: BoxDecoration(
            color: const Color(0xB816161A).withValues(
              alpha: enabled ? 0.72 : 0.36,
            ),
            shape: BoxShape.circle,
            border: Border.all(
              color: Colors.white.withValues(alpha: enabled ? 0.16 : 0.08),
            ),
          ),
          child: Opacity(
            opacity: enabled ? 1 : 0.38,
            child: Center(child: icon),
          ),
        ),
      ),
    );
    return DsFocusable(
      // DsFocusable.borderRadius 是 double（圆角半径），内部自行包
      // BorderRadius.circular；这里直接传半径，视觉仍为全圆
      borderRadius: circleSize / 2,
      onActivate: onTap,
      child: child,
    );
  }

  /// 2.1.24 中央集数条（方案 B）：「第12集 · 共40集」+ 细进度条。
  /// 2.1.31 改小（原来字 13、条 180 宽，整坨太大盖住底栏正常进度条）：
  /// 字 12、条 140 宽、胶囊收窄。
  ///
  /// 进度 = (index + 1) / total（本集已看完一半也按集数算，不按播放
  /// 进度）。半透明圆角胶囊底托住文字和进度条，贴在中央按钮下方。
  Widget _episodeProgressBar({
    required String label,
    required int index,
    required int total,
  }) {
    final fraction = total > 0 ? (index + 1) / total : 0.0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xB816161A).withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$label · 共$total集',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 5),
          SizedBox(
            width: 140,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: fraction,
                minHeight: 3,
                backgroundColor: Colors.white.withValues(alpha: 0.25),
                valueColor: AlwaysStoppedAnimation<Color>(
                  AppColors.warning,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tvKeyHintCard() {
    Widget kbd(String label) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(5),
          ),
          child: Text(
            label,
            style: const TextStyle(fontSize: 11, color: Colors.white),
          ),
        );

    Widget row(String keys, String desc) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final k in keys.split(' '))
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: kbd(k),
                ),
              Text(
                desc,
                style: TextStyle(
                  fontSize: 11.5,
                  color: Colors.white.withValues(alpha: 0.88),
                ),
              ),
            ],
          ),
        );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xB816161A),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          row('← →', '移动焦点 · 长按快退/快进'),
          row('↓ / ↑', '呼出 / 隐藏控制栏'),
          row('OK', '播放 / 暂停 · 返回 退全屏'),
        ],
      ),
    );
  }

  /// 全屏常驻锁定钮。横竖屏两个摆位实例互斥渲染（[vertical] 标识自己
  /// 属于哪个摆位），非全屏一律隐藏。
  /// 悬浮钮公共壳（锁/截图同款，2026-10-09 拍板 46×46 大热区）。
  /// ExcludeFocus：右缘独立悬浮件不接入焦点系统——接入后 D-pad 会
  /// 被它截胡（OK 误触=锁定控制层 → 遥控死局），遍历跳过直达右侧
  /// 功能按钮组（用户实测拍板）
  Widget _floatShell({
    required String tooltip,
    required Widget icon,
    required VoidCallback onTap,
    Color? bg,
  }) =>
      SizedBox(
        width: 46,
        height: 46,
        child: ExcludeFocus(
          child: Tooltip(
            message: tooltip,
            child: Material(
              color: bg ?? Colors.black.withValues(alpha: 0.45),
              shape: CircleBorder(
                side:
                    BorderSide(color: Colors.white.withValues(alpha: 0.28)),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onTap,
                child: Center(child: icon),
              ),
            ),
          ),
        ),
      );

  /// 截图悬浮钮（2026-10-09 三内核统一，MPV 原右缘钮退役进共享层）：
  /// 随控制层显隐、锁定态隐藏；点击走 kernel.takeScreenshot（mpv 原生
  /// /Exo·IJK boundary 捕获）
  Widget _screenshotButton({required bool vertical}) {
    if (!widget.kernel.capabilities.screenshot ||
        !Pref.showFsScreenshotBtn) {
      return const SizedBox.shrink();
    }
    return Obx(
      () {
        if (!widget.kernel.isFullScreen.value ||
            widget.kernel.isVertical.value != vertical) {
          return const SizedBox.shrink();
        }
        if (!widget.kernel.showControls.value ||
            widget.kernel.controlsLock.value) {
          return const SizedBox.shrink();
        }
        return _floatShell(
          tooltip: '截图',
          icon: KernelIcons.camera(size: 26),
          onTap: () => widget.kernel.takeScreenshot(),
        );
      },
    );
  }

  Widget _lockButton({required bool vertical}) {
    return Obx(
      () {
        if (!widget.kernel.isFullScreen.value ||
            widget.kernel.isVertical.value != vertical) {
          return const SizedBox.shrink();
        }
        final locked = widget.kernel.controlsLock.value;
        // 显隐完全跟随控制层（含锁定态：tap 唤出锁钮解锁，3s 无操作
        // 随控制栏隐藏，不常驻挡观影）
        if (!widget.kernel.showControls.value) {
          return const SizedBox.shrink();
        }
        // 锁定态底色转主色 + 合锁图标，与未锁定（黑底 + 开锁图标）
        // 形成一眼可辨的状态
        return _floatShell(
          tooltip: locked ? '解除锁定' : '锁定控制层',
          icon: locked
              ? KernelIcons.lock(size: 26)
              : KernelIcons.lockOpen(size: 26),
          onTap: () => widget.kernel.onLockControl(!locked),
          bg: locked ? Theme.of(context).colorScheme.primary : null,
        );
      },
    );
  }
}
