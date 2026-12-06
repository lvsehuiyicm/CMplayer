import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:ds_player/utils/breakpoints.dart';

import 'dart:ui' as ui;

import 'package:ds_player/models/t4/t4.dart' show PlayType, T4Episode, T4Vod;
import 'package:ds_player/pages/action/action_entry.dart';
import 'package:ds_player/pages/category/category_controller.dart'
    show openClickerCategory;
import 'package:ds_player/common/widgets/clicker_spans.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/common/widgets/pill_button.dart';
import 'package:ds_player/common/widgets/rating_badge.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/pages/danmaku/danmaku_view.dart';
import 'package:ds_player/pages/detail/binge_mode.dart';
import 'package:ds_player/pages/detail/detail_controller.dart';
import 'package:ds_player/pages/detail/episode_panel.dart';
import 'package:ds_player/pages/detail/widgets/cast_sheet.dart'
    show showCastSheet;
import 'package:ds_player/pages/detail/widgets/cover_viewer.dart';
import 'package:ds_player/pages/detail/widgets/detail_dialogs.dart';
import 'package:ds_player/pages/detail/widgets/player_settings_sheet.dart';
import 'package:ds_player/pages/detail/widgets/play_link_dialog.dart';
import 'package:ds_player/plugin/mpv_kernel/models/data_status.dart';
import 'package:ds_player/plugin/player_kernel/kernel_view_config.dart';
import 'package:ds_player/plugin/player_kernel/kernel_view.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart'
    show PlayerKernel;
import 'package:ds_player/plugin/player_kernel/widgets/binge_chrome_layer.dart';
import 'package:ds_player/services/media/idm_downloader.dart';
import 'package:ds_player/services/cast/cast_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/clicker_text.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/source_kind.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/vod_name_text.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';
import 'package:share_plus/share_plus.dart';

/// 详情页：播放器 + 单页详情体（简介/线路/选集一屏滚到底，收藏常驻头部）
class DetailPage extends StatefulWidget {
  const DetailPage({super.key});

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> with WidgetsBindingObserver {
  // 控制器由路由 binding 创建（app_pages.dart），页面只查找
  late final DetailController controller = Get.find<DetailController>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 兜底：action 条目误入详情（历史残留/未收口入口）→ 转 action 流程，
    // 不再显示「暂不支持」死拦截（action 已全面支持）
    if (controller.vod.isAction) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final site = controller.site;
        Get.back<void>();
        openActionEntry(context, site, controller.vod);
      });
      return;
    }
    // 详情页可交互控件注册语义 id（DebugAutomation `tap <id>`）
    UiActions.bindScope('detail', {
      // 横屏详情无 AppBar：页内显式返回（不依赖系统 BACK）
      'detail.back': Get.back<void>,
      'detail.title': () => _showTitleToast(controller),
      'detail.fav': controller.toggleFavorite,
      // 刷剧模式入口（与胶囊/面板同源收口；形态不支持时 enter 内 toast）
      'detail.binge': () => unawaited(BingeMode.enter(controller)),
      'detail.site_chip': () => controller.switchSitePrompt(context),
      'detail.read': () => controller.playEpisode(
        controller.lineIndex.value,
        controller.episodeIndex.value,
      ),
      'detail.link': () => _showPlayLinkDialog(controller),
      'detail.download_video': () => _downloadViaIdm(controller),
      'detail.nextvod': () {
        controller.toggleAutoPlayNextVod();
        setState(() {});
      },
      // 播放器小窗（TV 六问题 #6）：OK=进全屏，与 `action fs` 同通道
      'detail.playarea': () => _enterPlayerFullScreen(controller),
      // 投屏占位区（DLNA-CAST §6 重进同片）：点按弹投屏面板
      'detail.cast_area': () => unawaited(showCastSheet(context, controller)),
      // 封面交互（2026-09-30）：点开放大查看/长按菜单（自动化 id）
      'detail.poster': () => unawaited(
        openCoverViewer(
          context,
          rawUrl: controller.vod.vodPic,
          title: stripNameHtml(controller.vod.vodName),
        ),
      ),
      'detail.poster_menu': () =>
          unawaited(showCoverMenu(context, rawUrl: controller.vod.vodPic)),
    });
  }

  /// 播放器小窗 OK 激活：进全屏（照 debug_automation `fs` case 的入口，
  /// 勿另写第三条全屏路径——TV-FOCUS-FIX-DESIGN.md §三.3a）
  void _enterPlayerFullScreen(DetailController c) {
    final p = c.player;
    if (p?.onEnterFullScreenRequest != null) {
      p!.onEnterFullScreenRequest!.call();
    } else {
      unawaited(p?.triggerFullScreen(status: true));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // autoPiP：退后台自动进画中画（仅 Android、播放中）。走 controller
    // 统一入口：进 PiP 前登记小窗视图（壳子 UI 不进小窗）
    if (state == AppLifecycleState.hidden &&
        Pref.autoPiP &&
        PlatformUtils.isAndroid &&
        controller.playing.value) {
      controller.enterPip();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // 刷剧 pending 进入（未起播时轮询入口注册）：页面销毁即清理，
    // 不留 15s 定时器与迟到进入
    BingeMode.cancelPending();
    UiActions.unbindOwner('detail');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !PlatformUtils.isDesktop,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        final player = c.player;
        if (player != null) {
          player.onPopInvokedWithResult(false, null);
        } else {
          Get.back();
        }
      },
      child: Scaffold(
        body: Obx(() {
          // 无条件先读：短路会让 Obx 漏订阅 loading/lines，页面停在旧状态
          final loading = c.loading.value;
          final error = c.error.value;
          // 书架入口过渡态（2026-09-21 用户需求）：只渲染纯色底 + 进度，
          // 不渲染任何详情内容 —— 用户感知为「点书 → 转一下 → 直接进阅读」。
          // 必须在 error 分支之前判：过渡态下就算 detail 请求失败也不该把
          // 错误页闪给用户（阅读源往往不依赖 detail），跳转由解析流程决定。
          if (c.rxAutoReaderTransition.value) {
            return ColoredBox(
              color: Theme.of(context).brightness == Brightness.dark
                  ? Colors.black
                  : cs.surface,
              child: const Center(
                child: SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
              ),
            );
          }
          // 结构先行：detail 加载中不整页转圈，头部/选集即时可见（各自显示加载态）
          if (error.isNotEmpty && c.lines.isEmpty && !loading) {
            return ErrorRetry(
              c.error.value,
              onRetry: Get.back,
              actionLabel: '返回',
            );
          }
          return Stack(
            children: [
              // 沉浸式背景：封面放大静态模糊 + 暗色遮罩（仅详情区域下方可见）
              Positioned.fill(
                child: ColoredBox(
                  color: Theme.of(context).brightness == Brightness.dark
                      ? Colors.black
                      : cs.surface,
                ),
              ),
              if (c.vod.vodPic.isNotEmpty)
                Positioned.fill(
                  // 重绘隔离（PERF B0-1，先例 app_background.dart：模糊只算一次）
                  child: RepaintBoundary(
                    child: ImageFiltered(
                      imageFilter: ui.ImageFilter.blur(
                        sigmaX: 40,
                        sigmaY: 40,
                        tileMode: TileMode.clamp,
                      ),
                      child: Opacity(
                        opacity: 0.35,
                        child: T4Image(
                          c.vod.vodPic,
                          alignment: Alignment.topCenter,
                        ),
                      ),
                    ),
                  ),
                ),
              SafeArea(
                child: isLandscapeUiForm
                    // 横屏两列布局（TV-DETAIL-TWO-COLUMN-DESIGN.md）：
                    // 小窗+元数据+选集整体自绘，跳过外层全宽播放器区
                    ? Obx(() {
                        final loading = c.loading.value;
                        final hasLines = c.lines.isNotEmpty;
                        final episodes = hasLines
                            ? c
                                  .lines[c.lineIndex.value.clamp(
                                    0,
                                    c.lines.length - 1,
                                  )]
                                  .episodes
                            : const <T4Episode>[];
                        return _tvDetailBody(c, loading, hasLines, episodes);
                      })
                    : Column(
                        children: [
                          _playerArea(c),
                          Expanded(child: _detailBody(c)),
                        ],
                      ),
              ),
            ],
          );
        }),
      ),
    );
  }

  Widget _playerArea(DetailController c, {double? width, double? height}) {
    final mq = MediaQuery.sizeOf(context);
    // 横屏两列布局（TV-DETAIL-TWO-COLUMN-DESIGN.md §三）：小窗尺寸由
    // _tvDetailBody 按可用高/宽响应式计算后传入（16:9）；竖屏分支不传
    // 走全屏宽 16:9 原逻辑
    final w = width ?? mq.width;
    var playerHeight = height ?? (w >= Bp.tablet ? 260.0 : w * 9 / 16);
    if (width == null) {
      // 矮视口适配（TV/手机横屏 540dp 高）：仅竖屏全宽形态需要 ≤50% 上限
      final available = mq.height - MediaQuery.paddingOf(context).top;
      if (playerHeight > available * 0.5) playerHeight = available * 0.5;
    }
    return SizedBox(
      width: width ?? double.infinity,
      height: playerHeight,
      child: Obx(() {
        final player = c.player;
        final busy = c.loading.value || c.resolving.value;
        // 预判阅读源：文案按「内容」而非「播放地址」（§八 P1 预判接线）
        final isReaderKind = resolveSourceKind(c.site) != SourceKind.video;
        // 投屏接管态（DLNA-CAST §6「重进同片」）：本片正投在电视上且本地
        // 无内核——播放区显示投屏占位（封面+状态指路，点按弹投屏面板），
        // 不落入下方「暂无可播放的线路」空态转圈（用户反馈实锤的误导态）
        if (c.castTakeover.value && CastService.to.active) {
          return _CastTakeoverArea(controller: c);
        }
        // 无播放器可挂：阅读源加载期（内核豁免不创建）、无选集或解析失败
        if (player == null) {
          final hint = c.loading.value
              ? '正在加载详情…'
              : isReaderKind && c.resolving.value
              ? '正在加载内容…'
              : '暂无可播放的线路';
          return Container(
            color: Colors.black,
            alignment: Alignment.center,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(
                    color: Colors.white,
                    strokeWidth: 2,
                  ),
                ),
                const SizedBox(height: 8),
                Text(hint, style: const TextStyle(color: Colors.white70)),
              ],
            ),
          );
        }
        // 播放器视图常驻（2026-09-12 机制 1）：busy 期间不再整体替换为
        // loading 容器——手势层活着，嗅探/解析中控制栏照常可唤起
        final view = buildKernelView(
          player,
          KernelViewConfig(
            title: stripNameHtml(c.vod.vodName),
            coverUrl: c.vod.vodPic,
            headSkip: c.headSkip,
            tailSkip: c.tailSkip,
            onEditSkip: c.editSkipPrompt,
            onRecordIntroSkip: c.recordIntroSkip,
            onRecordOutroSkip: c.recordOutroSkip,
            onClearIntroSkip: c.clearIntroSkip,
            onClearOutroSkip: c.clearOutroSkip,
            headSkipRx: c.headSkipRx,
            tailSkipRx: c.tailSkipRx,
            onSpeedChanged: c.persistSpeed,
            onEnterPip: c.enterPip,
            // 弹幕门控（mockup 渲染规则）：无弹幕数据传 null——顶栏弹幕
            // 列表/设置钮不渲染；开关自 2.1.24 起常驻置灰，点它打开
            // 弹幕列表手动搜索（旧「整体不渲染」已废止）
            danmuWidget: c.danmakuHasItems.value ? _danmakuLayer(c) : null,
            // 弹幕层实时取值（2.1.26）：全屏页在 Obx 里调它取现值——进屏
            // 时匹配未完成是 null，匹配完成即重建全屏配置挂弹幕层；小窗
            // 仍走上面静态值（_playerArea 的 Obx 已实时重建）
            danmuWidgetBuilder: () =>
                c.danmakuHasItems.value ? _danmakuLayer(c) : null,
            // 外挂字幕自绘层状态（Exo/IJK 管线消费；mpv 渲染走 SubtitleView）
            externalSub: c.subtitle,
            qualities: c.currentPlayResult.value?.qualities,
            // getter 直达 Rx（repeatIcon 同款）：全屏路由页不随 body Obx
            // 重建，int 快照会把进屏画质钉死在底栏（面板切画质显示不跟）
            qualityIndex: () => c.qualityIndex.value,
            onQualityChanged: c.switchQuality,
            onPrevEpisode: c.playPrev,
            onNextEpisode: c.playNext,
            // 2.1.24 中央控制：顶栏集数 + 中央三联钮/集数条（getter 直达
            // Rx，全屏路由页不随 body Obx 重建时切集仍跟随；单集不传
            // 集数标签——bingeTitleOf 在单集上会回退「第1集」）
            episodeLabel: () {
              if (bingeEpisodeTotalOf(c) <= 1) return null;
              return bingeTitleOf(c);
            },
            episodeIndex: () => c.episodeIndex.value,
            episodeTotal: () => bingeEpisodeTotalOf(c),
            hasPrevEpisode: () => c.hasPrevEpisode,
            hasNextEpisode: () => c.hasNextEpisode,
            repeatIcon: () => c.repeatMode.value.icon,
            // 按钮文字随模式变（图标早已实时切换而文字恒「循环」名实
            // 不符，2026-10-09 用户实锤）；PlayRepeatMode.title 与图标同源
            repeatLabel: () => c.repeatMode.value.title,
            onCycleRepeat: c.cycleRepeatMode,
            onSwipeEpisode: (up) => c.swipeSwitchEpisode(up: up),
            onShowEpisodes: () => showEpisodePanel(context, c),
            sheets: buildPlayerSheetCallbacks(context, c),
            // 控制栏「解析」按钮（仅 jx 解析类，见 showParserButton；
            // 三级透传见 kernel_view）
            showParserButton: c.showParserButton,
            onParserTap: () => c.switchParserPrompt(context),
            // 内核切换（D6→2026-10-08 下拉直选）：底栏内核钮下拉菜单选
            // 定即走 DetailController.switchKernel（面板形态已退役，
            // 与倍速/画质/画面比例展开统一，电视/点播 × 预览/全屏一致）
            onKernelPick: c.switchKernel,
            // 宿主当前内核观察源：全屏中切内核时 KernelFullscreenPage 随其
            // 原位重建（§4.2 原位换面，不 pop 路由）
            kernelHolder: c.rxKernel,
            // 刷剧 chrome 构造器（仅 binge 进屏时被消费）：默认路径不传
            // 该字段之外的一切都与改动前一致
            customChromeBuilder: (ctx, k) => _buildBingeChrome(ctx, k, c),
          ),
        );
        // 播放失败遮罩（2.1.10）：dataStatus==error 时在播放区画错误提示 +
        // 重试按钮（此前只有一条渐隐 toast，消失后是黑播放器）。
        // 只居中一块小卡片，不满铺——卡片外仍可点唤控制栏、切集等手势
        final viewWithError = Stack(
          children: [
            Positioned.fill(child: view),
            Obx(() {
              // 重试进行中（loading/resolving）不遮：busy 圈接管视觉
              // jx 全败也画卡片（2.1.19）：轮询跑完无可播地址时 dataStatus
              // 不是 error，旧条件永远不画，只剩黑屏 + 一条瞬时 toast
              final jxFailed = c.jxAllFailed.value;
              final failed = player.dataStatus.value == DataStatus.error ||
                  jxFailed;
              if (!failed || c.loading.value || c.resolving.value) {
                return const SizedBox.shrink();
              }
              return Align(
                alignment: Alignment.center,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 14,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        jxFailed ? '解析失败' : '播放失败',
                        style: const TextStyle(
                            color: Colors.white, fontSize: 15),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          FilledButton(
                            onPressed: () => c.playEpisode(
                              c.lineIndex.value,
                              c.episodeIndex.value,
                            ),
                            child: const Text('重试'),
                          ),
                          if (jxFailed) ...[
                            const SizedBox(width: 10),
                            OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.white,
                                side: const BorderSide(color: Colors.white54),
                              ),
                              onPressed: () =>
                                  c.switchParserPrompt(context),
                              child: const Text('换解析接口'),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              );
            }),
          ],
        );
        if (!busy) return viewWithError;
        // busy 覆盖层（2026-09-12 机制 1）：手势穿透（IgnorePointer）保证
        // 点击仍到达播放器手势层；控制栏唤起时整体让位，收起后回到等待态
        return Stack(
          children: [
            Positioned.fill(child: viewWithError),
            Obx(() {
              // jx 解析中例外（2.1.21）：解析全程内核都是 loading，旧逻辑
              // 让整个覆盖层给内核转圈让位，「正在试第几个」永远看不到。
              // 解析时覆盖层照常显示（控制栏唤起仍让位）；内核自己的圈
              // 还在，只是不再叠加覆盖层自己的圈，避免双圈。
              final jxResolving = c.resolveStage.value == ResolveStage.jx &&
                  c.resolving.value;
              final kernelBusy =
                  player.dataStatus.value == DataStatus.loading ||
                      player.isBuffering.value;
              if (player.showControls.value ||
                  (!jxResolving && kernelBusy)) {
                return const SizedBox.shrink();
              }
              // busy 中文案只描述「获取播放地址」阶段（详情加载期的
              // 「正在加载详情…」归 player==null 容器专属，避免双文案观感）
              final hint = isReaderKind
                  ? '正在加载内容…'
                  : switch (c.resolveStage.value) {
                      ResolveStage.jx => '正在解析播放地址…',
                      ResolveStage.sniff => '正在嗅探播放地址…',
                      _ => '正在获取播放地址…',
                    };
              return IgnorePointer(
                child: Container(
                  color: Colors.black38,
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 内核忙时不叠加自己的圈（2.1.21）：内核转圈已在，只留文案
                      if (!kernelBusy) ...[
                        // 重绘隔离（PERF B0-1）：转圈 60fps 止步于此
                        const RepaintBoundary(
                          child: SizedBox(
                            width: 26,
                            height: 26,
                            child: CircularProgressIndicator(
                              color: Colors.white,
                              strokeWidth: 2,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                      ],
                      Text(hint, style: const TextStyle(color: Colors.white70)),
                      // jx 轮询进度（2.1.21 竞速口径）：5 个解析器同时试，
                      // 不再是顺序「第几个」——2.1.19 的「第 N/M 个」在竞速下
                      // 恒为「第 5/5 个」，且旧覆盖层让位逻辑让它从未显示；
                      // 手选单个解析器时仍显示正在试谁
                      if (c.resolveStage.value == ResolveStage.jx &&
                          c.tryingParse.value != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          (c.tryingParse.value!.total ?? 1) > 1
                              ? '${c.tryingParse.value!.total} 个解析接口同时尝试中'
                              : '正在试 ${c.tryingParse.value!.name}…',
                          style: const TextStyle(
                              color: Colors.white54, fontSize: 12),
                        ),
                      ],
                      // jx 解析等待中提供手动换解析入口：轮询到慢的/失败的
                      // 解析器时不必干等失败（控制栏唤起后也有解析按钮）
                      if (c.resolving.value && c.showParserButton) ...[
                        const SizedBox(height: 14),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.white70,
                            side: const BorderSide(color: Colors.white24),
                          ),
                          icon: const Icon(Icons.swap_horiz, size: 18),
                          label: const Text(
                            '切换解析接口',
                            style: TextStyle(fontSize: 13),
                          ),
                          onPressed: () => c.switchParserPrompt(context),
                        ),
                      ],
                    ],
                  ),
                ),
              );
            }),
          ],
        );
      }),
    );
  }

  /// 刷剧胶囊显隐（§3.1 入口 A）：竖屏视频源 + 有线路 + 未关开关；
  /// TV/横屏/桌面不提供（刷剧是竖屏形态，与方向机/Rail/遥控焦点打架）。
  /// **未起播也显示**——点入走 pending（先起播再自动进），不是「必须先播」。
  /// 桌面由 isLandscapeUiForm 覆盖，不再单独判 isDesktop（桌面冻结条款）
  bool _showBingePill(DetailController c) {
    final type = c.currentPlayResult.value?.type;
    return Pref.bingeEnabled &&
        !PlatformUtils.isTv &&
        !isLandscapeUiForm &&
        c.lines.isNotEmpty &&
        resolveSourceKind(c.site) == SourceKind.video &&
        // 视频源也可能返回阅读产物（阅读助手类源）：产物为 novel/pics 时
        // 刷剧不成立，胶囊让位（与 BingeMode.blockReason 同口径）
        type != PlayType.novel &&
        type != PlayType.pics &&
        !c.audioTakeover.value &&
        !c.castTakeover.value;
  }

  /// 刷剧 chrome 的自动退出判据（§七 降级矩阵）：阅读形态 / 音乐接管 /
  /// 投屏接管发生后 chrome 不再成立——回详情页说明原因。返回 null = 继续
  String? _bingeAutoExitReason(DetailController c) {
    if (c.audioTakeover.value) return '已切换音乐播放，已退出刷剧';
    if (c.castTakeover.value) return '已投屏播放，已退出刷剧';
    final type = c.currentPlayResult.value?.type;
    if (type == PlayType.novel || type == PlayType.pics) {
      return '当前内容为阅读形态，已退出刷剧';
    }
    return null;
  }

  /// 刷剧 chrome 构造（宿主注入内核层，docs/ui/BINGE-WATCH-DESIGN.md §8.2）：
  /// 数据/动作全从这里进，内核层不 import 宿主。`onBack` 取全屏页实例
  /// 注册的 `onExitFullScreenRequest`——与左上 ‹ / 系统返回同一个
  /// `_exitFullScreen()`（300ms 防抖 + 锁定语义），不自己 pop
  Widget _buildBingeChrome(
    BuildContext ctx,
    PlayerKernel kernel,
    DetailController c,
  ) {
    void exitBinge() {
      final exit = c.player?.onExitFullScreenRequest;
      if (exit != null) {
        // 正常路径：与左上 ‹ / 系统返回同一个 _exitFullScreen()
        //（300ms 防抖 + 锁定语义），chrome 不自己 pop
        exit();
        return;
      }
      // 兜底：内核被接管/销毁导致注册丢失时别把用户困在刷剧页
      Navigator.of(ctx).maybePop();
    }

    // 「全屏观看」（仅横屏视频）：退刷剧 → 等退全屏续体（方向/系统栏/标志
    // 全恢复）走完 → 再走一次标准全屏（此时 isVertical 仍为 false，会锁
    // 横屏并挂标准控制栏）。两件事顺序不能颠倒：内嵌视图的
    // `_fullscreenRouteOpen` 守卫会挡掉续体未完成时的第二次 push
    void fullscreenWatch() {
      final k = c.player;
      if (k == null) return;
      k.onFullscreenExitCompleted = () {
        // 续体完成：让内嵌视图自己走标准全屏（chrome 不带 binge）
        c.player?.onEnterFullScreenRequest?.call();
      };
      exitBinge();
    }

    return BingeChromeLayer(
      kernel: kernel,
      kernelHolder: c.rxKernel,
      title: () => bingeTitleOf(c),
      movieTitle: () => bingeMovieTitleOf(c),
      subtitle: () => bingeSubtitleOf(c),
      episodesLabel: () => bingeEpisodesLabelOf(c),
      onBack: exitBinge,
      onSpeedTap: () => showBingeSpeedSheet(ctx, c),
      onMoreTap: () => showPlayerSettingsSheet(
        ctx,
        c,
        binge: true,
        onExitBinge: exitBinge,
      ),
      onFavTap: c.toggleFavorite,
      isFavorite: () => c.isFavorite.value,
      danmakuState: () =>
          c.danmakuHasItems.value ? c.player?.enableShowDanmaku.value ?? false : null,
      // 2.1.24 常驻：无弹幕源时刷剧弹幕钮也显示，点它打开弹幕列表手动搜索
      onDanmakuListTap: () =>
          buildPlayerSheetCallbacks(ctx, c).showDanmakuList(),
      onShareTap: () => unawaited(c.shareCurrentEpisode()),
      onEpisodesTap: () => showEpisodePanel(ctx, c, binge: true),
      onFullscreenTap: fullscreenWatch,
      onPrev: c.playPrev,
      onNext: c.playNext,
      headSkip: c.headSkip,
      tailSkip: c.tailSkip,
      autoExitReason: () => _bingeAutoExitReason(c),
    );
  }

  /// 弹幕层（有数据时渲染；显隐开关权威在内核视图层——
  /// Exo/MPV 均按 enableShowDanmaku 包 Obx，顶栏开关/设置页同键）
  Widget _danmakuLayer(DetailController c) {
    return Obx(
      () => c.danmakuHasItems.value
          ? DanmakuLayer(controller: c.danmaku)
          : const SizedBox.shrink(),
    );
  }

  /// 单页详情体（需求澄清版）：**滚动区域仅限选集列表**——简介头部/线路行/
  /// 工具行全部固定不滚，仅选集网格滚动（EpisodeBoard 内 Expanded GridView）。
  /// Rx 全部在 Obx builder 同步段读取。
  Widget _detailBody(DetailController c) {
    return Obx(() {
      final loading = c.loading.value;
      final hasLines = c.lines.isNotEmpty;
      // displayLine：查看态优先（切线路胶囊只换列表不播放，2026-10-07）
      final line = hasLines ? c.lines[c.displayLine] : null;
      final episodes = line?.episodes ?? const [];
      // TV/横屏：左右两栏一屏化（原型 03）——左海报+右列（标题/tags/简介/
      // 主按钮行/选集板），选集板吃右栏剩余高度内滚，整页零滚动
      if (isLandscapeUiForm) {
        return _tvDetailBody(c, loading, hasLines, episodes);
      }
      // 矮视口防御（2026-09-26 日志实锤：EpisodeBoard 溢出 62px）：旋转横屏/
      // 分屏等场景下「播放器 50% 上限 + 固定 header」可把选集区压到≈0，
      // EpisodeBoard 固定区（线路+工具行 64px）放不下直接溢出且内容不可达。
      // 可用高 <320 视为矮视口：整页滚动 + 选集板给固定高（内容可达优先）；
      // 正常视口语义不变（header 固定不滚、仅选集网格滚动）。
      // Rx 必须在 Obx 同步段读完再进 LayoutBuilder——builder 在 layout 阶段
      // 调用，其中读 Rx 不注册依赖，切集后选中态不刷新（本次回归实锤，
      // 同 episode_panel.dart L543 注释同款坑）
      final episodeIndex = episodes.isEmpty
          ? 0
          : c.episodeIndex.value.clamp(0, episodes.length - 1);
      // 展示线路取查看态（displayLine）；onSelected 播的正是用户看着的线路。
      // 预览非播放线路时 currentIndex 传 -1：不高亮错位的「当前集」、
      // 分页定位回列表头（组件内 ~/ 分组与 clamp 角标对 -1 均安全）
      final lineIndex = c.displayLine;
      final orderReversed = c.orderReversed.value;
      // header 同样在同步段构造（_header 内直读 isFavorite 等 Rx）
      final header = Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
        child: _header(c),
      );
      return LayoutBuilder(
        builder: (context, cons) {
          Widget board() => EpisodeBoard(
            episodes: episodes,
            currentIndex: lineIndex == c.lineIndex.value ? episodeIndex : -1,
            onSelected: (i) => c.playEpisode(lineIndex, i),
            lines: c.lines,
            currentLine: lineIndex,
            onLineChanged: c.switchPreviewLine,
            orderReversed: orderReversed,
            onToggleOrder: c.toggleOrder,
          );
          if (cons.maxHeight < 320) {
            return SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  header,
                  const SizedBox(height: 12),
                  SizedBox(height: 260, child: board()),
                ],
              ),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              header,
              const SizedBox(height: 12),
              if (loading && !hasLines)
                const Center(
                  child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else if (!hasLines || episodes.isEmpty)
                const Expanded(child: EmptyState('暂无选集'))
              else
                Expanded(child: board()),
            ],
          );
        },
      );
    });
  }

  /// TV/横屏详情体（原型 03 dwrap）：左海报列（150×210 + 海报下按钮排）+
  /// 右列（片名 20dp → tags → 简介 1 行 → 主按钮行 → 选集板 Expanded）。
  /// 演职员行横屏省略（tags/简介点击均可弹影片信息看全量）；矮视口
  /// （540dp，播放器占上半）下一屏放下的取舍：优先选集板高度
  /// 横屏详情页内返回钮（无 AppBar，遥控器/鼠标均可激活；
  /// UiActions detail.back 同款动作）——D-pad 焦点遍历的第一站
  Widget _tvBackButton(ColorScheme cs) {
    return DsFocusable(
      borderRadius: 999,
      showBadge: false,
      onActivate: Get.back<void>,
      child: Material(
        color: cs.surfaceContainerHigh,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: Get.back<void>,
          child: SizedBox(
            width: 38,
            height: 38,
            child: Icon(Icons.arrow_back, size: 20, color: AppColors.text1),
          ),
        ),
      ),
    );
  }

  Widget _tvDetailBody(
    DetailController c,
    bool loading,
    bool hasLines,
    List<T4Episode> episodes,
  ) {
    final cs = Theme.of(context).colorScheme;
    final kind = resolveSourceKind(c.site);
    final isReader = kind != SourceKind.video;
    if (loading && !hasLines) {
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    // v2 布局（TV-DETAIL-TWO-COLUMN-DESIGN.md，主流对齐 FongMi leanback）：
    // 上区 = 视频小窗 + 右元数据列（要素与竖屏一致：片名/收藏/tags/
    // 导演·主演/操作行/简介）；下区 = EpisodeBoard 全宽（线路/工具/选集网格）
    //
    // 上区尺寸响应式（2026-10-16 用户实锤重设计「预览区域过小」）：旧实现
    // 固定 225 高 + 400×225 视窗——1080p 大屏只占 21% 宽。主流（爱奇艺/
    // B 站/FongMi）预览窗占屏宽 45%+：上区按可用高 52% 起（上限给选集板
    // 保 300），视频窗 16:9 铺满上区，宽度上限为内容区 56%（右侧元数据列
    // 保 44%+）；矮视口（TV/手机横屏 540dp）clamp 到 160 起步不挤压选集板
    final mq = MediaQuery.sizeOf(context);
    final available = mq.height - MediaQuery.paddingOf(context).top;
    final maxTop = math.max(160.0, available - 300);
    final topH = (available * 0.52).clamp(160.0, maxTop);
    final winW = math.min(topH * 16 / 9, (mq.width - 32) * 0.56);
    final winH = winW * 9 / 16;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: SizedBox(
            height: topH,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: winW,
                  height: winH,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        // 播放器小窗接焦点（TV 六问题 #6 根修）：PlatformView
                        // 不参与焦点树，外包 DsFocusable 承接 D-pad；focusScale
                        // 1.0 不动 transform（PlatformView 合成安全），焦点
                        // 视觉只留描边+光晕。
                        // 阅读形态（小说/漫画）必须绕开：DsFocusable 焦点
                        // 原子化（descendantsFocusable=false）会把内嵌阅读
                        // 器的 Focus 整体禁掉——阅读器 OK/方向键位全死（四期
                        // 用户实锤），阅读器自管焦点无需此承接
                        child: isReader
                            ? _playerArea(c, width: winW, height: winH)
                            : DsFocusable(
                                borderRadius: 12,
                                showBadge: false,
                                focusScale: 1.0,
                                onActivate: c.player == null
                                    ? null
                                    : () => _enterPlayerFullScreen(c),
                                child:
                                    _playerArea(c, width: winW, height: winH),
                              ),
                      ),
                      // 返回钮浮层（视频区左上角，与全屏返回语义一致）
                      Positioned(
                        left: 10,
                        top: 10,
                        child: _tvBackButton(cs),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 16),
                // 元数据列超高时内部滚动（音乐源等脏元数据可超 topH 高）
                Expanded(
                  child: SingleChildScrollView(
                    child: _tvMetaColumn(c, cs, isReader),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Obx(() {
              final loadingNow = c.loading.value;
              final linesNow = c.lines;
              // displayLine：查看态优先（切线路胶囊只换列表不播放）
              final displayLine = c.displayLine;
              final epsNow = linesNow.isEmpty
                  ? const <T4Episode>[]
                  : linesNow[displayLine].episodes;
              if (loadingNow && epsNow.isEmpty) {
                return const Center(
                  child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                );
              }
              if (epsNow.isEmpty) return const EmptyState('暂无选集');
              return EpisodeBoard(
                episodes: epsNow,
                // 预览非播放线路时不高亮错位的「当前集」（-1 对组件安全）
                currentIndex: displayLine == c.lineIndex.value
                    ? c.episodeIndex.value.clamp(0, epsNow.length - 1)
                    : -1,
                onSelected: (i) => c.playEpisode(displayLine, i),
                lines: linesNow,
                currentLine: displayLine,
                onLineChanged: c.switchPreviewLine,
                orderReversed: c.orderReversed.value,
                onToggleOrder: c.toggleOrder,
              );
            }),
          ),
        ),
      ],
    );
  }

  /// 横屏详情元数据列（要素与竖屏 header 一致，不缺项）：片名+收藏 /
  /// tags / 导演·主演（阅读源=作者，词条可点）/ 操作行（源 chip+链接/
  /// 下载/续播；阅读源=阅读+下载书）/ 简介（内联展开/超长弹窗）
  Widget _tvMetaColumn(
    DetailController c,
    ColorScheme cs,
    bool isReader,
  ) {
    return Obx(() {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 片名（点击 toast 全名）+ 收藏心
          Row(
            children: [
              Expanded(
                child: DsFocusable(
                  showBadge: false,
                  onActivate: () => _showTitleToast(c),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _showTitleToast(c),
                    child: Text(
                      stripNameHtml(c.vod.vodName),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 18,
                        height: 1.2,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _favButton(c),
            ],
          ),
          const SizedBox(height: 5),
          _headerTagsRow(c),
          if (c.vod.director.isNotEmpty || c.vod.actor.isNotEmpty) ...[
            const SizedBox(height: 5),
            _VodMeta(c, isReader),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              Flexible(flex: 100, child: _siteChip(c, cs)),
              const Spacer(flex: 1),
              const SizedBox(width: 6),
              if (isReader) ...[
                SizedBox(
                  height: 26,
                  child: PillButton(
                    '阅读',
                    selected: true,
                    onTap: () =>
                        c.playEpisode(c.lineIndex.value, c.episodeIndex.value),
                    trailing: const Icon(
                      Icons.menu_book_outlined,
                      size: 13,
                      color: Colors.white,
                    ),
                  ),
                ),
              ] else ...[
                _headerIconButton(
                  Icons.link,
                  onTap: () => _showPlayLinkDialog(c),
                ),
                const SizedBox(width: 6),
                _headerIconButton(
                  Icons.download_outlined,
                  onTap: () => _downloadViaIdm(c),
                ),
                const SizedBox(width: 6),
                _headerIconButton(
                  Icons.next_plan_outlined,
                  active: Pref.autoPlayNextVod,
                  onTap: () {
                    c.toggleAutoPlayNextVod();
                    setState(() {});
                  },
                ),
              ],
            ],
          ),
          if (c.vod.content.isNotEmpty) ...[
            const SizedBox(height: 5),
            _ExpandableText(c: c),
          ],
        ],
      );
    });
  }

  /// 统一紧凑头部（影视/小说/漫画一套骨架）：封面 + 右列五层——
  /// ①标题+收藏 ②tags ③作者/演职员行 ④操作行(源chip+阅读/下载) ⑤简介
  /// 封面 96×134→84×120 压低头部下限，行距统一 4-5px 拉满紧凑感
  Widget _header(DetailController c) {
    final cs = Theme.of(context).colorScheme;
    // 源类型预判（§3.6/§八 P1）：仅 UI 预判，协议前缀仍是最终裁判
    final kind = resolveSourceKind(c.site);
    final isReader = kind != SourceKind.video;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Column(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: c.vod.vodPic.isEmpty
                  ? Container(
                      width: 84,
                      height: 120,
                      color: cs.surfaceContainerHighest,
                      child: const Icon(Icons.movie_outlined),
                    )
                  : GestureDetector(
                      // 封面交互（2026-09-30）：点开放大查看，长按操作菜单
                      onTap: () => unawaited(
                        openCoverViewer(
                          context,
                          rawUrl: c.vod.vodPic,
                          title: stripNameHtml(c.vod.vodName),
                        ),
                      ),
                      onLongPress: () => unawaited(
                        showCoverMenu(context, rawUrl: c.vod.vodPic),
                      ),
                      child: T4Image(c.vod.vodPic, width: 84, height: 120),
                    ),
            ),
            const SizedBox(height: 5),
            // 海报下小按钮排（24×24 与收藏钮同尺寸）：后续新按钮直接续排
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _headerIconButton(
                  Icons.link,
                  onTap: () => _showPlayLinkDialog(c),
                ),
                const SizedBox(width: 8),
                // IDM+ 下载（批次 #1）：仅视频类（小说/漫画走阅读器下载）
                if (resolveSourceKind(c.site) == SourceKind.video)
                  _headerIconButton(
                    Icons.download_outlined,
                    onTap: () => _downloadViaIdm(c),
                  ),
                // 续播开关（todo9#3）：开启后本部播完自动进入并播放来源
                // 列表的下一部（点播分类/首页 feed 入口注册了列表）
                const SizedBox(width: 8),
                _headerIconButton(
                  Icons.next_plan_outlined,
                  active: Pref.autoPlayNextVod,
                  onTap: () {
                    c.toggleAutoPlayNextVod();
                    setState(() {});
                  },
                ),
              ],
            ),
          ],
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ① 标题行：片名 1 行省略（点击 toast 全名）+ 收藏心形小钮（居右）
              Row(
                children: [
                  Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _showTitleToast(c),
                      child: Text(
                        stripNameHtml(c.vod.vodName),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 15,
                          height: 1.25,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _favButton(c),
                ],
              ),
              const SizedBox(height: 5),
              // ② tags：备注集数/类型/年份/地区/语言/评分（苹果CMS标准位）。
              // 恒单行（Row+Flexible 均摊上限）：任一 tag 超长（不规范源把
              // 整段文字塞备注/类型）只在本行内省略，不换行不撑高固定头
              // 部；点 tag 弹影片信息看完整（与演职员行同口径）
              _headerTagsRow(c),
              // ③ 作者/演职员行（无则整行不渲染）
              if (c.vod.director.isNotEmpty || c.vod.actor.isNotEmpty) ...[
                const SizedBox(height: 4),
                _VodMeta(c, isReader),
              ],
              const SizedBox(height: 5),
              // ④ 操作行：源 chip 居左 + 开始阅读/下载 居右（阅读源）。
              // chip 与 Spacer 按 100:1 抢剩余宽度——chip 几乎拿满可用
              // 空间（内部省略号只兜极端长源名），Spacer 仅留最小右对齐
              // 弹量；均分会把 chip 砍半导致源名无谓截断（实锤踩坑）
              Row(
                children: [
                  Flexible(flex: 100, child: _siteChip(c, cs)),
                  const Spacer(flex: 1),
                  const SizedBox(width: 6),
                  if (isReader) ...[
                    SizedBox(
                      height: 26,
                      child: PillButton(
                        '阅读',
                        selected: true,
                        onTap: () => c.playEpisode(
                          c.lineIndex.value,
                          c.episodeIndex.value,
                        ),
                        trailing: const Icon(
                          Icons.menu_book_outlined,
                          size: 13,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ] else if (_showBingePill(c)) ...[
                    // 刷剧模式入口（docs/ui/BINGE-WATCH-DESIGN.md §3.1 入口 A）：
                    // 竖屏视频源操作行右侧空位；TV/横屏/桌面不提供（形态边界）
                    SizedBox(
                      height: 26,
                      child: PillButton(
                        '刷剧',
                        selected: true,
                        onTap: () => unawaited(BingeMode.enter(c)),
                        trailing: const Icon(
                          Icons.play_arrow_rounded,
                          size: 13,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              // ⑤ 简介小字塞进封面右侧空白（短溢出内联展开/超长弹窗）
              if (c.vod.content.isNotEmpty) ...[
                const SizedBox(height: 4),
                _ExpandableText(c: c),
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// 片名超长被省略时点击看全名：默认 2s 读不完长名，按字数延长（封顶 6s）
  void _showTitleToast(DetailController c) {
    final name = stripNameHtml(c.vod.vodName);
    SmartDialog.showToast(
      name,
      displayTime: Duration(
        milliseconds: 2000 + (name.length * 120).clamp(0, 4000).toInt(),
      ),
    );
  }

  /// 头部 tags 行：恒单行。文本 tag 均摊行宽上限（短者完整、超长者省略），
  /// 评分胶囊固定宽不参与压缩（内部 Text 无行数保护，压窄会换行）
  Widget _headerTagsRow(DetailController c) {
    void info() => showVodInfoDialog(
      c.vod,
      site: c.site,
      fromRoute: ModalRoute.of(context),
    );
    final tags = [
      if (c.vod.vodRemarks.isNotEmpty)
        _tag(context, c.vod.vodRemarks, onTap: info),
      if (c.vod.vodClass.isNotEmpty) _tag(context, c.vod.vodClass, onTap: info),
      if (c.vod.year.isNotEmpty) _tag(context, c.vod.year, onTap: info),
      if (c.vod.area.isNotEmpty) _tag(context, c.vod.area, onTap: info),
      if (c.vod.lang.isNotEmpty) _tag(context, c.vod.lang, onTap: info),
    ];
    return Row(
      children: [
        for (var i = 0; i < tags.length; i++) ...[
          if (i > 0) const SizedBox(width: 5),
          Flexible(child: tags[i]),
        ],
        const SizedBox(width: 5),
        RatingBadge(score: c.vod.score),
      ],
    );
  }

  /// 收藏心形小钮（24×24，选中填主色）：切换瞬间心形以 easeOutBack 弹入
  /// （AnimatedSwitcher 按 key 变化自动重播，无需控制器）
  Widget _favButton(DetailController c) {
    final cs = Theme.of(context).colorScheme;
    final fav = c.isFavorite.value;
    return DsFocusBox(
      onActivate: c.toggleFavorite,
      child: Material(
        color: fav ? cs.primary : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(6),
          side: BorderSide(color: fav ? cs.primary : AppColors.border),
        ),
        child: InkWell(
          customBorder: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
          ),
          onTap: c.toggleFavorite,
          child: SizedBox(
            width: 24,
            height: 24,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 260),
              switchInCurve: Curves.easeOutBack,
              switchOutCurve: Curves.easeIn,
              transitionBuilder: (child, anim) =>
                  ScaleTransition(scale: anim, child: child),
              child: Icon(
                fav ? Icons.favorite : Icons.favorite_border,
                key: ValueKey<bool>(fav),
                size: 14,
                color: fav ? Colors.white : AppColors.gold,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 头部小图标钮家族（24×24 描边框 + 金色图标，与收藏钮同一语言）：
  /// 海报下按钮排与操作行共用，后续新按钮优先复用
  Widget _headerIconButton(
    IconData icon, {
    required VoidCallback onTap,
    bool active = false,
  }) {
    final color = active
        ? Theme.of(context).colorScheme.primary
        : AppColors.gold;
    return DsFocusBox(
      onActivate: onTap,
      child: Material(
        color: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(6),
          side: BorderSide(color: active ? color : AppColors.border),
        ),
        child: InkWell(
          customBorder: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
          ),
          onTap: onTap,
          child: SizedBox(
            width: 24,
            height: 24,
            child: Icon(icon, size: 14, color: color),
          ),
        ),
      ),
    );
  }

  /// IDM+ 下载（单集/整剧三选）：直链未就绪 toast 引导先播放；选择后调起
  /// （未装 IDM+ 系下载器回落系统分享面板）。单集直链/headers 取值与
  /// 「播放地址」弹窗同口径；整剧走 url_list 批量协议逐集解析直链
  Future<void> _downloadViaIdm(DetailController c) async {
    final epCount = c.lines.isEmpty
        ? 0
        : c.lines[c.lineIndex.value.clamp(0, c.lines.length - 1)]
            .episodes
            .length;
    if (epCount == 0) {
      SmartDialog.showToast('选集未加载，请稍候');
      return;
    }
    final scope = await _chooseDownloadScope();
    if (scope == null || !mounted) return;
    if (scope == 'pick') {
      final picked = await _pickEpisodesDialog(c);
      if (picked.isEmpty || !mounted) return;
      await _downloadPickedViaIdm(c, picked);
      return;
    }
    final result = c.currentPlayResult.value;
    if (result == null) {
      SmartDialog.showToast('请先播放获取视频直链');
      return;
    }
    final url = c.qualityUrlOf(result);
    if (url.isEmpty) {
      SmartDialog.showToast('请先播放获取视频直链');
      return;
    }
    final launched = await IdmDownloader.download(url, result.headers,
        filename: _idmFilenameOf(c, url));
    if (!launched) {
      await SharePlus.instance.share(
        ShareParams(text: url, title: '未检测到 IDM+，选择其他下载器'),
      );
    }
  }

  /// 下载范围三选弹窗（当前集/选集下载/取消）——UiActions 语义 id 供自动化
  Future<String?> _chooseDownloadScope() {
    UiActions.bindScope('dialog', {
      'dialog.confirm': () => Get.back<String>(result: 'current'),
      'dialog.pick': () => Get.back<String>(result: 'pick'),
      'dialog.cancel': () => Get.back<String>(result: ''),
    });
    try {
      return showDialog<String>(
        context: context,
        builder: (_) => AlertDialog(
          content: const Text('调起 IDM+ 下载？\n当前集单条下载；选集下载先勾选'
              '要下载的集（仅勾选的集会解析直链，解析类/嗅探类集自动跳过）。'),
          actions: [
            dialogActionRow([
              TextButton(
                onPressed: () => Get.back<String>(result: ''),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Get.back<String>(result: 'pick'),
                child: const Text('选集下载'),
              ),
              FilledButton(
                autofocus: true,
                onPressed: () => Get.back<String>(result: 'current'),
                child: const Text('当前集'),
              ),
            ]),
          ],
        ),
      );
    } finally {
      UiActions.unbindOwner('dialog');
    }
  }

  /// 选集多选弹窗：勾选要批量下载的集（当前查看线路，所见即所得），
  /// 默认全不选，全选/清空一键切换；返回勾选集索引（空/取消返回空集）
  Future<Set<int>> _pickEpisodesDialog(DetailController c) {
    final lineIdx = c.displayLine;
    final line = c.lines[lineIdx];
    final picked = <int>{};
    return showDialog<Set<int>>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (context, setState) {
          void toggleAll() => setState(() => picked.length == line.episodes.length
              ? picked.clear()
              : picked.addAll(
                  List.generate(line.episodes.length, (i) => i)));
          return AlertDialog(
            title: Text('选集下载（${line.name}）'),
            content: SizedBox(
              width: double.maxFinite,
              // 横屏矮视口防溢出规范：限高滚动
              child: SingleChildScrollView(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (var i = 0; i < line.episodes.length; i++)
                      FilterChip(
                        label: Text(line.episodes[i].name),
                        selected: picked.contains(i),
                        onSelected: (v) =>
                            setState(() => v ? picked.add(i) : picked.remove(i)),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: toggleAll,
                child: Text(
                    picked.length == line.episodes.length ? '清空' : '全选'),
              ),
              TextButton(
                onPressed: () => Get.back<Set<int>>(result: picked),
                child: Text('下载 ${picked.length} 集'),
              ),
            ],
          );
        },
      ),
    ).then((v) => v ?? <int>{});
  }

  /// 勾选集批量下载：进度弹窗（Obx 驱动，可取消）内逐集解析直链，完成后
  /// url_list 协议批量调起；取消/全跳过不调起
  Future<void> _downloadPickedViaIdm(
      DetailController c, Set<int> picked) async {
    final lineIdx = c.displayLine;
    final idxs = picked.toList()..sort();
    final progress = ''.obs;
    final cancelled = false.obs;
    final dlgFtr = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => Obx(() => AlertDialog(
            content: Text(cancelled.value
                ? '正在取消…'
                : '正在解析所选直链（${progress.value}），完成后调起 IDM+'),
            actions: [
              TextButton(
                onPressed: () => cancelled.value = true,
                child: const Text('取消'),
              ),
            ],
          )),
    );
    final batch = await c.resolveDownloadUrls(
      idxs,
      line: lineIdx,
      onProgress: (done, total) => progress.value = '$done/$total',
      cancelRequested: () => cancelled.value,
    );
    if (mounted) Get.back<void>(); // 关进度弹窗
    await dlgFtr;
    if (cancelled.value) {
      SmartDialog.showToast('已取消批量下载');
      return;
    }
    if (batch.urls.isEmpty) {
      SmartDialog.showToast('所选集无可下载直链（解析类/嗅探类源暂不支持批量下载）');
      return;
    }
    final launched = await IdmDownloader.downloadBatch(
      batch.urls,
      batch.names,
      const {},
    );
    if (!launched) {
      SmartDialog.showToast('未检测到 IDM+');
      return;
    }
    SmartDialog.showToast(
        '已加入 IDM+ 下载 ${batch.urls.length} 集（跳过 ${batch.skipped} 集）');
  }

  /// IDM+ 保存文件名（IdmDownloader.buildFilename）：片名+当前集名+URL
  /// 扩展名，集名空/与片名同时只留片名
  String? _idmFilenameOf(DetailController c, String url) {
    var epName = '';
    if (c.lines.isNotEmpty) {
      final eps =
          c.lines[c.lineIndex.value.clamp(0, c.lines.length - 1)].episodes;
      final idx = c.episodeIndex.value;
      if (idx >= 0 && idx < eps.length) epName = eps[idx].name;
    }
    return IdmDownloader.buildFilename(
      vodName: c.vod.vodName,
      epName: epName,
      url: url,
    );
  }

  /// 播放链接信息弹窗（回形针入口）：当前选集原始链接（选集加载后必有）+
  /// 解析后视频直链 + 实际播放请求头（resolvePlayHeaders 决策后的真实头），
  /// 三项均可复制；直链未就绪时显示状态文案，弹窗内 Obx 在解析完成后自动刷新。
  /// 播放链接信息弹窗（海报下「链接」钮）：实现与播放器「播放地址」共用
  /// widgets/player_settings_sheet.dart 的 showPlayLinkDialog（卡片式分块）
  void _showPlayLinkDialog(DetailController c) {
    showPlayLinkDialog(context, c);
  }

  /// 站源 chip（朱红描边 + 6% 主题色底 tint「印」在纸白底上）：点击换源
  Widget _siteChip(DetailController c, ColorScheme cs) {
    return DsFocusBox(
      onActivate: () => c.switchSitePrompt(context),
      borderRadius: 20,
      child: Material(
        color: cs.primary.withValues(alpha: 0.06),
        shape: StadiumBorder(
          side: BorderSide(color: cs.primary, width: 1.2),
        ),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: () => c.switchSitePrompt(context),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.subdirectory_arrow_right,
                  size: 13,
                  color: cs.primary,
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    c.site.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: cs.primary),
                  ),
                ),
                Icon(Icons.swap_horiz, size: 14, color: cs.primary),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 头部信息 tag：单行省略（防不规范源超长文字撑行）；onTap 供点击弹
  /// 影片信息看完整内容
  Widget _tag(BuildContext context, String text, {VoidCallback? onTap}) {
    final cs = Theme.of(context).colorScheme;
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: cs.outline.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          height: 1.6,
          color: cs.onSurfaceVariant,
        ),
      ),
    );
    if (onTap == null) return chip;
    // DsFocusBox：TV 焦点视觉补适（tags 行 chip 原裸 GD 遥控不可达）
    return DsFocusBox(onActivate: onTap, child: chip);
  }
}

/// 作者/演职员行（超长省略；点击弹影片信息看完整内容）：导演/主演字段支持
/// cr 跳转链接（lib/utils/clicker_text.dart），词条主色+下划线可点跳该源
/// 分类页；影视源=「导演：x ｜ 主演：y」合并一行；小说/漫画源=「作者：x」
/// （drpyS 书源惯例把作者放 vod_director/vod_actor，取非空者）
class _VodMeta extends StatelessWidget {
  const _VodMeta(this.c, this.isReader);

  final DetailController c;
  final bool isReader;

  void _open(BuildContext context, ClickerLink link, ClickerWord word) {
    openClickerCategory(
      c.site,
      link.items,
      initial: word.index,
      title: word.text,
      fromRoute: ModalRoute.of(context),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final base = TextStyle(
      fontSize: 11,
      height: 1.45,
      color: cs.onSurfaceVariant,
    );
    final segs = <ClickerSegment>[];
    void field(String prefix, String value) {
      if (value.isEmpty) return;
      if (segs.isNotEmpty) segs.add(const ClickerPlain(' ｜ '));
      segs
        ..add(ClickerPlain(prefix))
        ..addAll(parseClickerText(value));
    }

    if (isReader) {
      field('作者：', c.vod.director.isNotEmpty ? c.vod.director : c.vod.actor);
    } else {
      field('导演：', c.vod.director);
      field('主演：', c.vod.actor);
    }
    // TV：行级 OK 弹信息弹窗；词条 span 的触摸 recognizer 原样保留
    return DsFocusable(
      showBadge: false,
      onActivate: () => showVodInfoDialog(
        c.vod,
        site: c.site,
        fromRoute: ModalRoute.of(context),
      ),
      child: GestureDetector(
        // 整行点击弹信息弹窗（原行为）；词条 span 的 recognizer 命中时优先消费
        onTap: () => showVodInfoDialog(
          c.vod,
          site: c.site,
          fromRoute: ModalRoute.of(context),
        ),
        behavior: HitTestBehavior.opaque,
        child: ClickerRichText(
          segs,
          baseStyle: base,
          linkColor: cs.primary,
          onWord: (link, word) => _open(context, link, word),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }
}

/// 简介小字展开折叠（封面右侧空白内：默认 3 行截断）。
/// 智能分叉：折叠超出行数 ≤3 行（约多 2-3 行）→ 维持内联展开/收起；
/// 超出更多 → 「展开」不内联撑高头部，弹影片信息弹窗看全文。
/// 简介支持 cr 跳转链接，词条点击跳该源分类页。
class _ExpandableText extends StatefulWidget {
  const _ExpandableText({required this.c});

  final DetailController c;

  @override
  State<_ExpandableText> createState() => _ExpandableTextState();
}

class _ExpandableTextState extends State<_ExpandableText> {
  bool _expanded = false;
  static const _textStyle = TextStyle(fontSize: 11, height: 1.45);
  static const _maxLines = 3; // 默认折叠 3 行，溢出显示「展开」
  static const _inlineExtraMax = 3; // 超出行数 ≤3 走内联，再多走弹窗

  T4Vod get vod => widget.c.vod;

  /// 解析一次（剥标记后的显示文本比原文短，行数预测/渲染须同源）
  late final List<ClickerSegment> _segments = parseClickerText(vod.content);

  void _open(ClickerLink link, ClickerWord word) {
    openClickerCategory(
      widget.c.site,
      link.items,
      initial: word.index,
      title: word.text,
      fromRoute: ModalRoute.of(context),
    );
  }

  /// 用 TextPainter 预测：N 行内放不下才出「展开」入口（与渲染同源排版）
  bool _overflowAt(double maxWidth) =>
      measureLines(_segments, _textStyle, maxWidth, maxLines: _maxLines) >
      _maxLines;

  /// 不限行数排版，算全文实际行数（决定内联展开 or 弹窗）
  int _totalLinesAt(double maxWidth) =>
      measureLines(_segments, _textStyle, maxWidth);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final overflow = _expanded ? false : _overflowAt(constraints.maxWidth);
        // 分叉决策：溢出且全文超 3+_inlineExtraMax 行 → 展开走弹窗
        final useDialog =
            overflow &&
            _totalLinesAt(constraints.maxWidth) - _maxLines > _inlineExtraMax;
        void onTap() {
          if (useDialog) {
            showVodInfoDialog(
              vod,
              site: widget.c.site,
              fromRoute: ModalRoute.of(context),
            );
          } else {
            setState(() => _expanded = !_expanded);
          }
        }

        // 简介文本本体点击恒弹影片信息弹窗（全字段+复制，与演职员行/
        // tags 同款）；「展开/收起」按钮保留内联展开语义
        void onTextTap() => showVodInfoDialog(
          vod,
          site: widget.c.site,
          fromRoute: ModalRoute.of(context),
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // TV：行级 OK 弹影片信息（正文/展开钮原裸 GD 遥控不可达）
            DsFocusable(
              showBadge: false,
              onActivate: onTextTap,
              child: GestureDetector(
                // 词条 span 的 recognizer 命中时优先消费，空白区走信息弹窗
                onTap: onTextTap,
                child: ClickerRichText(
                  _segments,
                  baseStyle: _textStyle.copyWith(color: cs.onSurfaceVariant),
                  linkColor: cs.primary,
                  onWord: _open,
                  maxLines: _expanded ? 100 : _maxLines,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (overflow || _expanded)
              DsFocusBox(
                onActivate: onTap,
                child: GestureDetector(
                  onTap: onTap,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      _expanded ? '收起' : '展开',
                      style: TextStyle(fontSize: 11, color: cs.primary),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 投屏接管占位区（DLNA-CAST §6「重进同片投屏钮仍高亮」）：本片正投在
/// 电视上且本地无内核实例时，播放区原位显示封面 + 状态指路，点按弹投屏
/// 面板（切集/断开）——替代「暂无可播放的线路」空态转圈（误导，用户反馈
/// 实锤）。断投后 CastService.active 变 false 自动回落正常分支。
class _CastTakeoverArea extends StatelessWidget {
  const _CastTakeoverArea({required this.controller});

  final DetailController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    // TV：投屏面板唯一入口（点按/OK 均可），autofocus 让遥控直入
    //（2026-10-07 焦点审计：裸 GD 在 TV 上无法激活）
    return DsFocusable(
      autofocus: true,
      showBadge: false,
      onActivate: () => unawaited(showCastSheet(context, c)),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(showCastSheet(context, c)),
        child: Stack(
          fit: StackFit.expand,
          children: [
            const ColoredBox(color: Colors.black),
            if (c.vod.vodPic.isNotEmpty)
              T4Image(c.vod.vodPic, fit: BoxFit.cover),
            // 暗化遮罩（占位文字可读性）
            const ColoredBox(color: Color(0x88000000)),
            Center(
              child: Obx(() {
                final deviceName = CastService.to.device.value?.name ?? '电视设备';
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.cast, size: 40, color: Colors.white70),
                    const SizedBox(height: 12),
                    Text(
                      '正在投屏到 $deviceName',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '点按管理投屏 · 选集可换投下一集',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.72),
                        fontSize: 12,
                      ),
                    ),
                  ],
                );
              }),
            ),
          ],
        ),
      ),
    );
  }
}
