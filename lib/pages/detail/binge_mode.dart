import 'dart:async' show Timer;

import 'package:ds_player/models/t4/t4.dart' show PlayType;
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/detail/detail_controller.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/source_kind.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/vod_name_text.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 刷剧模式入口与守卫（docs/ui/BINGE-WATCH-DESIGN.md §三/§八）：
///
/// - 进入 = 调内核视图已注册的 `onEnterBingeRequest`（复用既有「进全屏
///   续体」：方向快照 → hideSystemBar → push → await → 恢复），这里不写
///   任何 SystemChrome/Navigator 时序；
/// - 未起播（内核视图还没挂、入口未注册）= 一次性 pending 标记：先起播，
///   再在入口注册后的轮询帧自动进入；15s 超时 / 页面 dispose 清理；
/// - 退出不在这里：左上 ‹ / 系统返回 / 面板条目全走
///   `KernelFullscreenPage._exitFullScreen()`（内核 `onExitFullScreenRequest`）。
///
/// 纯判定部分都是顶层函数，供 `test/binge_mode_test.dart` 直调。
String _normalizeEpisodeName(String raw) => stripNameHtml(raw).trim();

final _episodeTitleRe = RegExp(r'第\s*\d+\s*[集话]');

/// 顶栏集数标题（§4.7）：集名本身带「第N集/第N话」就直接用，否则回退
/// 序号（1 起）。不猜其它命名形态——源给的集名就是最权威的展示文案
String bingeEpisodeTitle(String episodeName, int index) {
  final name = _normalizeEpisodeName(episodeName);
  if (_episodeTitleRe.hasMatch(name)) return name;
  return '第${index + 1}集';
}

/// 备注归一化：剥标签 + 去空白（含全角空格）+ 全角数字转半角
String _normalizeRemarks(String raw) {
  final buf = StringBuffer();
  for (final rune in stripNameHtml(raw).runes) {
    if (rune == 0x20 || rune == 0x09 || rune == 0x3000) continue;
    if (rune >= 0xFF10 && rune <= 0xFF19) {
      buf.writeCharCode(rune - 0xFF10 + 0x30);
      continue;
    }
    buf.writeCharCode(rune);
  }
  return buf.toString();
}

final _finishedRe = RegExp(r'已?完结');
final _fullCountRe = RegExp(r'全(\d+)集');

/// 完结判定（§4.7）：只认备注——含「完结」，或「全N集」且 N ≥ 总集数。
/// 备注没写就**不显示**（不靠集数多寡推测，设计稿 §十二.2 裁决）
bool bingeIsFinished(String vodRemarks, int total) {
  final r = _normalizeRemarks(vodRemarks);
  if (r.isEmpty) return false;
  if (_finishedRe.hasMatch(r)) return true;
  final m = _fullCountRe.firstMatch(r);
  if (m == null) return false;
  final n = int.tryParse(m.group(1) ?? '');
  return n != null && total > 0 && n >= total;
}

/// 底部副行（§4.4）：第N集 · 全M集 [· 已完结] [· 线路名]——缺项不留空分隔符
String bingeSubtitle({
  required int episodeNumber,
  required int total,
  required String lineName,
  required int lineCount,
  required String vodRemarks,
}) {
  final parts = <String>['第$episodeNumber集'];
  if (total > 0) parts.add('全$total集');
  if (bingeIsFinished(vodRemarks, total)) parts.add('已完结');
  if (lineCount > 1 && lineName.isNotEmpty) parts.add(lineName);
  return parts.join(' · ');
}

/// 选集胶囊文案（§4.1）：选集 · 已完结 · 全N集
String bingeEpisodesLabel({required bool finished, required int total}) {
  final parts = <String>['选集'];
  if (finished) parts.add('已完结');
  if (total > 0) parts.add('全$total集');
  return parts.join(' · ');
}

/// 横屏视频不响应中区竖滑切集（§5）——**已停用**（2026-10-18 用户拍板）：
/// 动作列不再放上一集/下一集小钮（切集有上滑 + 选集胶囊两条路，且
/// isVertical 在部分竖屏源会被误判，兜底钮反在竖屏上多冒出两个）。
/// 保留函数与单测作历史语义锚点，新代码勿再用
bool bingeShouldShowEpisodeNav(bool isVertical) => !isVertical;

/// 入口可见/可发起进入（纯函数）：开关 / 视频源 / TV / 横屏（含桌面，
/// 其 uiForm 恒横屏）/ 线路。**不含内核**——未起播（内核还没创建）正是
/// §3.1 的 pending 场景：先 playEpisode，再等视图注册入口后自动进入
bool bingeEntryAllowed({
  required bool enabled,
  required bool isVideoSource,
  required bool isTv,
  required bool isLandscape,
  required bool hasLines,
}) =>
    enabled && isVideoSource && !isTv && !isLandscape && hasLines;

/// 可**立即**进入（纯函数）：入口允许 + 内核已就绪。桌面不单独判
/// isDesktop——形态边界由横屏 UI 一项覆盖，避免新增平台分支
bool bingeCanEnter({
  required bool enabled,
  required bool isVideoSource,
  required bool isTv,
  required bool isLandscape,
  required bool hasLines,
  required bool hasPlayer,
}) =>
    bingeEntryAllowed(
      enabled: enabled,
      isVideoSource: isVideoSource,
      isTv: isTv,
      isLandscape: isLandscape,
      hasLines: hasLines,
    ) &&
    hasPlayer;

/// 宿主当前线路（播放线路，不是查看线路——总集数按播放线路算，§4.7）
({String name, int total, String? currentEpisodeName})? _playLine(
  DetailController c,
) {
  if (c.lines.isEmpty) return null;
  final i = c.lineIndex.value.clamp(0, c.lines.length - 1);
  final episodes = c.lines[i].episodes;
  final ep = episodes.isEmpty
      ? null
      : episodes[c.episodeIndex.value.clamp(0, episodes.length - 1)].name;
  return (name: c.lines[i].name, total: episodes.length, currentEpisodeName: ep);
}

/// 顶栏集数标题（宿主快照方法，chrome 在 Obx 同步段调用 → 切集即时刷新）
String bingeTitleOf(DetailController c) =>
    bingeEpisodeTitle(_playLine(c)?.currentEpisodeName ?? '', c.episodeIndex.value);

/// 当前线路总集数（2.1.24 中央控制：集数进度条 + 三联钮多集判定）
int bingeEpisodeTotalOf(DetailController c) => _playLine(c)?.total ?? 0;

/// 底部片名
String bingeMovieTitleOf(DetailController c) => stripNameHtml(c.vod.vodName);

/// 底部副行（播放线路口径）
String bingeSubtitleOf(DetailController c) {
  final line = _playLine(c);
  return bingeSubtitle(
    episodeNumber: c.episodeIndex.value + 1,
    total: line?.total ?? 0,
    lineName: line?.name ?? '',
    lineCount: c.lines.length,
    vodRemarks: c.vod.vodRemarks,
  );
}

/// 选集胶囊文案（播放线路口径）
String bingeEpisodesLabelOf(DetailController c) {
  final total = _playLine(c)?.total ?? 0;
  return bingeEpisodesLabel(
    finished: bingeIsFinished(c.vod.vodRemarks, total),
    total: total,
  );
}

/// 入口/初态判定：null = 可进入；非 null = 不可进入的具体原因
/// （自动化 `action binge` 原样回 `binge unsupported: <原因>`）
abstract final class BingeMode {
  /// 防重入（连点胶囊）：进入动作同步收口，内层还有各视图自己的
  /// `_fullscreenRouteOpen` 与 pending 一次性标记兜底
  static bool _entering = false;

  /// 未起播 pending（一次性标记）：轮询入口注册 + 15s 超时
  static bool _pending = false;
  static Timer? _pendingPoll;
  static Timer? _pendingTimeout;

  /// 入口/进入判定：null = 可进入；非 null = 不可进入的具体原因
  /// （自动化 `action binge` 原样回 `binge unsupported: <原因>`）。
  /// **内核未就绪不算不可进入**（§3.1 pending）：只要形态/源/线路过关，
  /// enter 会先起播再等视图注册；仅在已有产物却仍是阅读/音乐/投屏时拒绝
  static String? blockReason(DetailController c) {
    final allowed = bingeEntryAllowed(
      enabled: Pref.bingeEnabled,
      isVideoSource: resolveSourceKind(c.site) == SourceKind.video,
      isTv: PlatformUtils.isTv,
      isLandscape: isLandscapeUiForm,
      hasLines: c.lines.isNotEmpty,
    );
    if (!allowed) {
      // 逐项给出具体原因（顺序与守卫一致，供 toast / 自动化回执）
      if (!Pref.bingeEnabled) return '刷剧模式入口已关闭';
      if (resolveSourceKind(c.site) != SourceKind.video) return '当前源不是视频源';
      if (PlatformUtils.isTv) return 'TV 形态不支持刷剧';
      if (isLandscapeUiForm) return '横屏/桌面形态不支持刷剧';
      return '暂无播放线路';
    }
    // 起播产物可能已切到阅读形态/被音乐或投屏接管（§七 降级矩阵）：
    // 刷剧 chrome 此时不再成立，入口一并关闭
    final type = c.currentPlayResult.value?.type;
    if (type == PlayType.novel || type == PlayType.pics) {
      return '当前内容为阅读形态';
    }
    if (c.audioTakeover.value) return '音乐接管中';
    if (c.castTakeover.value) return '投屏中';
    // 已在全屏（标准 chrome）时拒绝：刷剧 = 同一路由的另一种 chrome，
    // 再 push 一层就是两级形态叠栈（真机实锤：一次 BACK 只弹掉刷剧层，
    // 用户仍停在标准全屏，观感像「退不出去」）。刷剧 chrome 自身退出走
    // onExitBinge，不经本方法，故此处不会挡住退出
    if (c.player?.isFullScreen.value ?? false) {
      return '已在全屏，退出全屏后再进刷剧';
    }
    return null;
  }

  /// 唯一进入口（胶囊 / 播放器面板 / DebugAutomation 共用）
  static Future<void> enter(DetailController c) async {
    if (_entering) return;
    _entering = true;
    try {
      final reason = blockReason(c);
      if (reason != null) {
        SmartDialog.showToast(reason);
        return;
      }
      final request = c.player?.onEnterBingeRequest;
      if (request != null) {
        // 已起播且视图已挂：直接走内核视图的进全屏续体（chrome=binge）
        request();
        return;
      }
      // 内核还没有/视图还没挂（未起播或正在解析）：pending 路径
      _startPending(c);
    } finally {
      _entering = false;
    }
  }

  /// 未起播：先按当前集起播，再等内核视图注册入口后自动进入。
  /// 不凭空 triggerFullScreen——那会绕过 chrome 与方向续体的绑定（§3.1）
  static void _startPending(DetailController c) {
    if (_pending) return;
    _pending = true;
    if (c.currentPlayResult.value == null &&
        !c.loading.value &&
        !c.resolving.value) {
      c.playEpisode(c.lineIndex.value, c.episodeIndex.value);
    }
    _pendingPoll = Timer.periodic(const Duration(milliseconds: 200), (_) {
      final request = c.player?.onEnterBingeRequest;
      if (request == null) return;
      cancelPending();
      request();
    });
    _pendingTimeout = Timer(const Duration(seconds: 15), () {
      cancelPending();
      SmartDialog.showToast('请先选集起播');
    });
  }

  /// 页面 dispose / 退出时清理 pending（无残留定时器）
  static void cancelPending() {
    _pending = false;
    _pendingPoll?.cancel();
    _pendingPoll = null;
    _pendingTimeout?.cancel();
    _pendingTimeout = null;
  }
}

/// 刷剧倍速面板（复用完播器既有档位）：点选即生效并回写宿主倍速记忆
Future<void> showBingeSpeedSheet(
  BuildContext context,
  DetailController c,
) async {
  final k = c.player;
  if (k == null) return;
  await showAppSheetBox<void>(
    context,
    builder: (ctx) => SafeArea(
      child: sheetScrollBody(
        ctx,
        Obx(
          () => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ListTile(
                dense: true,
                title: Text(
                  '播放倍速',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              for (final speed in k.speedList)
                ListTile(
                  dense: true,
                  title: Text('${speed}X', style: const TextStyle(fontSize: 14)),
                  trailing: speed == k.playbackSpeed
                      ? const Icon(Icons.check, size: 18)
                      : null,
                  onTap: () {
                    Navigator.of(ctx).pop();
                    k.setPlaybackSpeed(speed);
                    c.persistSpeed(speed);
                  },
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
