import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:ds_player/common/density.dart';
import 'package:ds_player/utils/breakpoints.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/plugin/mpv_kernel/models/data_source.dart';
import 'package:ds_player/plugin/player_kernel/kernel_view.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/plugin/player_kernel/play_headers.dart';
import 'package:ds_player/plugin/player_kernel/player_scene.dart';
import 'package:ds_player/plugin/player_kernel/player_kernel.dart';
import 'package:ds_player/services/player/background_play.dart';
import 'package:ds_player/services/player/kernel_factory.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/plugin/player_kernel/kernel_view_config.dart';
import 'package:ds_player/plugin/player_kernel/models/data_status.dart';
import 'package:ds_player/services/player/kernel_switcher.dart';
import 'package:ds_player/services/media/net_speed.dart';
import 'package:ds_player/services/media/traffic_stat.dart';
import 'package:ds_player/services/player/pip_service.dart';
import 'package:ds_player/services/t4/epg_service.dart';
import 'package:ds_player/services/t4/live_profiles.dart';
import 'package:ds_player/services/t4/live_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/pages/live/widgets/live_settings_sheet.dart';
import 'package:ds_player/pages/live/widgets/live_epg_sheet.dart';
import 'package:ds_player/pages/sniff/sniff_runner.dart';
import 'package:ds_player/services/t4/play_resolver.dart'
    show PlayResolver, probeStream;
import 'package:ds_player/pages/shell/shell_page.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 电视控制器（docs/player/LIVE-DESIGN.md）：
/// 频道组/频道列表 + 双内核直链播放 + 备线轮换 + 收藏置顶。
class LiveController extends GetxController {
  static LiveController get to => Get.find();

  final loading = true.obs;
  final error = ''.obs;

  final groups = <LiveGroup>[].obs;

  /// -1 = 我的收藏组（有收藏时才有）
  final groupIndex = 0.obs;
  final currentChannel = Rxn<LiveChannel>();
  final resolving = false.obs;
  final playing = false.obs;
  /// 当前内核（Rx：全屏中切换内核时 KernelFullscreenPage 随 rxPlayer
  /// 原位重建视图，§4.2；控制栏内核切换后播放区 Obx 同样随其重建）
  final rxPlayer = Rxn<PlayerKernel>();
  PlayerKernel? get player => rxPlayer.value;
  set player(PlayerKernel? value) => rxPlayer.value = value;

  LiveSource? _source;

  /// 当前源 m3u 头提取的 EPG 地址（源配置无 epg 字段时的自动来源）
  String _m3uEpgUrl = '';

  /// EPG 已装载标记（reload 后异步补装；避免重复拉取）
  bool _epgLoaded = false;

  /// 频道台标解析（todo4#19）：频道自带 tvg-logo 优先，否则套源 logo 模板
  String _sourceLogoOf(LiveChannel ch) => _source?.logoOf(ch) ?? '';

  /// 当前源名（设置弹窗与页头展示）
  String get sourceName => _source?.name ?? '';

  // 收藏频道（本地置顶组「我的收藏」，Hive site('liveFavs')）
  final favChannels = <Map<String, String>>[].obs;

  /// 首次进入电视 tab 才拉源/播放的启动门（IndexedStack 会预构建全部 tab，
  /// 不设门则启动即在后台拉电视流，坏源反复弹「该频道不可用」）
  bool _started = false;

  /// 播放代际守卫（2026-10-17 竞态根修）：play/switchKernel 各自成一「代」，
  /// 挂起的旧链（嗅探窗口可达 15s）醒来先校验代际，过期整体让位——防
  /// 「晚到的旧台 setDataSource 把画面拉回旧台」的「换台无效」历史根因
  int _playSeq = 0;

  @override
  void onInit() {
    super.onInit();
    final rawFavs = GStorage.site.get(SiteBoxKey.liveFavs);
    if (rawFavs is List) {
      favChannels.value = [
        for (final e in rawFavs)
          if (e is Map)
            {
              'name': e['name']?.toString() ?? '',
              'url': e['url']?.toString() ?? '',
            },
      ];
    }
    // IndexedStack 常驻：监听壳子 tab，首次可见才真正启动；
    // 设置页增删/切换电视地址后（_source 被置 null）再次可见即重载；
    // 离开电视 tab 时自动暂停播放（常驻不销毁，不暂停会后台出声）
    final shell = Get.find<ShellController>();
    ever<int>(shell.index, _onShellIndexChanged);
    _onShellIndexChanged(shell.index.value);
  }

  void _onShellIndexChanged(int index) {
    if (index != ShellController.to.liveTabIndex) {
      // 失焦即销毁（2026-09-12 播放器机制统一）：电视播放器仅本 tab 可见时
      // 存活——常驻挂起会让内核引用计数永不归还，详情页退出无法真销毁。
      // 频道记忆已实时落盘，重进 tab 按记忆重开播
      _destroyPlayer();
      return;
    }
    _maybeStart(index);
    // 匿名统计埋点（DISCLAIMER.md §9.1）：进入电视 tab 时一次整数比较，
    // 绝大多数情况立即返回（services/media/traffic_stat.dart）
    TrafficStat.onFeatureUse('#live');
    // 播放器缺席（失焦销毁/控制栏返回）且源已就绪 → 按记忆频道重开播
    if (_started && player == null && groups.isNotEmpty) _resumeRemembered();
  }

  /// 销毁电视播放器（双内核统一语义：releasePlayCount 归零即 dispose 单例）
  Future<void> _destroyPlayer() async {
    // 代际作废（2026-10-17）：挂起的播放链（嗅探窗口可达 15s）醒来即
    // 让位——防「销毁后链又重建内核空转/乱弹 toast」
    _playSeq++;
    final k = player;
    if (k == null) return;
    player = null; // 先断视图（播放区切回连接态），再销毁实例
    // 死实例跳过（切内核 release 窗口）：pause 写已销毁 Rx 抛异常；
    // releasePlayCount 走静态 updatePlayCount 会把「当前单例」计数误减
    if (k.isClosed) return;
    await k.pause();
    k.releasePlayCount();
  }

  /// 按记忆频道重开播：最后观看频道 → 找不到（换源/清空）回落第一个频道
  void _resumeRemembered() {
    final picked = pickStartupChannel(groups, Pref.liveLastChannel);
    if (picked == null) return;
    groupIndex.value = picked.$1;
    play(picked.$2);
  }

  /// 控制栏返回（onHostBackRequest，双内核统一机制）：销毁播放器并回到
  /// 点播页。切 tab 即触发失焦销毁，无需在此重复
  void exitToVodTab() {
    Get.find<ShellController>().index.value = ShellController.to.vodTabIndex;
  }

  void _maybeStart(int index) {
    if (index != ShellController.to.liveTabIndex) return;
    if (!_started) {
      _started = true;
      NetSpeedMonitor.start();
      BackgroundPlay.startIfEnabled();
      _init();
      return;
    }
    // 已启动但电视源被设置页失效（增删/切换电视地址）→ 及时重载
    if (_source == null && !loading.value) _init();
  }

  /// 设置→源管理 增删/切换电视地址后调用：失效当前源。
  /// 电视页可见时立即重载，否则下次切到电视 tab 生效。
  void invalidateSource() {
    _source = null;
    if (_started && shellIndexIsLive) _maybeStart(ShellController.to.liveTabIndex);
  }

  bool get shellIndexIsLive =>
      Get.find<ShellController>().index.value == ShellController.to.liveTabIndex;

  /// 从存储解析当前生效源（[_init] 与 EPG 套用后的内存刷新共用；null =
  /// 无任何源）。手动地址优先，其次接口 lives 的 defaultLiveUrl 选择
  LiveSource? resolveActiveSource() {
    // 手动电视地址优先（设置 → 源管理），名称取用户所填；其次接口 lives。
    // 手动条目可带 ua/epg（2026-09-19 todo4#1/20：播放 UA 配置值优先于
    // 设置全局 UA，resolvePlayHeaders 统一决策）
    final custom = LiveProfiles.activeUrl.trim();
    var customName = '';
    var customUa = '';
    var customEpg = '';
    for (final p in LiveProfiles.list()) {
      if (p.url == custom) {
        customName = p.name;
        customUa = p.ua;
        customEpg = p.epg;
        break;
      }
    }
    final sources = [
      if (custom.isNotEmpty)
        LiveSource(
          name: customName.isEmpty
              ? custom.split('/').last.split('.').first
              : customName,
          url: custom,
          ua: customUa,
          epg: customEpg,
        ),
      ...LiveSource.allFromConfig(),
    ];
    if (sources.isEmpty) return null;
    // 生效源：手动地址优先；接口默认支持在多条 lives 里选择（2026-09-20：
    // 源管理「默认」条目切换，defaultLiveUrl 空 = 第一条）
    if (custom.isNotEmpty) return sources.first;
    final defaultUrl = LiveProfiles.defaultUrl;
    final idx = sources.indexWhere((s) => s.url == defaultUrl);
    return sources[idx >= 0 ? idx : 0];
  }

  /// EPG 套用后刷新内存源配置（_source 是启动时构建的副本，存储改后必须
  /// 重读——否则卡片/播放链仍用旧 epg；不重拉频道表，只重挂 EPG）
  void refreshActiveSourceConfig() {
    final fresh = resolveActiveSource();
    if (fresh == null) return;
    _source = fresh;
    reloadEpg();
  }

  Future<void> _init() async {
    final picked = resolveActiveSource();
    if (picked == null) {
      loading.value = false;
      error.value = '当前接口未提供电视源（可点右上角设置按钮或到设置 → 源管理配置）';
      return;
    }
    _source = picked;
    await reload();
  }

  /// 全部候选源（设置弹窗的源列表：手动地址 + 接口 lives）
  List<LiveSource> allSources() {
    final custom = LiveProfiles.list();
    return [
      for (final p in custom)
        LiveSource(
          name: p.name.isEmpty ? p.url.split('/').last.split('.').first : p.name,
          url: p.url,
          ua: p.ua,
          epg: p.epg,
        ),
      ...LiveSource.allFromConfig(),
    ];
  }

  /// 切换生效电视源（设置弹窗入口）：手动列表内的地址写 customLiveUrl；
  /// 接口源写 defaultLiveUrl 并清 customLiveUrl（= 用接口默认位）——
  /// 与设置页源管理的两个键语义一一对应，切完立即重载
  Future<void> reloadSourceSelection() async {
    _source = null;
    _epgLoaded = false;
    await _init();
  }

  /// 当前生效电视源（EPG 设置 UI 读其自带 epg 地址；null = 未初始化）
  LiveSource? get activeSource => _source;

  /// m3u 头 url-tvg 提取的 EPG 地址（EPG 设置 UI 展示用；空 = 无）
  String get m3uEpgUrl => _m3uEpgUrl;

  /// 重载 EPG（EPG 设置弹窗切换来源后调用）：清各频道节目表 → 按新配置
  /// 重拉。比 [reloadSourceSelection] 轻——不重拉频道表/不重播
  void reloadEpg() {
    for (final g in groups) {
      for (final ch in g.channels) {
        ch.epg = null;
      }
    }
    currentChannel.refresh();
    groups.refresh();
    _epgLoaded = false;
    _loadEpg();
    // 逐频道模板形态：当前频道立即补拉（不依赖下次切台）
    final cur = currentChannel.value;
    if (cur != null) unawaited(loadEpgForChannel(cur));
  }

  /// 当前源是否为「接口默认」（设置弹窗「跟随接口默认」项选中态）
  bool get isManualActive => LiveProfiles.activeUrl.trim().isNotEmpty;

  @override
  void onClose() {
    _destroyPlayer();
    NetSpeedMonitor.stop();
    BackgroundPlay.stop();
    super.onClose();
  }

  bool get hasSource => _source != null;

  Future<void> reload() async {
    final src = _source;
    if (src == null) return;
    loading.value = true;
    error.value = '';
    try {
      final fetched = await LiveService.fetch(src);
      final parsed = fetched.groups;
      _m3uEpgUrl = fetched.m3uEpgUrl;
      groups.value = parsed;
      loading.value = false;
      if (parsed.isEmpty) {
        error.value = '电视源为空';
        return;
      }
      // 启动频道：最后观看频道优先（跨源按名记忆），找不到（换源/首用）
      // 回落第一个频道（2026-09-12 频道记忆机制，取代旧的收藏优先）
      final picked = pickStartupChannel(parsed, Pref.liveLastChannel);
      groupIndex.value = picked?.$1 ?? 0;
      if (picked != null) {
        play(picked.$2);
      }
      // EPG 异步装载（不阻塞起播）：拉取→解析→附到频道；失败静默
      _loadEpg();
    } catch (e) {
      loading.value = false;
      error.value = '电视源拉取失败：$e';
    }
  }

  /// EPG 装载（2026-10-16 批次）：整表 XMLTV 拉取附到频道；源用
  /// `{name}` 日借口形态时由 play 路径逐频道懒拉（loadEpgForChannel）
  void _loadEpg() {
    final src = _source;
    if (src == null || _epgLoaded) return;
    _epgLoaded = true;
    unawaited(() async {
      try {
        final guide = await EpgService.load(src, m3uEpgUrl: _m3uEpgUrl);
        if (guide == null) return;
        guide.attach(groups);
        // ch.epg 是对象内部字段更新（非 Rx 赋值），Obx 不感知——必须
        // 显式 refresh 通知（真机实锤：attach 后 EPG 区不刷新）
        currentChannel.refresh();
        groups.refresh(); // 频道列表重建
      } catch (e) {
        debugPrint('[epg] load failed: $e');
      }
    }());
  }

  /// 按频道懒拉（`{name}` 日借口形态；play 路径调用，失败静默）
  Future<void> loadEpgForChannel(LiveChannel ch) async {
    final src = _source;
    if (src == null || ch.epg != null) return;
    final epg = await EpgService.loadForChannel(src, ch);
    if (epg == null) return;
    ch.epg = epg;
    currentChannel.refresh(); // 同上：对象内部字段更新需显式通知
    groups.refresh();
  }

  /// 启动频道选择（纯函数，2026-09-12 频道记忆机制）：最后观看频道按名
  /// 匹配（记忆跨源有效），找不到（换源/首用/名字为空）回落第一个频道。
  /// 返回 (组下标, 频道)；无任何频道返回 null
  static (int, LiveChannel)? pickStartupChannel(
      List<LiveGroup> groups, String lastName) {
    if (groups.isEmpty) return null;
    if (lastName.isNotEmpty) {
      for (var gi = 0; gi < groups.length; gi++) {
        for (final ch in groups[gi].channels) {
          if (ch.name == lastName) return (gi, ch);
        }
      }
    }
    final first = groups.first.channels.firstOrNull;
    return first == null ? null : (0, first);
  }

  /// ffmpeg 系专属协议（MPV/IJK 支持；Exo 无对应 MediaSource 必失败）。
  /// 未知 scheme 不预判交内核（与现状一致，PLAYBACK-COMPAT-DESIGN §三）
  /// 非 http(s) 电视地址所需的内核 id：null = 当前内核可播（http(s) 直链、
  /// 缺省已是 ffmpeg 系内核、或 MPV/IJK 均未装——后者交原流程失败提示）。
  /// Exo 缺省时按 MPV → IJK 找首个已装支持内核。协议前缀单一事实源 =
  /// [LiveService.ffmpegSchemePrefixes]（txt 解析白名单同源）
  Future<KernelId?> _requiredKernelFor(String url) async {
    final lower = url.toLowerCase();
    if (lower.startsWith('http') ||
        !LiveService.ffmpegSchemePrefixes.any(lower.startsWith)) {
      return null;
    }
    final pref = Pref.playerKernel;
    if (pref == KernelId.mpv || pref == KernelId.ijk) return null;
    if (await KernelSwitcher.mpvLoadCheck() == null) return KernelId.mpv;
    if (await KernelSwitcher.ijkLoadCheck() == null) return KernelId.ijk;
    SmartDialog.showToast('该频道需要 MPV 或 IJK 内核插件才能播放');
    return null;
  }

  /// 播放频道（无进度记忆）：webview:// / video:// 显式嗅探线先嗅探拿直链
  Future<void> play(LiveChannel channel) async {
    if (channel.urls.isEmpty) return;
    // 新代际：换台/切内核互相让位（旧链各 await 后校验 _playSeq）
    final seq = ++_playSeq;
    currentChannel.value = channel;
    // 同频道换线是同一实例赋值，Rx 相等短路不通知 → 强制刷新选中态
    currentChannel.refresh();
    // 频道记忆实时落盘（失焦销毁/换源重载后按此恢复）
    Pref.liveLastChannel = channel.name;
    // EPG 懒拉（{name} 日借口形态；整表形态已在 reload 装载，此处 no-op）
    unawaited(loadEpgForChannel(channel));
    // 协议预判选核（在 resolving 置位前，复用 switchKernel 的守卫语义）：
    // 非该内核支持的协议频道直接静默切核重播，省「Exo 失败一轮」；
    // persistPref=false 不改用户默认内核（静默降级纪律）
    final required = await _requiredKernelFor(channel.currentUrl);
    if (seq != _playSeq) return;
    if (required != null) {
      await switchKernel(required, persistPref: false);
      return; // switchKernel.resume 已按新内核重播当前频道
    }
    resolving.value = true;
    playing.value = true;
    try {
      // 死实例检测（2026-10-17）：切内核 release→dispose 窗口内字段可能仍
      // 指向已销毁实例，死实例上 setDataSource 静默失败无报错——「换台无效、
      // 切一次内核才恢复」的历史根因；检测到即按当前偏好重建
      var plPlayer = player;
      if (plPlayer == null || plPlayer.isClosed) {
        plPlayer = player = await KernelFactory.create();
      }
      if (seq != _playSeq) return; // 创建窗口内已被换台/切内核接管
      // 电视 UA：源配置 ua > 设置自定义 UA > 空 UA（resolvePlayHeaders 统一决策，
      // 始终不放行播放器默认 UA）；嗅探首载同源消费（无正确 UA 不出直链的站）
      var headers = <String, String>{};
      final srcUa = _source?.ua ?? '';
      if (srcUa.isNotEmpty) headers['User-Agent'] = srcUa;
      final url = await _resolvePlayableUrl(channel, headers);
      if (seq != _playSeq) return; // 嗅探/探测窗口内已被换台/切内核接管
      if (url == null) {
        resolving.value = false;
        SmartDialog.showToast('该频道不可用');
        return;
      }
      // 嗅探线命中携带防盗链头（referer=播放页，pup-sniffer 语义）并入
      final merged = url.sniffHeaders.isEmpty
          ? headers
          : mergeSniffHeaders(headers, url.sniffHeaders);
      await plPlayer.setDataSource(
        NetworkSource(videoSource: url.url, hlsHint: url.hlsHint),
        isLive: true,
        autoplay: true,
        onInit: () {
          if (seq == _playSeq) resolving.value = false; // 过期链不写状态
        },
        httpHeaders: resolvePlayHeaders(merged, url: url.url),
      );
      // 在途兜底：探测/创建期间用户已离开电视 tab → 立即销毁防内核残留
      if (!shellIndexIsLive) await _destroyPlayer();
    } catch (e) {
      if (seq != _playSeq) return; // 过期链的失败不弹不写（新链接管）
      resolving.value = false;
      SmartDialog.showToast('播放失败：$e');
    }
  }

  /// webview:// / video:// 显式嗅探线（源作者直接把网页地址塞进频道表）：
  /// 剥前缀走 WebView 嗅探拿直链（命中产物含防盗链 headers）；非嗅探型
  /// 地址返回 null（不需处理）
  Future<SniffOutcome?> _sniffSchemeUrl(
      String url, Map<String, String> headers) async {
    final (bare, isSniff) = PlayResolver.stripSniffScheme(url);
    if (!isSniff) return null;
    final outcome = await SniffRunner.webSniff(bare, headers: headers);
    return outcome?.isHit == true ? outcome : null;
  }

  /// 选一条可播地址（全备线尽返回 null）：嗅探线嗅探失败轮换下一备线；
  /// 普通线探测可用性 + 顺带取 HLS 判定（douyu 中转 HEAD=404、GET=301→FLV
  /// 实锤：旧 HEAD 探测误杀可播地址致 0.2s 换线；探测产物喂 Exo 免格式
  /// 首猜失败，MPV/IJK 忽略）。嗅探线不做探测——网页地址探测无意义。
  /// sniffHeaders = 嗅探命中携带的防盗链头，播出时并入请求头
  Future<
      ({
        String url,
        bool? hlsHint,
        Map<String, String> sniffHeaders,
      })?> _resolvePlayableUrl(
    LiveChannel channel,
    Map<String, String> headers,
  ) async {
    Future<({String url, bool? hlsHint, Map<String, String> sniffHeaders})?>
        attempt(String url) async {
      final sniffed = await _sniffSchemeUrl(url, headers);
      if (sniffed != null) {
        return (
          url: sniffed.url!,
          hlsHint: null,
          sniffHeaders: sniffed.headers,
        );
      }
      if (PlayResolver.stripSniffScheme(url).$2) return null; // 嗅探失败换备线
      // 非 http（rtp/rtmp 等）交给内核；http 走探测
      if (!url.startsWith('http')) {
        return (url: url, hlsHint: null, sniffHeaders: const <String, String>{});
      }
      final probe = await probeStream(url).timeout(
        const Duration(seconds: 5),
        onTimeout: () => (playable: false, isHls: null, isDash: null),
      );
      return probe.playable
          ? (
              url: url,
              hlsHint: probe.isHls,
              sniffHeaders: const <String, String>{},
            )
          : null;
    }

    var resolved = await attempt(channel.currentUrl);
    while (resolved == null && channel.rotateUrl()) {
      resolved = await attempt(channel.currentUrl);
    }
    return resolved;
  }

  /// 手动换台（频道列表点击）
  void switchChannel(LiveChannel channel) {
    if (identical(channel, currentChannel.value)) {
      // 同频道重复点击：健康播放中忽略（防误触重播）；加载中/播放失败
      // 时按重试处理——「点了没反应」的历史观感修复（视频没出来时
      // 点击同频道应能重试，而不是被 identical 短路吃掉）
      final p = player;
      final healthy = !resolving.value &&
          p != null &&
          !p.isClosed &&
          p.playerStatus.value.isPlaying;
      if (healthy) return;
    } else {
      // 匿名统计埋点（DISCLAIMER.md §9.1）：切台=电视场景的真实第二行为
      TrafficStat.onFeatureUse('#live');
    }
    play(channel);
  }

  /// 移动端进画中画（D10：电视画中画照常，docs/player/PLAYER-FIX-BATCH4-DESIGN.md
  /// §一）：先登记 PiP 小窗视图——纯播放视图 + 切台回调、隐藏控制层
  /// （壳子导航栏/三列面板不进小窗），再触发系统 PiP
  Future<void> enterPip() async {
    // 小窗被点叉关闭（PipService 一次性回调）：销毁播放，杜绝后台出声
    PipService.onClosed = () {
      _destroyPlayer();
      BackgroundPlay.stop();
    };
    final kernel = player;
    if (kernel != null) {
      kernel.showControls.value = false;
      PipService.pipViewBuilder = () => buildKernelView(
            kernel,
            KernelViewConfig(
              title: currentChannel.value?.name ?? '电视',
              scene: PlayerScene.live,
              onPrevEpisode: prevChannel,
              onNextEpisode: nextChannel,
              // 纯播放视图：不抢占内核的全屏入口注册表（归内嵌实例所有）
              registerEntries: false,
            ),
          );
    }
    final ok = await PipService.enterPip();
    if (!ok && PlatformUtils.isAndroid) {
      SmartDialog.showToast('当前设备不支持画中画');
    }
  }

  /// 控制栏内核切换（docs/player/CONTROL-BAR-UNIFY-DESIGN.md §4.2/§4.3）：
  /// 全屏中切换 = 原位换面（全屏路由不 pop，KernelFullscreenPage 随
  /// rxPlayer 原位重建，仅一次换面黑帧）；电视同样可用，切换后 scene
  /// 保持 live（scene 由宿主持有，与内核解耦）；同频道重播由
  /// KernelSwitcher 失败回退兜底。[persistPref] 默认 true（手动切换 =
  /// 用户显式选择写回默认内核）；协议预判选核传 false（静默降级纪律）。
  ///
  /// 2026-10-17 用户诉求「视频没加载出来不应阻止切内核」：移除原
  /// resolving 拒绝——加载中/播放失败均可切（新代际作废挂起的播放链，
  /// 新内核重播当前频道）；切换窗口内用户换台/再切内核（代际再变）时
  /// 本次切换让位（fresh 弃用防泄漏，Pref 已写回下次生效）
  Future<void> switchKernel(KernelId target, {bool persistPref = true}) async {
    final seq = ++_playSeq;
    final ch = currentChannel.value;
    if (ch == null) return;
    var kernel = player;
    if (kernel != null && kernel.isClosed) {
      // 死实例（切内核 release 窗口）：清字段防 KernelSwitcher 操作已
      // 销毁实例（Rx 写已销毁对象抛异常），走无实例分支直接建目标内核
      player = null;
      kernel = null;
    }
    if (kernel == null) {
      // 无旧实例（首播/失焦销毁后预判切核）：直接按目标内核创建起播当前
      // 频道，无 fullscreen/vertical 恢复面
      resolving.value = true;
      playing.value = true;
      try {
        if (persistPref) Pref.playerKernel = target;
        final fresh = await KernelFactory.createByKernel(target);
        if (seq != _playSeq) {
          fresh.releasePlayCount(); // 让位：实例弃用防泄漏
          return;
        }
        player = fresh;
        await _playOn(fresh, ch, seq);
      } catch (e) {
        if (seq != _playSeq) return;
        resolving.value = false;
        SmartDialog.showToast('播放失败：$e');
      }
      return;
    }
    final wasFullScreen = kernel.isFullScreen.value;
    final wasVertical = kernel.isVertical.value;
    resolving.value = true;
    try {
      await KernelSwitcher.switchKernel(
        current: kernel,
        target: target,
        currentKey: Pref.playerKernel,
        persistPref: persistPref,
        resume: (fresh) async {
          if (seq != _playSeq) {
            // 切换窗口内已有更新的操作（换台/再切内核）接管：本实例
            // 弃用防泄漏，起播交给新代际链
            fresh.releasePlayCount();
            return;
          }
          if (wasFullScreen) {
            // 全屏标志先于 player 赋值落位（同 DetailController）：
            // 全屏页重建时控制层直接按全屏形态渲染
            fresh.isFullScreen.value = true;
            fresh.isVertical.value = wasVertical;
          }
          player = fresh;
          await _playOn(fresh, ch, seq);
        },
      );
    } catch (e) {
      if (seq != _playSeq) return; // 过期链的失败不弹（新链接管）
      SmartDialog.showToast('播放失败：$e');
    } finally {
      // 过期时由新代际链管理 resolving，勿清（防把新链的加载态误清）
      if (seq == _playSeq) resolving.value = false;
    }
  }

  /// 在 [fresh] 实例上起播当前频道（switchKernel.resume 与无实例切核共用）：
  /// 电视 UA（源配置 ua > 设置自定义 UA）+ 嗅探型频道重嗅探 + probe 取格式
  /// 判定（不轮换备线，切核失败有切换回退兜底）。[seq] = 发起切换时的代际，
  /// 嗅探/probe 窗口内代际更迭则整体让位
  Future<void> _playOn(PlayerKernel fresh, LiveChannel ch, int seq) async {
    var headers = <String, String>{};
    final srcUa = _source?.ua ?? '';
    if (srcUa.isNotEmpty) headers['User-Agent'] = srcUa;
    var url = ch.currentUrl;
    final sniffed = await _sniffSchemeUrl(url, headers);
    if (seq != _playSeq) return;
    bool? hlsHint;
    if (sniffed != null) {
      url = sniffed.url!;
      headers = mergeSniffHeaders(headers, sniffed.headers); // 防盗链头并入
    } else if (url.startsWith('http')) {
      final probe = await probeStream(url).timeout(
        const Duration(seconds: 5),
        onTimeout: () => (playable: false, isHls: null, isDash: null),
      );
      if (seq != _playSeq) return;
      hlsHint = probe.isHls;
    }
    await fresh.setDataSource(
      NetworkSource(videoSource: url, hlsHint: hlsHint),
      isLive: true,
      autoplay: true,
      onInit: () {
        if (seq == _playSeq) resolving.value = false; // 过期链不写状态
      },
      httpHeaders: resolvePlayHeaders(headers, url: url),
    );
    // 在途兜底：切换期间用户已离开电视 tab → 立即销毁防内核残留
    if (!shellIndexIsLive) await _destroyPlayer();
  }

  void nextChannel() => _step(1);

  void prevChannel() => _step(-1);

  void _step(int delta) {
    final all = flatChannels.toList();
    if (all.isEmpty) return;
    final cur = currentChannel.value;
    final idx = cur == null ? -1 : all.indexOf(cur);
    final next = all.elementAtOrNull(idx + delta);
    if (next != null) switchChannel(next);
  }

  Iterable<LiveChannel> get flatChannels sync* {
    for (final g in groups) {
      yield* g.channels;
    }
  }

  // ============ 收藏 ============

  bool isFav(LiveChannel ch) => favChannels
      .any((f) => f['name'] == ch.name && f['url'] == ch.currentUrl);

  void toggleFav(LiveChannel ch) {
    if (isFav(ch)) {
      favChannels.removeWhere(
          (f) => f['name'] == ch.name && f['url'] == ch.currentUrl);
    } else {
      favChannels.add({'name': ch.name, 'url': ch.currentUrl});
    }
    GStorage.site.put(
      SiteBoxKey.liveFavs,
      favChannels.map(Map<String, String>.from).toList(),
    );
    favChannels.refresh();
  }
}

/// 电视页（docs/player/LIVE-DESIGN.md §二）
/// 桌面：频道组列表(160) | 频道列表 | 播放器(上) + 频道面板(下)
/// 移动：播放器(16:9) + 组 chips + 频道列表
class LivePage extends StatefulWidget {
  const LivePage({super.key});

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  late final LiveController c = Get.put(LiveController());

  @override
  void initState() {
    super.initState();
    // 电视页自动化 id（2026-10-16 EPG 批次新增设置入口；弹窗内部 id 见
    // live_settings_sheet 的 live_settings.* scope）
    UiActions.bindScope('live', {
      'live.settings': () => showLiveSettingsSheet(context),
      'live.epg': () {
        final ch = c.currentChannel.value;
        if (ch != null) showLiveEpgSheet(context, ch, logo: c._sourceLogoOf(ch));
      },
      'live.fav': () => c.currentChannel.value != null
          ? c.toggleFav(c.currentChannel.value!)
          : null,
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('live');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop =
        MediaQuery.sizeOf(context).width > Bp.tablet || isLandscapeUiForm;
    // 无 AppBar；SafeArea 避开状态栏，播放器与点播页一致从状态栏下方开始
    return Scaffold(
      // 背景图启用时页底透明透出壳子背景层（AppBackground）
      backgroundColor: AppBackground.scaffoldColor,
      body: SafeArea(
        bottom: false,
        child: Obx(() {
        if (c.loading.value) {
          return const Center(
            child: SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        if (c.error.value.isNotEmpty) {
          // 「设置」= 换源弹层入口：无源/源空时重试无意义，直接引导换源
          return ErrorRetry(c.error.value,
              onRetry: c.hasSource ? c.reload : null,
              secondaryLabel: '设置',
              onSecondary: () => showLiveSettingsSheet(context));
        }
          // 背景启用时内容四周留白（画框式透出背景，不贴边）
          return Padding(
            padding: AppBackground.pageInset(context),
            child: isDesktop ? _desktop(context) : _mobile(context),
          );
        }),
      ),
    );
  }

  Widget _desktop(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 160, child: _groupList(context)),
        const VerticalDivider(width: 1, thickness: 1),
        SizedBox(width: 240, child: _channelList(context)),
        const VerticalDivider(width: 1, thickness: 1),
        Expanded(
          child: Column(
            children: [
              _playerArea(context),
              Expanded(child: _channelPanel(context)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _mobile(BuildContext context) {
    // 2026-10-16 三次修订（用户实锤）：EPG 节目信息卡从中间列（三栏中最窄
    // 一栏，~205dp）抽出，拉通至播放器与三栏之间**独占三栏全宽**——宽一倍
    // 后当前档/下一档各一行即可显示，卡高反而低于窄卡的多行布局。三栏
    // 本体不变：分组 | 当前频道卡+频道列表 | 源N 换台列
    return Column(
      children: [
        _playerArea(context),
        _epgBanner(context),
        Expanded(
          child: Row(
            children: [
              SizedBox(width: 104, child: _groupList(context)),
              Expanded(
                child: Column(
                  children: [
                    _currentCard(context),
                    Expanded(child: _channelList(context)),
                  ],
                ),
              ),
              _sourceColumn(context),
            ],
          ),
        ),
      ],
    );
  }

  /// 当前频道卡（主色填充，含收藏与设置入口）——频道列头部，
  /// 与分组列「通用频道N」/源列「源N」的选中块同排对齐
  Widget _currentCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Obx(() {
      final ch = c.currentChannel.value; // 同步段读 Rx（itemBuilder 外）
      if (ch == null) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
        child: Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: cs.primary,
            borderRadius: BorderRadius.circular(Ds.r3),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  ch.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: cs.onPrimary,
                  ),
                ),
              ),
              IconButton(
                tooltip: '电视设置',
                icon: Icon(Icons.settings,
                    color: cs.onPrimary, size: 20),
                onPressed: () => showLiveSettingsSheet(context),
              ),
              IconButton(
                tooltip: c.isFav(ch) ? '取消收藏' : '收藏频道',
                icon: Icon(
                  c.isFav(ch) ? Icons.favorite : Icons.favorite_border,
                  color: cs.onPrimary,
                  size: 20,
                ),
                onPressed: () => c.toggleFav(ch),
              ),
            ],
          ),
        ),
      );
    });
  }

  /// EPG 节目信息横幅（台标 + 当前节目 + 下一档；全宽独占三栏）。
  /// 整卡可点（触摸 + 遥控 OK）弹全天节目单（live_epg_sheet）。
  /// 2026-10-16 三次修订（用户实锤）：曾居中列（~205dp 宽）4 行文本仍被
  /// 省略号吃——拉通全宽后当前档/下一档各占一行即可读全：行 1「正在播
  /// 标题 … 时间段」（时间右对齐，长标题只挤标题不挤时间），行 2「下一档
  /// HH:mm 标题」长标题折两行兜底；总高 2 行，远低于窄卡布局
  Widget _epgBanner(BuildContext context) {
    return Obx(() {
      // 同步段读 Rx（epg 装载是对象内部字段更新，经 currentChannel.refresh 通知）
      final ch = c.currentChannel.value;
      if (ch == null) return const SizedBox.shrink();
      final cs = Theme.of(context).colorScheme;
      final epg = ch.epg;
      final current = epg?.current;
      final next = epg?.next;
      final logo = c._sourceLogoOf(ch);
      void open() => showLiveEpgSheet(context, ch, logo: logo);
      // AppColors 令牌非 const getter（日夜双轨，见 CLAUDE.md 设计令牌纪律）
      // ignore: prefer_const_constructors
      final grey = TextStyle(fontSize: 11, color: AppColors.text3);
      return Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
        child: DsFocusable(
          showBadge: false,
          borderRadius: 10,
          onActivate: open,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: open,
            child: Container(
              width: double.infinity,
              padding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: cs.surface,
                borderRadius: BorderRadius.circular(Ds.r3),
              ),
              child: Row(
                children: [
                  // 台标（tvg-logo 或源模板；无则图标占位）——中性近黑底，
                  // 透明 PNG 台标（白字/彩线）在浅卡上发糊，深底恒清晰
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: AppColors.logoBackdrop,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: logo.isEmpty
                        ? Icon(Icons.tv, size: 22, color: AppColors.text3)
                        : T4Image(logo,
                            width: 40,
                            height: 40,
                            fit: BoxFit.contain,
                            placeholder: const SizedBox.shrink()),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // 行 1：正在播 + 标题（弹性）+ 时间段（右对齐恒可见）
                        Row(
                          children: [
                            if (current != null)
                              Text('正在播 ', style: grey),
                            Expanded(
                              child: Text(
                                current?.title ?? '暂无节目单信息',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: current != null
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: current != null
                                      ? cs.onSurface
                                      : AppColors.text3,
                                ),
                              ),
                            ),
                            if (current != null) ...[
                              const SizedBox(width: 8),
                              Text(current.rangeText, style: grey),
                            ],
                          ],
                        ),
                        // 行 2：下一档（时间 + 标题；长标题折第二行）
                        const SizedBox(height: 4),
                        if (next != null)
                          Text.rich(
                            TextSpan(children: [
                              TextSpan(
                                  text: '下一档 ',
                                  style: TextStyle(color: AppColors.text3)),
                              TextSpan(
                                text: '${next.startHm} ${next.title}',
                                style: TextStyle(
                                  color:
                                      cs.onSurface.withValues(alpha: 0.75),
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ]),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 11.5, height: 1.35),
                          )
                        else
                          Text('暂无下一档信息', style: grey),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  // 可展开提示（全天节目单入口）
                  Icon(Icons.unfold_more, size: 16, color: AppColors.text3),
                ],
              ),
            ),
          ),
        ),
      );
    });
  }

  /// 源列：当前频道的多条线路自动命名 源1/源2/…（≥2 条才显示）
  Widget _sourceColumn(BuildContext context) {
    return Obx(() {
      final ch = c.currentChannel.value; // 同步段读（play 里 refresh 会触发）
      final urls = ch?.urls ?? const <String>[];
      if (urls.length < 2) return const SizedBox.shrink();
      final selectedIdx = ch!.currentUrlIndex;
      return SizedBox(
        width: 68,
        child: ListView.separated(
          padding: const EdgeInsets.all(8),
          itemCount: urls.length,
          separatorBuilder: (_, _) => const SizedBox(height: 6),
          itemBuilder: (context, i) => _panelTile(
            context,
            label: '源${i + 1}',
            selected: selectedIdx == i,
            onTap: () {
              if (ch.currentUrlIndex == i) return;
              ch.currentUrlIndex = i;
              c.play(ch); // 同频道换线强制重播；play 内 refresh 刷新选中态
            },
          ),
        ),
      );
    });
  }

  Widget _playerArea(BuildContext context) {
    final mq = MediaQuery.sizeOf(context);
    // 可用高（去状态栏与页边距）：播放器区与下方频道/源面板的分界
    final available = mq.height - MediaQuery.paddingOf(context).top - 40;
    // 播放区按 16:9 视窗适配（2026-10-16 用户实锤重设计「窗口大小很随意、
    // 视频区占高过低、画面比例不对」）：旧实现宽屏恒 340 高——1080p 大屏
    // 上只占 35%，且容器 4.5:1 与 16:9 画面撕裂观感。宽屏先按内容区宽算
    // 16:9 理想高，超上限（大屏 62% / 矮视口 55%，其余让给面板）则按高
    // 反推宽——视窗即 16:9，两侧透出页面背景而非大块黑边，对齐主流播放器
    // （YouTube/B 站/央视影音均按 16:9 视窗布局）
    return LayoutBuilder(
      builder: (context, cons) {
        final double height;
        if (mq.width > Bp.tablet) {
          final cap = available * (available > 640 ? 0.62 : 0.55);
          height = math.min(cons.maxWidth * 9 / 16, cap);
        } else {
          // 窄屏（手机竖屏）维持全宽 16:9；矮视口最多占 55%
          height = math.min(cons.maxWidth * 9 / 16, available * 0.55);
        }
        return SizedBox(
          width: double.infinity,
          height: height,
          child: Center(
            // 视窗宽度由 16:9 反推（≤ 可用宽）；宽屏高受限时居中留白
            child: SizedBox(
              width: height * 16 / 9,
              height: height,
              child: Obx(() {
                final player = c.player;
                final title = c.currentChannel.value?.name ?? '电视';
                if (player == null) {
                  // 无内核（首播创建期）：黑底连接态占位（不可交互，播放区
                  // 尚无视图可挂）
                  return Container(
                    color: Colors.black,
                    alignment: Alignment.center,
                    child: const Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 26,
                          height: 26,
                          child: CircularProgressIndicator(
                            color: Colors.white,
                            strokeWidth: 2,
                          ),
                        ),
                        SizedBox(height: 8),
                        Text('正在连接频道…',
                            style: TextStyle(color: Colors.white70)),
                      ],
                    ),
                  );
                }
                // 换台：上一台/下一台回调；scene=live（D10）——控制层裁场景专属钮，
                // seek 类按 duration>0 判定（假电视照常出进度条/时间/倍速）
                // TV 遥控（2026-09-27）：播放器容器可聚焦（DsFocusable 焦点框）；
                // OK=进全屏（与点播详情页播放器预览同通道：onEnterFullScreenRequest
                // 优先、triggerFullScreen 兜底——勿另写第三条全屏路径）；
                // descendantsFocusable=true 让内嵌控制栏按钮可获焦，PlatformView
                // 禁缩放（transform 破坏合成）
                final view = DsFocusable(
                  showBadge: false,
                  focusScale: 1.0,
                  descendantsFocusable: true,
                  borderRadius: 2,
                  onActivate: () {
                    final p = c.player;
                    if (p?.onEnterFullScreenRequest != null) {
                      p!.onEnterFullScreenRequest!.call();
                    } else {
                      unawaited(p?.triggerFullScreen(status: true));
                    }
                  },
                  child: buildKernelView(
                    player,
                    KernelViewConfig(
                      title: title,
                      scene: PlayerScene.live,
                      // 非全屏顶栏返回 = 销毁播放器并回到点播页（双内核统一机制）
                      onHostBackRequest: c.exitToVodTab,
                      onPrevEpisode: c.prevChannel,
                      onNextEpisode: c.nextChannel,
                      onEnterPip: c.enterPip,
                      // 内核切换（2026-10-08 下拉直选）：底栏内核钮下拉菜单与倍速/
                      // 画质形态统一；选定即走 LiveController.switchKernel（persistPref
                      // 缺省 true，与面板时代行为一致）
                      onKernelPick: (target) => c.switchKernel(target),
                      // 宿主当前内核观察源：全屏中切内核时 KernelFullscreenPage 随其
                      // 原位重建（§4.2 原位换面，不 pop 路由）
                      kernelHolder: c.rxPlayer,
                    ),
                  ),
                );
                if (!c.resolving.value) return view;
                // 防双圈（2026-10-17 用户实锤「双重转圈」；对齐详情页
                // 2026-09-12「loading 视觉只属于一层」范式）：内核自身加载
                // 占位/缓冲圈（dataStatus==loading 或 isBuffering）显示期间、
                // 控制栏唤起时，本遮罩整体让位——否则 54% 半透明黑罩会与
                // 底下 Exo/MPV 视图自带的缓冲圈同屏透出，视觉成两个孤圈
                if (player.showControls.value ||
                    player.dataStatus.value == DataStatus.loading ||
                    player.isBuffering.value) {
                  return view;
                }
                // 加载中（换台/起播等待）：内核视图常驻 + 转圈遮罩（IgnorePointer
                // 手势穿透）——2026-10-17 用户诉求「视频没加载出来不应阻止切内核」：
                // 旧实现 resolving 即整体替换为占位，控制栏/内核切换入口随
                // 子树摘除点不到；与详情页「播放器视图常驻（busy 期间手势层
                // 活着，控制栏照常可唤起）」同口径
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    view,
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Container(
                          color: Colors.black54,
                          alignment: Alignment.center,
                          child: const Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // 重绘隔离（PERF B0-1）：转圈 60fps 止步于此
                              RepaintBoundary(
                                child: SizedBox(
                                  width: 26,
                                  height: 26,
                                  child: CircularProgressIndicator(
                                    color: Colors.white,
                                    strokeWidth: 2,
                                  ),
                                ),
                              ),
                              SizedBox(height: 8),
                              Text('正在连接频道…',
                                  style: TextStyle(color: Colors.white70)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              }),
            ),
          ),
        );
      },
    );
  }

  Widget _groupList(BuildContext context) {
    return Obx(() {
      // Rx 必须在 Obx builder 同步段读取：ListView.builder 的 itemBuilder 在
      // layout 阶段惰性调用，其中的 Rx 读取不会注册依赖 → 选中态不刷新
      final gi = c.groupIndex.value;
      final favFirst = c.favChannels.isNotEmpty;
      final items = <String>[
        if (favFirst) '我的收藏',
        ...c.groups.map((g) => g.name),
      ];
      return ListView.separated(
        padding: const EdgeInsets.all(8),
        itemCount: items.length,
        separatorBuilder: (_, _) => const SizedBox(height: 6),
        itemBuilder: (context, i) {
          final realIndex = i - (favFirst ? 1 : 0);
          return _panelTile(
            context,
            label: items[i],
            selected: gi == realIndex,
            onTap: () => c.groupIndex.value = realIndex,
          );
        },
      );
    });
  }

  /// 三列面板的统一卡片块（选中主色填充，风格对齐参考布局）
  Widget _panelTile(
    BuildContext context, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final cs = Theme.of(context).colorScheme;
    // TV 遥控（2026-09-27）：统一焦点视觉（DsFocusable 描边+光晕+OK 激活）
    return DsFocusable(
      showBadge: false,
      borderRadius: 10,
      onActivate: onTap,
      child: Material(
      color: selected ? cs.primary : cs.surface,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.center,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? cs.onPrimary : cs.onSurface,
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _channelList(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Obx(() {
      // current 提前在同步段读取：换台时 currentChannel 变化才能触发列表
      // 重建（itemBuilder 里的 Rx 读取不注册依赖，选中态会停在旧台）
      final current = c.currentChannel.value;
      final gi = c.groupIndex.value;
      final channels = gi == -1
          ? [
              for (final f in c.favChannels)
                LiveChannel(name: f['name'] ?? '', urls: [f['url'] ?? '']),
            ]
          : (c.groups.elementAtOrNull(gi)?.channels ?? const <LiveChannel>[]);
      if (channels.isEmpty) {
        return Center(
            child: Text('该分组暂无频道', style: TextStyle(color: cs.outline)));
      }
      // 全局序号（对齐参考布局：频道行首数字跨组连续）
      var before = 0;
      for (var g = 0; g < gi; g++) {
        before += c.groups[g].channels.length;
      }
      return ListView.separated(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
        itemCount: channels.length,
        separatorBuilder: (_, _) => const SizedBox(height: 6),
        itemBuilder: (context, i) {
          final ch = channels[i];
          final selected = current?.name == ch.name &&
              current?.currentUrl == ch.currentUrl;
          final no = gi == -1 ? i + 1 : before + i + 1;
          // TV 遥控（2026-09-27）：统一焦点视觉 + OK 切台
          return DsFocusable(
            showBadge: false,
            borderRadius: 10,
            onActivate: () => c.switchChannel(ch),
            child: Material(
            color:
                selected ? cs.primary.withValues(alpha: 0.08) : cs.surface,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => c.switchChannel(ch),
              child: Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Row(
                  children: [
                    SizedBox(
                      width: 24,
                      child: Text(
                        '$no',
                        style: TextStyle(
                          fontSize: 11,
                          color: selected ? cs.primary : AppColors.text3,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    // 台标（todo4#19：频道 tvg-logo 或源 logo 模板，T4Image
                    // 磁盘缓存加载，失败隐藏不占位）
                    if (c._sourceLogoOf(ch).isNotEmpty) ...[
                      T4Image(c._sourceLogoOf(ch),
                          width: 22,
                          height: 22,
                          fit: BoxFit.contain,
                          placeholder: const SizedBox.shrink()),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        ch.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight:
                              selected ? FontWeight.w600 : FontWeight.w400,
                          color: selected ? cs.primary : cs.onSurface,
                        ),
                      ),
                    ),
                    if (selected)
                      Icon(Icons.play_circle_fill,
                          size: 16, color: cs.primary),
                  ],
                ),
              ),
            ),
          ),
        );
        },
      );
    });
  }

  Widget _channelPanel(BuildContext context) {
    return Obx(() {
      final ch = c.currentChannel.value;
      if (ch == null) return const SizedBox.shrink();
      final epg = ch.epg;
      final current = epg?.current;
      final next = epg?.next;
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('当前频道：${ch.name}',
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.w600)),
                ),
                IconButton(
                  tooltip: '电视设置',
                  icon: const Icon(Icons.settings, size: 20),
                  onPressed: () => showLiveSettingsSheet(context),
                ),
                Obx(() => IconButton(
                      tooltip: c.isFav(ch) ? '取消收藏' : '收藏频道',
                      icon: Icon(
                        c.isFav(ch) ? Icons.favorite : Icons.favorite_border,
                        color: c.isFav(ch)
                            ? Theme.of(context).colorScheme.primary
                            : null,
                        size: 20,
                      ),
                      onPressed: () => c.toggleFav(ch),
                    )),
              ],
            ),
            // EPG 节目信息（当前节目 + 下一档；节目单可滚动看全天）
            if (current != null) ...[
              Text(
                '正在播：${current.rangeText} ${current.title}',
                style: const TextStyle(
                    fontSize: 13, fontWeight: FontWeight.w600),
              ),
              if (next != null)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text('下一档：${next.startHm} ${next.title}',
                      style: TextStyle(fontSize: 12, color: AppColors.text3)),
                ),
              if (epg != null && epg.programs.length > 2)
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.only(top: 8),
                    children: [
                      for (final p in epg.programs)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            '${p.rangeText}  ${p.title}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: p.isNow
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: p.isNow
                                  ? Theme.of(context).colorScheme.primary
                                  : AppColors.text3,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
            ] else
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text('暂无节目单信息',
                    style: TextStyle(fontSize: 12, color: AppColors.text3)),
              ),
            if (ch.urls.length > 1)
              Wrap(
                spacing: 6,
                children: [
                  for (var i = 0; i < ch.urls.length; i++)
                    ChoiceChip(
                      label: Text('源${i + 1}'),
                      selected: ch.currentUrlIndex == i,
                      onSelected: (_) {
                        ch.currentUrlIndex = i;
                        // 同频道换线需强制重播（play 内 refresh 刷新选中态）
                        c.play(ch);
                      },
                    ),
                ],
              ),
          ],
        ),
      );
    });
  }
}
