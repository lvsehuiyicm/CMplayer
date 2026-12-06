import 'package:ds_player/models/t4/t4.dart' show T4Quality;
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/plugin/player_kernel/player_sheet_callbacks.dart'
    show PlayerSheetCallbacks;
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/plugin/player_kernel/player_scene.dart';
import 'package:ds_player/services/subtitle/external_sub_controller.dart';
import 'package:flutter/widgets.dart'
    show BuildContext, IconData, ValueChanged, Widget;
import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:get/get.dart' show Rx, RxInt;

/// 内核播放视图配置（AUDIT §D4/H6/M7）：buildKernelView 原逐级手抄的
/// 25 参 / 两视图 27 字段扇出收拢单一参数对象——加控制项只改本类与
/// 目标视图，宿主调用面保持稳定。
///
/// 全字段对两内核视图通用；视图不支持的条目按自身能力位/场景裁剪。
class KernelViewConfig {
  const KernelViewConfig({
    required this.title,
    this.kernelLabel,
    /// 播放场景（D10）：detail 缺省 vod、live 页传 live
    this.scene = PlayerScene.vod,
    this.onPrevEpisode,
    this.onNextEpisode,
    /// 集数标签 getter（2.1.24 中央控制）：返回「第12集」或 null（单集/
    /// 直播不传）；getter 而非静态值——全屏路由页不随宿主 body Obx 重建，
    /// 切集后顶栏集数必须跟随（qualityIndex 同款快照陷阱）
    this.episodeLabel,
    /// 当前集下标 getter（0 起，集数进度条用）与当前线路总集数 getter
    this.episodeIndex,
    this.episodeTotal,
    /// 首/末集判定 getter（中央三联钮置灰，与 playPrev/playNext 同口径）
    this.hasPrevEpisode,
    this.hasNextEpisode,
    this.onShowEpisodes,
    this.qualities,
    this.qualityIndex,
    this.onQualityChanged,
    this.headSkip = 0,
    this.tailSkip = 0,
    this.onEditSkip,
    this.onRecordIntroSkip,
    this.onRecordOutroSkip,
    this.onClearIntroSkip,
    this.onClearOutroSkip,
    this.headSkipRx,
    this.tailSkipRx,
    this.onSpeedChanged,
    this.onEnterPip,
    this.danmuWidget,
    /// 弹幕层实时取值 getter（2.1.26）：有数据返回弹幕层、无数据返回
    /// null；getter 而非静态值——全屏路由页不随宿主 body Obx 重建，
    /// 静态 danmuWidget 会把进屏时「匹配未完成 = null」钉死（弹幕下
    /// 完也不显示、顶栏开关恒灰，实锤）。全屏页在 Obx 里调它重建配置；
    /// 不传 = 老宿主静态快照，逐字节不变
    this.danmuWidgetBuilder,
    /// 外挂字幕自绘层状态（SUBTITLE-DESIGN.md §4.4）：宿主传入即挂
    /// SubtitleOverlay（内核视图内部、弹幕层之前）；电视等无字幕场景
    /// 不传即零开销。mpv 管线不消费（渲染走 SubtitleView）
    this.externalSub,
    /// 循环模式按钮（控制栏）：图标实时取值（getter），null 不显示。
    /// 不传静态值——Exo 全屏是独立路由页，静态值会停在进屏时的快照不再刷新
    this.repeatIcon,
    /// 播放模式名 getter（按钮文字随模式变，与 repeatIcon 同源同款防快照）
    this.repeatLabel,
    this.onCycleRepeat,
    /// 竖屏全屏抖音式上下滑切集（up=上滑下一集/单集循环重播本集），null 不启用手势
    this.onSwipeEpisode,
    /// 纯音频源（无视频画面）时的播放器封面（详情页海报），空则黑屏
    this.coverUrl,
    /// 播放器面板入口组（三点/弹幕列表/弹幕设置），null 不显示对应按钮
    this.sheets,
    /// 控制栏「解析」按钮（jx 解析切换，docs/t4/PARSE-MANAGE-DESIGN.md §3.3）：
    /// showParserButton 为 true 且 onParserTap 非空才显示（宿主：当前结果
    /// type==parse 或解析池非空）
    this.showParserButton = false,
    this.onParserTap,
    /// 内核直选回调（P3 起宿主注入，null = 底栏内核钮只显示不可点；
    /// 2026-10-08 入口由「弹切换面板」改为底栏下拉菜单，与倍速/画质/
    /// 画面比例展开形态统一，电视/点播 × 预览/全屏四场景一致）
    this.onKernelPick,
    /// 全屏模式退出回调（KernelFullscreenPage 注入）：非空 = 本视图是全屏
    /// 沉浸页实例，全屏钮/退出手势走它（pop + 当前内核标志复位）而非再进全屏
    this.onExitFullscreen,
    /// 宿主当前内核观察源（detail.rxKernel / live.rxPlayer）：KernelFullscreenPage
    /// 据此在控制栏切换内核后原位重建全屏视图（不 pop 路由，§4.2）。仅全屏
    /// 模式消费，null = 静态全屏页
    this.kernelHolder,
    /// 宿主语义返回（2026-09-12 播放器机制统一）：非全屏顶栏返回按钮走它，
    /// null 回退 Get.back() pop 宿主路由（详情页语义）。电视页注入
    /// 「销毁播放器 + 切回点播 tab」。经 [PlayerKernel.attachCallbacks]
    /// 显式注入，新内核自动继承
    this.onHostBackRequest,
    /// 是否向内核注册全屏入口/退出回调。PiP 覆盖页等「纯播放视图」实例传
    /// false——内核单例的注册表归内嵌/全屏页实例所有，PiP 实例不得抢占
    this.registerEntries = true,
    /// 刷剧模式自定义 chrome（docs/ui/BINGE-WATCH-DESIGN.md §8.2）：
    /// **非空即 binge**——挂载它时视图不挂 KernelControlLayer（单一活层，
    /// 不是 Visibility 隐藏）。默认 null = 标准控制层，零回归
    this.customChrome,
    /// 刷剧 chrome 构造器（宿主注入，经内嵌视图 → KernelFullscreenPage
    /// 透传）：仅全屏页实例消费；非 null 且本次进屏 binge=true 才会被调用
    this.customChromeBuilder,
  });

  /// 播放页标题（共享控制层顶栏）
  final String title;
  final String? kernelLabel;
  final PlayerScene scene;
  final VoidCallback? onPrevEpisode;
  final VoidCallback? onNextEpisode;

  /// 集数标签 getter（2.1.24 中央控制）：「第12集」或 null
  final String? Function()? episodeLabel;

  /// 当前集下标 getter（0 起）与当前线路总集数 getter（集数进度条用）
  final int? Function()? episodeIndex;
  final int? Function()? episodeTotal;

  /// 首/末集判定 getter（中央三联钮置灰）
  final bool Function()? hasPrevEpisode;
  final bool Function()? hasNextEpisode;

  final VoidCallback? onShowEpisodes;
  final List<T4Quality>? qualities;

  /// 当前画质下标 getter（repeatIcon 同款 getter 模式）：全屏路由页不随
  /// 宿主 body Obx 重建，int 快照把进屏时的画质名钉死在底栏——三点面板
  /// 切画质后画面已换而底栏显示不变（2026-10-02 实锤）。getter 直达宿主
  /// Rx，底栏 Obx 消费。
  final int? Function()? qualityIndex;
  final ValueChanged<int>? onQualityChanged;
  final int headSkip;
  final int tailSkip;
  final VoidCallback? onEditSkip;

  /// 全屏「片头」「片尾」按钮回调（宿主 DetailController.recordIntroSkip /
  /// recordOutroSkip）：点一下把当前位置记成本片的片头/片尾跳过时间；
  /// null = 不显示对应按钮
  final VoidCallback? onRecordIntroSkip;
  final VoidCallback? onRecordOutroSkip;

  /// 全屏「片头」「片尾」按钮长按回调（宿主 DetailController.clearIntroSkip /
  /// clearOutroSkip）：长按清除本片记下的片头/片尾跳过时间；null = 长按无动作
  final VoidCallback? onClearIntroSkip;
  final VoidCallback? onClearOutroSkip;

  /// 全屏「片头」「片尾」按钮标签的实时值（宿主 DetailController.headSkipRx /
  /// tailSkipRx）：底栏 Obx 订阅，有值显示「片头 X秒」/「片尾 X秒」，0 只显示
  /// 「片头」/「片尾」；null = 不显示时间（与回调 null 时不显示按钮一致）
  final RxInt? headSkipRx;
  final RxInt? tailSkipRx;
  final ValueChanged<double>? onSpeedChanged;
  final VoidCallback? onEnterPip;
  final Widget? danmuWidget;

  /// 弹幕层实时取值 getter（2.1.26，见构造器注释）
  final Widget? Function()? danmuWidgetBuilder;
  final ExternalSubController? externalSub;
  final IconData? Function()? repeatIcon;
  final String? Function()? repeatLabel;
  final VoidCallback? onCycleRepeat;
  final ValueChanged<bool>? onSwipeEpisode;
  final String? coverUrl;
  final PlayerSheetCallbacks? sheets;
  final bool showParserButton;
  final VoidCallback? onParserTap;
  final ValueChanged<KernelId>? onKernelPick;
  final VoidCallback? onExitFullscreen;
  final Rx<PlayerKernel?>? kernelHolder;
  final VoidCallback? onHostBackRequest;
  final bool registerEntries;
  final Widget? customChrome;
  final Widget Function(BuildContext, PlayerKernel)? customChromeBuilder;
}

/// 本次进屏是否给视图挂自定义 chrome（T1 纯判定，单测直调）：
/// 只有「显式 binge 进入」且宿主确实给了构造器时才替换标准控制层——
/// 任一缺失都回落 KernelControlLayer，保证默认路径逐字节不变
bool useCustomChrome(bool binge, bool hasBuilder) => binge && hasBuilder;

/// 中区竖滑是否切集（三个内核视图共用判据，2026-10-18 收敛）：
/// 标准全屏 = 竖屏视频 + 控制层隐藏（防误触）；刷剧模式（customChrome
/// 非空）= 一律放行，既不看视频比例（横屏剧在刷剧里也是竖屏页面播放，
/// 用户实锤「横屏剧刷不动」），也不看控制层显隐（常显时也要连刷）。
/// 三处视图此前各抄一份，改错一处就漏一个内核——统一收到这里
bool episodeSwipeAllowed({
  required bool fullScreen,
  required bool hasEpisodeHandler,
  required bool isBinge,
  required bool isVertical,
  required bool controlsVisible,
}) {
  if (!fullScreen || !hasEpisodeHandler) return false;
  if (isBinge) return true;
  return isVertical && !controlsVisible;
}

