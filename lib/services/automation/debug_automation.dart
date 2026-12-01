import 'dart:async' show unawaited;
import 'dart:convert' show jsonDecode, jsonEncode;

import 'package:flutter/foundation.dart' show debugPrint, kReleaseMode;
import 'package:flutter/widgets.dart'
    show FocusManager, Navigator;
import 'package:ds_player/utils/theme_utils.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:flutter/scheduler.dart'
    show FrameTiming, SchedulerBinding;
import 'package:flutter/services.dart' show MethodChannel, SystemNavigator;

import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/models/common/theme/theme_color_type.dart'
    show colorThemeTypes;
import 'package:ds_player/models/t4/t4.dart'
    show PlayType, T4Episode, T4PlayResult, T4Site, T4Vod;
import 'package:ds_player/pages/action/action_entry.dart'
    show executeSpecialAction;
import 'package:ds_player/pages/agent/agent_controller.dart';
import 'package:ds_player/pages/agent/agent_pane.dart';
import 'package:ds_player/pages/detail/binge_mode.dart' show BingeMode;
import 'package:ds_player/pages/detail/detail_controller.dart';
import 'package:ds_player/pages/plugins/widgets/py_deps_sheet.dart';
import 'package:ds_player/services/agent/agent_runtime.dart';
import 'package:ds_player/services/infra/asset_pack.dart';
import 'package:ds_player/services/automation/automation_core.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/site/detail_source_queue.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/binary_plugin/service_model.dart';
import 'package:ds_player/services/binary_plugin/py_runtime.dart';
import 'package:ds_player/services/plugin_center.dart';
import 'package:ds_player/plugin/player_kernel/widgets/kernel_top_bar.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/pages/child_lock/child_lock_controller.dart';
import 'package:ds_player/services/gateway/local_gateway.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/plugin_market/market_manager.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_exporter.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:ds_player/pages/live/live_page.dart';
import 'package:ds_player/services/t4/live_profiles.dart';
import 'package:ds_player/pages/shared/vod_entry.dart' show FolderArgs, openVod;
import 'package:ds_player/pages/home/home_controller.dart';
import 'package:ds_player/models/common/custom_tab.dart';
import 'package:ds_player/pages/shell/shell_page.dart';
import 'package:ds_player/pages/search/search_controller.dart';
import 'package:ds_player/pages/vod/vod_controller.dart';
import 'package:ds_player/services/player/pip_service.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';import 'package:ds_player/services/qjs_plugin/qjs_engine_ipc.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/py_plugin/py_worker_client.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/pages/web/web_host_controller.dart';
import 'package:ds_player/services/web/web_bridge.dart' show DsBridge;
import 'package:ds_player/services/web/web_window_bridge.dart' show WebWindowBridge;
import 'package:collection/collection.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/site/site_checker.dart'
    show
        SiteChecker,
        SiteCheckOptions,
        SiteCheckMode,
        SiteCheckScope,
        scopeMatches;
import 'package:ds_player/services/t4/action_result.dart'
    show dispatchActionResult, SpecialResult, ToastResult;
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/services/t4/parse_manager.dart'
    show ParseManager, T4Parser;
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/pages/settings/tabs/about_tab.dart' show applyFactoryReset;
import 'package:ds_player/services/sandbox/sandbox_service.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/wide_layout.dart' show isLandscapeUiForm;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// Debug 自动化通道（debug/release 包都生效）：adb 广播 → MainActivity → 本服务。
///
/// 用法（配合 adb，彻底替代坐标盲点；自绘控件经 UiActions 注册表按 id 点击）：
/// ```
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action tab   --es arg 1    # 切 tab（0首页/1点播/2电视/3搜索）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action site  --es arg DS音乐  # 按名切源（纯数字=按序号）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action kernel --es arg mpv  # 切内核 exo/mpv
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action hwrender --es arg 0/1
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action play                # 进当前点播列表第一个详情并自动播放
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action live   --es arg <URL>  # 配置并启用电视地址
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action channel --es arg CCTV4  # 电视切台（按名包含/纯数字序号）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action source --es arg 2      # 当前频道切源（序号 1 起）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action repeat --es arg 3      # 循环模式 0停止/1顺序/2列表循环/3单集循环
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action seekend                # seek 至片尾-2s 并恢复播放
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action fs                   # 进全屏（竖屏视频可测上下滑切集）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action line   --es arg 1      # 详情切线路（序号 0 起）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action quality --es arg 1     # 切画质（序号 0 起）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action ep     --es arg 5      # 跳第 n 集（序号 0 起，按播放序列）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action lastep                # 跳当前线路最后一集（续播下一部验证入口）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action speed  --es arg 2.0    # 倍速
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action danmu                # 弹幕开关
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action pip                  # 画中画
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action fav                  # 收藏/取消收藏当前片
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action nav    --es arg settings # 路由跳转（settings/favorite/history）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action tap    --es arg player.next # 按语义 id 点击自绘控件
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action mktinstall --es arg <条目id> # 安装市场条目（官方 install 链）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action svc    --es arg "start|stop|restart|autostart <服务id> [on|off]" # 服务控制直驱
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action danmaku_base --es arg <baseURL> # 弹幕接口注入（空串重置官方）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action qjs    --es arg start|ping|crash|stat # :qjs 引擎进程隔离验证
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action list                  # logcat 列出当前全部可点 id
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action back
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action reload               # 重载点播列表
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action install --es arg <zip/apk绝对路径>  # 插件包导入（binary 验收）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action binplug --es arg "status|start|stop|restart|kill9 [插件名]"  # binary 插件服务控制（缺插件名取首个）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action exit                 # 退出 app
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action perf --es arg start # 帧时间采样开（debug-only，T18）
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action perf --es arg stop  # 输出 build/raster p50/p95 到 logcat
/// adb shell am broadcast -a com.dsplayer.DEBUG --es action dump                # 状态转储到 logcat [DSDEBUG]
/// ```
abstract final class DebugAutomation {
  static const _channel = MethodChannel('com.dsplayer/debug');

  /// main() 里调用
  static void register() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'cmd') {
        final args = call.arguments as Map?;
        // 统一走 AutomationCore（串行链）：adb/真机通道与 MCP/Agent 共用
        // 同一排队，回执不串扰（评审 P2-2）
        await AutomationCore.handle(
            args?['action']?.toString(), args?['arg']?.toString());
      }
      return null;
    });
  }

  static DetailController? get _detail =>
      Get.isRegistered<DetailController>() ? Get.find<DetailController>() : null;

  /// 最近一次动作的回执文本（_toast 写入）——AutomationCore（MCP/Agent
  /// 共享层，AICHAT-REMOTE-DESIGN §4.1）读它组装 ActionResult。**业务成败
  /// 语义在文本里**（如「未找到源: x」），ok 只表达执行链路是否抛异常。
  static String? _lastResult;

  /// AutomationCore 消费口（handle 每次执行前清空）
  static String? get lastResult => _lastResult;

  /// 最近一次动作的结构化结果（B4/M4：查询类动作写入——services list/
  /// pystate；logcat 输出保留，data 供 MCP/Agent 程序化消费）。
  /// handle 每次执行前清空
  static Map<String, dynamic>? lastData;

  /// action 注册表（M1，2026-10-02 敏捷地基 B4）：116 个动作按名直查，
  /// 新增 action = 加一行闭包，不再往巨型 switch 里插（AGILE-FOUNDATION-
  /// PLAN M1）。行为等价：未知 action 维持原 switch 无 default 的静默
  /// （仅补 logcat 提示，不动 _lastResult 回执语义）。
  static final Map<String, Future<void> Function(String?)> _actions =
      _buildActions();

  static Map<String, Future<void> Function(String?)> _buildActions() {    final m = <String, Future<void> Function(String?)>{
    'tab': (arg) async {
      final shell = Get.find<ShellController>();
      // 纯数字 = 壳页面下标（[ShellController.pageSlotIds] 位置，含恒挂载的
      // 点播/电视）；也可直接给 nav id / 语义名（home/vod/live/
      // search/agent/lab/profile，2026-10-20 新增——点播/电视/实验室可关
      // 后数字下标易错位，语义名更稳）。
      // 非数字且非语义名 = 自定义 tab label contains 唯一命中才切
      final a = arg?.trim() ?? '';
      const named = {
        'home': 'nav.home',
        'vod': 'nav.vod',
        'live': 'nav.live',
        'search': 'nav.search',
        'agent': 'nav.agent',
        'lab': 'nav.lab',
        'profile': 'nav.profile',
        'me': 'nav.profile',
      };
      final i = int.tryParse(a);
      if (i != null) {
        shell.switchTab(i);
        return;
      }
      final navId = a.startsWith('nav.') ? a : named[a];
      if (navId != null) {
        if (!shell.switchToId(navId)) {
          _toast('$arg 对应页面当前不可用（开关已关闭）');
        }
        return;
      }
      final matches =
          shell.enabledCustomTabs.where((c) => c.label.contains(a)).toList();
      if (matches.length == 1) {
        final idx = shell.customTabBaseIndex +
            shell.enabledCustomTabs.indexOf(matches.first);
        shell.switchTab(idx);
        _toast('已切到自定义 tab「${matches.first.label}」');
      } else {
        _toast(matches.isEmpty
            ? '无 label 含「$a」的自定义 tab'
            : 'label 含「$a」命中 ${matches.length} 个 tab，需唯一');
      }
    },
    'labtab': (arg) async {
      // 切实验室常驻 tab（2026-10-20）：arg on/off 开关常驻，无参=切 tab。
      // 开关关闭时提示去外观页开启（与 search 同口径，不静默压路由）
      final shell = Get.find<ShellController>();
      final a = (arg ?? '').trim();
      if (a == 'on' || a == 'off') {
        final v = a == 'on';
        Pref.showLabTab = v;
        shell.showLabTab.value = v;
        _toast('实验室常驻 ${v ? '已开启' : '已关闭'}');
        return;
      }
      if (!shell.showLabTab.value) {
        _toast('实验室常驻已关闭（外观页可开启，或 labtab on）');
      } else {
        shell.switchTab(shell.labTabIndex);
        _toast('已切到实验室 tab');
      }
    },
    'tabcfg': (arg) async {
      // 通用底栏常驻开关（2026-10-20）：arg = `<tab> [on|off]`。
      // tab ∈ home/vod/live/search/agent/lab；无参第二段 = 翻转。
      // 点播/电视 2026-10-20 起也可关（新装默认只显示 首页/AI/实验室/我的）
      final shell = Get.find<ShellController>();
      final parts = (arg ?? '').trim().split(RegExp(r'\s+'));
      final name = parts.isEmpty ? '' : parts[0];
      final sw = parts.length > 1 ? parts[1] : '';
      final RxBool? rx = switch (name) {
        'home' => shell.showHomeTab,
        'vod' => shell.showVodTab,
        'live' => shell.showLiveTab,
        'search' => shell.showSearchTab,
        'agent' => shell.showAgentTab,
        'lab' => shell.showLabTab,
        _ => null,
      };
      if (rx == null) {
        _toast('tabcfg 需要 tab 名（home/vod/live/search/agent/lab）'
            ' [+ on|off]，省略则翻转');
        return;
      }
      final v = sw.isEmpty ? !rx.value : sw == 'on';
      switch (name) {
        case 'home':
          Pref.showHomeTab = v;
        case 'vod':
          Pref.showVodTab = v;
        case 'live':
          Pref.showLiveTab = v;
        case 'search':
          Pref.showSearchTab = v;
        case 'agent':
          Pref.showAgentTab = v;
        case 'lab':
          Pref.showLabTab = v;
      }
      rx.value = v;
      _toast('$name 常驻 ${v ? '已开启' : '已关闭'}');
    },
    'webapi': (arg) async {
      // Web 源快捷配置（Web 源设计 §十一）：arg = web://url 或本地
      // file://xxx.html 路径（.html/.htm 形态自动 web）。名称取路径末段。
      // 模拟器上 sdcard 标准路径可能 FUSE 不可读（雷电 errno 13 实锤），
      // 可填 app 私有外部目录路径绕行（真机走 spider/html 扫描无需此通道）
      final api = (arg ?? '').trim();
      if (api.isEmpty) {
        _toast('webapi 需要 arg=web://url 或 file://xxx.html');
        return;
      }
      var name = api;
      final schemeEnd = api.indexOf('://');
      if (schemeEnd > 0) {
        final rest = api.substring(schemeEnd + 3);
        final slash = rest.lastIndexOf('/');
        name = slash >= 0 ? rest.substring(slash + 1) : rest;
      }
      if (name.toLowerCase().endsWith('.html')) {
        name = name.substring(0, name.length - 5);
      } else if (name.toLowerCase().endsWith('.htm')) {
        name = name.substring(0, name.length - 4);
      }
      SiteController.to.addManualSite(name: name.isEmpty ? 'Web 源' : name, api: api);
      final target = SiteController.to.sites.lastOrNull;
      if (target != null) {
        SiteController.to.setCurrent(target);
        _toast('已添加并切换 Web 源: ${target.name}');
      }
    },
    'webfs': (arg) async {
      // Web 全屏开关（Web 源设计 §6.1 三通道之一）：无参 = toggle；当前路由
      // 在 /web-fs = 请求退出，否则请求进入。经前台桥转发（注册表末位 =
      // 全屏页在栈时为全屏页 exit→pop，否则小窗 pane enter→全屏路由）
      final fs = Get.currentRoute == Routes.webFs;
      final wantExit = (arg ?? '').isEmpty ? fs : arg == 'off';
      DsBridge.requestFullscreen(!wantExit);
      _toast(wantExit ? 'Web 退出全屏' : 'Web 进入全屏');
    },
    'webautofs': (arg) async {
      // Web 源「默认全屏打开」按源开关（2026-10-19）：arg = on/off/空=toggle，
      // 作用对象 = 当前活跃 Web 源（点播 current 优先，回退首页源）——
      // 切源到它就自动全屏。无 Web 源时明确回执不静默
      final curSite = SiteController.to.current.value;
      final home = SiteController.to.homeSite;
      final site = curSite?.isWeb == true
          ? curSite
          : (home?.isWeb == true ? home : null);
      if (site == null) {
        _toast('当前没有活跃的 Web 源（先切到一个 Web 源）');
        return;
      }
      final cur = SiteController.to.isWebFullscreenDefault(site.key);
      final next = (arg ?? '').isEmpty ? !cur : (arg == 'on');
      SiteController.to.setWebFullscreenDefault(site.key, next);
      _toast('${site.name} 默认全屏 → ${next ? '开' : '关'}');
    },
    'webeval': (arg) async {
      // 页面 JS 远程求值（Web 源/booster 开发调试通道，2026-10-11）：
      // arg = JS 片段，在最近活跃 WebPane 上执行，结果打 logcat [DSDEBUG]
      //——HTML 内注入按钮等无法注册 UiActions id 的场景走它（坐标盲点禁令）
      final js = arg ?? '';
      if (js.isEmpty) {
        _toast('webeval 需要 arg=JS 片段');
        return;
      }
      final c = WebHostController.lastController;
      if (c == null) {
        _toast('无活跃 Web 页面');
        return;
      }
      try {
        // callAsyncJavaScript：await 页面 Promise（evaluateJavascript 对
        // Promise 只回 {}——异步探测拿不到结果，实锤）
        final r = await c.callAsyncJavaScript(
            functionBody: 'return eval(jsSrc);', arguments: {'jsSrc': js});
        debugPrint('[DSDEBUG] webeval ← ${r?.value}');
        _toast('webeval 完成（结果见 logcat）');
      } catch (e) {
        debugPrint('[DSDEBUG] webeval error: $e');
        _toast('webeval 失败：$e');
      }
    },
    'prowebeval': (arg) async {
      // open 版移除服务端托管页，prowebeval 已成死命令（源检测回退本地页）。
      // 保留动作名兼容旧脚本，仅回执 open 版不再有此通道。
      _toast('prowebeval 已随 open 化移除（源检测为本地页）');
    },
    'wineval': (arg) async {
      // Web 多开窗口 JS 远程求值（WEB-WINDOW-DESIGN v2 验收通道）：
      // arg = JS 表达式，在最近打开的原生窗口页面执行（Promise-aware
      // evalJs 通道），结果打 logcat [DSDEBUG]——窗口桥链路
      // （ds.js 注入/信封转发/__dsEval 回查）的自动化验证口
      final js = arg ?? '';
      if (js.isEmpty) {
        _toast('wineval 需要 arg=JS 表达式');
        return;
      }
      final winId = WebWindowBridge.latestWinId;
      if (winId == null) {
        _toast('无活 Web 窗口');
        return;
      }
      try {
        final v = await WebWindowBridge.evalJs(winId, js)
            .timeout(const Duration(seconds: 25));
        debugPrint('[DSDEBUG] wineval ← $v');
        _toast('wineval 完成（结果见 logcat）');
      } catch (e) {
        debugPrint('[DSDEBUG] wineval error: $e');
        _toast('wineval 失败：$e');
      }
    },
    'search': (arg) async {
      // 搜索直驱：arg=关键词 → 切搜索 tab 并直接发起（TV 键盘逐键
      // 焦点导航不可自动化，input text 打不进自绘键盘——2026-09-29
      // 文本预览真机验收实锤；走 controller 单一入口与手输同链路）
      if (arg == null || arg.isEmpty) {
        _toast('search 需要 arg=关键词');
      } else {
        final shell = Get.find<ShellController>();
        // 搜索 tab 关闭时 searchTabIndex 指向的位置实为 AI/我的
        // （_fixedTailIndex 不含自身开关，小米真机实锤切到 AI 页）
        if (!shell.showSearchTab.value) {
          _toast('搜索 tab 已关闭（外观开关），请先开启');
        } else {
          final sc = Get.isRegistered<SearchController>()
              ? Get.find<SearchController>()
              : Get.put(SearchController(), permanent: true);
          shell.switchTab(shell.searchTabIndex);
          sc.search(arg);
          _toast('已搜索 $arg');
        }
      }
    },
    'site': (arg) async {
      // 纯数字 = 按序号；否则按名称包含匹配。基集 = activeSites：
      // 禁用源切不到（§五全入口生效；自动化验证「禁用源不可达」正是本语义）
      final sites = SiteController.to.activeSites.toList();
      final target = int.tryParse(arg!) != null
          ? (int.parse(arg) < sites.length ? sites[int.parse(arg)] : null)
          : sites.firstWhereOrNull((e) => e.name.contains(arg));
      if (target != null) {
        SiteController.to.setCurrent(target);
        _toast('已切源 ${target.name}');
      } else {
        _toast('未找到源: $arg');
      }
    },
    'sitecfg': (arg) async {
      // 添加接口配置并激活（arg = 接口 URL，含鉴权 query）。语义化配置
      // 通道：TV/真机联调免 UI 输入（与 site/theme 同类自动化面）
      final url = (arg ?? '').trim();
      if (url.isEmpty) {
        _toast('sitecfg 需要接口 URL');
      } else {
        final err = await SiteController.to.addAndActivateProfile(url);
        _toast(err ?? '接口已添加并启用');
      }
    },
    'py': (arg) async {
      // 切 py 源（arg=名称包含匹配；缺省取第一个 py 源。py 源联调驱动用）
      final pySites = SiteController.to.sites.where((s) => s.isPy).toList();
      if (pySites.isEmpty) {
        _toast('无 py 源（未授权/接口无 type=3/本地目录为空）');
      } else {
        final target = (arg ?? '').isEmpty
            ? pySites.first
            : pySites.firstWhereOrNull((e) => e.name.contains(arg!));
        if (target == null) {
          _toast('未找到 py 源: $arg（现有 ${pySites.map((s) => s.name).join('、')}）');
        } else {
          SiteController.to.setCurrent(target);
          _toast('已切 py 源 ${target.name} (${target.sourceType})');
        }
      }
    },
    'pyseed': (arg) async {
      // 以 app 身份在 sdcard 本地源目录种测试源（验证扫描/加载链路）
      await PySourceStore.seedLocalTest();
      await SiteController.to.syncPyLocalSources(force: true);
      _toast('已种入本地测试源并重新扫描');
    },
    'pysync': (arg) async {
      // 重新扫描 sdcard 本地 py 源目录（adb push 新源后入库用，无种子副作用）
      await SiteController.to.syncPyLocalSources(force: true);
      _toast('已重新扫描本地 py 源');
    },
    'pywrite': (arg) async {
      // py 写入守卫开关（fs_guard 模式，批次 #4 语义）：arg on=off（全放行）
      // / off=audit（默认，写删记日志放行）/ 缺省=翻转
      final cur = Pref.pyWriteGrant;
      final next = (arg ?? '').isEmpty ? !cur : arg == 'on';
      Pref.pyWriteGrant = next;
      await PyPluginManager.applyFsGuardMode();
      _toast('py 写入守卫 → ${next ? '关闭(fs_guard off)' : '审计(fs_guard audit)'}');
    },
    'pykeepalive': (arg) async {
      // py 抗杀保活开关（绑定 flags 切换）：arg on=BIND_IMPORTANT（抗杀）
      // / off=BIND_NOT_FOREGROUND（压权默认）/ 缺省=翻转；切换即重绑生效
      final cur = Pref.pyKeepAlive;
      final next = (arg ?? '').isEmpty ? !cur : arg == 'on';
      Pref.pyKeepAlive = next;
      await PyPluginManager.applyKeepAlive();
      _toast('py 抗杀保活 → ${next ? '开(IMPORTANT)' : '关(NOT_FOREGROUND)'}');
    },
    'pystate': (arg) async {
      // py 引擎状态转储（真机取证）：装/版本/绑定/ping 存活/被清理计数/
      // 保活开关/宿主进程重要性。BIND_IMPORTANT 下插件档位=宿主档位，
      // importance 参考：100 前台 / 125 前台服务 / 200 可见 / 300 服务 /
      // 400+ 缓存（被杀时 ping 失败 + 绑定=否）
      final inst = await PyPluginManager.isInstalled();
      String pingStr;
      try {
        final p = await PyPluginManager.ping();
        pingStr = p == null ? '无响应' : 'ok(engine=${p['engine']})';
      } catch (_) {
        pingStr = '失败';
      }
      final imp = await PyPluginManager.hostImportance();
      // B4/M4：结构化回执（logcat 摘要保留）
      lastData = {
        'installed': inst,
        'version': PyPluginManager.pluginVersion,
        'bound': PyPluginManager.isBound,
        'ping': pingStr,
        'notBoundStrikes': PyPluginManager.notBoundStrikes,
        'keepAlive': Pref.pyKeepAlive,
        'hostImportance': imp,
      };
      _toast('py引擎: ${inst ? "已装 ${PyPluginManager.pluginVersion ?? '?'}" : "未装"}'
          ' 绑定=${PyPluginManager.isBound ? "是" : "否"} ping=$pingStr'
          ' 被清理=${PyPluginManager.notBoundStrikes}次'
          ' 保活=${Pref.pyKeepAlive ? "开" : "关"} 宿主重要性=$imp');
    },
    'homesite': (arg) async {
      // 设独立首页源（arg 同 site：序号/名称包含）；无参 = 恢复跟随点播
      if ((arg ?? '').isEmpty) {
        SiteController.to.setHomeSiteKey(null);
        _toast('首页源已恢复跟随点播');
      } else {
        // 基集 = activeSites（禁用源设不成首页源，§五全入口生效）
        final sites = SiteController.to.activeSites.toList();
        final target = int.tryParse(arg!) != null
            ? (int.parse(arg) < sites.length ? sites[int.parse(arg)] : null)
            : sites.firstWhereOrNull((e) => e.name.contains(arg));
        if (target != null) {
          SiteController.to.setHomeSiteKey(target.key);
          _toast('首页源已切换为「${target.name}」');
        } else {
          _toast('未找到源: $arg');
        }
      }
    },
    'folder': (arg) async {
      // 当前列表（点播优先，回退首页推荐）找首个名称匹配的 folder
      // 条目并 push 目录页（folder 适配验收用，docs/t4/FOLDER-DESIGN.md §3.5）
      final pool = Get.isRegistered<VodController>()
          ? Get.find<VodController>().list.toList()
          : <T4Vod>[];
      final hit = pool
          .firstWhereOrNull((v) => v.isFolder && v.vodName.contains(arg!));
      if (hit == null) {
        _toast('当前列表无匹配 folder 条目: $arg');
      } else {
        final site = SiteController.to.current.value;
        if (site == null) {
          _toast('无当前源');
        } else {
          await Get.toNamed(
            Routes.folder,
            arguments: FolderArgs(
                site: site, folder: hit, depth: 1, path: [hit.vodName]),
            preventDuplicates: false,
          );
          _toast('已进入目录 ${hit.vodName}');
        }
      }
    },
    'kernel': (arg) async {
      // arg=exo/mpv 切内核（MPV 唯一实现为自研 MpvKernel）
      Pref.playerKernel = KernelId.parse(arg);
      Audit.log('pref.set', target: '播放内核', after: {'kernel': '$arg'});
      _toast('内核已设为 $arg（重进播放页生效）');
    },
    'hwrender': (arg) async {
      GStorage.setting.put('hwRender', arg == '1');
      Audit.log('pref.set', target: '硬件直渲', after: {'v': arg});
      _toast('hwRender=$arg（重进播放页生效）');
    },
    'tvkb': (arg) async {
      // TV 键盘语义调试开关（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md §5.2）：
      // tv34 等 isTv=false 环境强制「OK 跳键盘/抑制 IME」验收键盘链路
      Pref.debugTvKb = arg != '0';
      Audit.log('pref.set', target: 'TV键盘语义', after: {'v': arg});
      ThemeUtils.bumpRevision();
      _toast('tvkb=${arg != '0'}（重进搜索页生效）');
    },
    'theme': (arg) async {
      // color:<索引>：切主题色（外观页同款 customColor 写入 + applyThemeColor
      // + forceAppUpdate，tonal 面板四档主题跟随验收用）
      if (arg != null && arg.startsWith('color:')) {
        final ci = int.tryParse(arg.substring(6));
        if (ci == null || ci < 0 || ci >= colorThemeTypes.length) {
          _toast('theme color 索引无效（0-${colorThemeTypes.length - 1}）');
        } else {
          GStorage.setting.put('customColor', ci);
          AppColors.applyThemeColor(ci);
          ThemeUtils.bumpRevision();
          _toast('已切主题色 ${colorThemeTypes[ci].label}');
        }
        return;
      }
      // 切主题模式 light/system/dark（fork ThemeMode 序：system=0/light=1/dark=2，
      // 同外观设置页写入路径：写 Pref + forceAppUpdate；深色弹层验收用）
      final idx = switch (arg) {
        'light' => 1,
        'system' => 0,
        'dark' => 2,
        _ => null,
      };
      if (idx == null) {
        _toast('theme 需要 light|system|dark|color:<索引>');
      } else {
        GStorage.setting.put(SettingBoxKey.themeMode, idx);
        ThemeUtils.bumpRevision();
        _toast('已切主题 $arg');
      }
    },
    'live': (arg) async {
      // 配置并启用电视地址：对齐 设置→源管理 的 liveProfiles 数据形态。
      // 2026-10-16：支持可选第二段 `epg=<EPG地址>`（EPG 联调通道，如
      // `live http://x/tv.txt epg=http://y/epg.xml`）
      final parts = (arg ?? '').trim().split(RegExp(r'\s+'));
      final url = parts.isEmpty ? '' : parts.first.trim();
      var epg = '';
      for (final p in parts.skip(1)) {
        if (p.startsWith('epg=')) epg = p.substring(4).trim();
      }
      if (url.isEmpty) {
        _toast('live 需要地址参数（可选 epg=<EPG地址>）');
      } else {
        // 共享层 LiveProfiles 读写（2026-10-16 收敛：裸 key 写入违反 G4，
        // 且与设置页/电视弹窗三处各写一份必漂移）
        final list = LiveProfiles.list();
        final idx = list.indexWhere((p) => p.url == url);
        if (idx < 0) {
          list.add((name: '', url: url, ua: '', epg: epg));
        } else if (epg.isNotEmpty) {
          final old = list[idx];
          list[idx] = (name: old.name, url: url, ua: old.ua, epg: epg);
        }
        LiveProfiles.save(list); // 含 SiteBackup 快照
        LiveProfiles.activate(url);
        Audit.log('pref.set', target: '电视地址', after: {'len': '${url.length}'});
        if (Get.isRegistered<LiveController>()) {
          LiveController.to.invalidateSource();
        }
        _toast('电视地址已配置并启用 $url'
            '${epg.isEmpty ? '' : '（EPG=$epg）'}（电视页自动重载）');
      }
    },
    'channel': (arg) async {
      // 按名（包含匹配）或纯数字序号切台；需电视页已加载
      if (Get.isRegistered<LiveController>()) {
        final all = LiveController.to.flatChannels.toList();
        final target = int.tryParse(arg!) != null
            ? all.elementAtOrNull(int.parse(arg))
            : all.firstWhereOrNull((e) => e.name.contains(arg));
        if (target != null) {
          LiveController.to.switchChannel(target);
          _toast('已切台 ${target.name}');
        } else {
          _toast('未找到频道: $arg');
        }
      } else {
        _toast('电视页未加载，先 tab 2');
      }
    },
    'source': (arg) async {
      // 切换当前频道的源（纯数字序号，1 起）
      if (Get.isRegistered<LiveController>()) {
        final ch = LiveController.to.currentChannel.value;
        final idx = (int.tryParse(arg!) ?? 1) - 1;
        if (ch == null) {
          _toast('无当前频道');
        } else if (idx < 0 || idx >= ch.urls.length) {
          _toast('源序号越界（共 ${ch.urls.length} 源）');
        } else {
          ch.currentUrlIndex = idx;
          LiveController.to.play(ch);
          _toast('已切源${idx + 1}');
        }
      } else {
        _toast('电视页未加载，先 tab 2');
      }
    },
    'repeat': (arg) async {
      // 点播页循环模式：0停止 1顺序 2列表循环 3单集循环；无参=循环切换
      final c = _detail;
      if (c == null) {
        _toast('点播详情页未打开');
      } else {
        final idx = int.tryParse(arg ?? '');
        if (idx != null && idx >= 0 && idx < PlayRepeatMode.values.length) {
          c.repeatMode.value = PlayRepeatMode.values[idx];
        } else {
          c.cycleRepeatMode();
        }
        _toast('播放模式：${c.repeatMode.value.title}');
      }
    },
    'seekend': (arg) async {
      // seek 到片尾附近（触发跳片尾/播完事件，验证循环/连播）
      final p = _detail?.player;
      final dur = p?.duration.value ?? 0;
      if (p != null && dur > 10) {
        await p.seekTo(Duration(seconds: dur - 2));
        await p.play();
        _toast('已 seek 至片尾-2s 并恢复播放');
      } else {
        _toast('无可 seek 的播放器');
      }
    },
    'fs': (arg) async {
      // 点播播放器进全屏（MPV/Exo 走各自注入的真实全屏路由，旧内核回退基类）
      final p = _detail?.player;
      if (p?.onEnterFullScreenRequest != null) {
        p!.onEnterFullScreenRequest!.call();
      } else {
        await p?.triggerFullScreen(status: true);
      }
    },
    'binge': (arg) async {
      // 刷剧模式（docs/ui/BINGE-WATCH-DESIGN.md §3.1 入口 C）：与胶囊/
      // 面板条目同一收口 BingeMode.enter；形态不支持时回 unsupported 原因
      final c = _detail;
      if (c == null) {
        _toast('详情页未打开');
        return;
      }
      final reason = BingeMode.blockReason(c);
      if (reason != null) {
        _toast('binge unsupported: $reason');
        return;
      }
      await BingeMode.enter(c);
      _toast('binge: 已请求进入刷剧模式');
    },
    'parserui': (arg) async {
      // 打开解析器切换弹层（UI 验收通道，2026-10-20）：解析按钮只在 jx
      // 解析类源出现，样式验收不必凑一个解析源——直接唤起面板，后续
      // 面板内条目走 `parser.item.<i>` / `parser.manage` 语义 id 点击
      final c = _detail;
      if (c == null) {
        _toast('parserui 需先进入详情/播放页');
        return;
      }
      final ctx = Get.context;
      if (ctx == null) {
        _toast('parserui: 无 context');
        return;
      }
      unawaited(c.switchParserPrompt(ctx));
      _toast('已打开解析器面板');
    },
    'line': (arg) async {
      // 详情切线路（序号 0 起）
      final c = _detail;
      final idx = int.tryParse(arg ?? '-1') ?? -1;
      if (c == null || idx < 0 || idx >= c.lines.length) {
        _toast('线路序号无效（详情页未打开或越界）');
      } else {
        c.playEpisode(idx, 0);
        _toast('已切线路 ${c.lines[idx].name}');
      }
    },
    'quality': (arg) async {
      // 切画质（序号 0 起）
      final c = _detail;
      final idx = int.tryParse(arg ?? '-1') ?? -1;
      if (c == null) {
        _toast('详情页未打开');
      } else {
        final qs = c.currentPlayResult.value?.qualities ?? const [];
        if (idx < 0 || idx >= qs.length) {
          _toast('画质序号越界（共 ${qs.length} 档）');
        } else {
          await c.switchQuality(idx);
          _toast('已切画质 ${qs[idx].name}');
        }
      }
    },
    'ep': (arg) async {
      // 跳第 n 集（序号 0 起，按播放序列）
      final c = _detail;
      final idx = int.tryParse(arg ?? '-1') ?? -1;
      if (c == null || c.lines.isEmpty) {
        _toast('详情页未打开');
      } else {
        final seq = c.playSequence();
        if (idx < 0 || idx >= seq.length) {
          _toast('集序号越界（共 ${seq.length} 集）');
        } else {
          c.playEpisode(c.lineIndex.value, seq[idx]);
          _toast('已跳第${idx + 1}个（集序号 ${seq[idx]}）');
        }
      }
    },
    'lastep': (arg) async {
      // 跳当前线路最后一集（续播下一部验证入口：播完即触发整部播完结点）
      final c = _detail;
      if (c == null || c.lines.isEmpty) {
        _toast('详情页未打开');
      } else {
        final seq = c.playSequence();
        if (seq.isEmpty) {
          _toast('当前线路无集数');
        } else {
          c.playEpisode(c.lineIndex.value, seq.last);
          _toast('已跳最后一集（共 ${seq.length} 集）');
        }
      }
    },
    'speed': (arg) async {
      // 倍速（如 2.0）
      final v = double.tryParse(arg ?? '');
      final p = _detail?.player;
      if (v == null || p == null) {
        _toast('speed 需要数字且播放页已打开');
      } else {
        await p.setPlaybackSpeed(v);
        _toast('倍速 $v');
      }
    },
    'danmu': (arg) async {
      // 弹幕开关（统一收口：切 Rx + 回写 Pref）——旧实现只 toggle Rx 不
      // 落盘，切内核/重进后弹幕状态弹回 Pref 旧值（跨内核同步缺口，
      // 2026-10-17 顺扫修；与控制栏顶栏按钮 toggleDanmakuOf 同源）
      final p = _detail?.player;
      if (p == null) {
        _toast('播放页未打开');
      } else {
        toggleDanmakuOf(p);
        _toast('弹幕 ${p.enableShowDanmaku.value ? '开' : '关'}');
      }
    },
    'fixad': (arg) async {
      // m3u8 智能去广告开关（FIXAD-M3U8-DESIGN）：arg on/off/空=toggle；
      // 详情页在播 m3u8 时经 setM3u8FixAd 保进度重载
      final c = _detail;
      final on = switch (arg) {
        'on' => true,
        'off' => false,
        _ => !Pref.m3u8FixAd,
      };
      if (c == null) {
        GStorage.setting.put(SettingBoxKey.m3u8FixAd, on);
        _toast('智能去广告 ${on ? '开' : '关'}（播放页未打开，仅写状态）');
      } else {
        await c.setM3u8FixAd(on);
        _toast('智能去广告 ${on ? '开' : '关'}');
      }
    },
    'controls': (arg) async {
      // 唤起播放器控制栏（2026-09-12 机制验证入口）：控制栏隐藏时其
      // UiActions id 未注册（tap player.* 不可达），改由内核直接驱动——
      // 双内核通用；busy（嗅探/解析中）覆盖层下同样生效
      final p = _detail?.player;
      if (p == null) {
        _toast('播放页未打开');
      } else {
        p.controls = true;
        _toast('controls shown');
      }
    },
    'pip': (arg) async {
      final c = _detail;
      if (c == null) {
        _toast('详情页未打开');
      } else {
        await c.enterPip();
      }
    },
    'fav': (arg) async {
      final c = _detail;
      if (c == null) {
        _toast('详情页未打开');
      } else {
        c.toggleFavorite();
        _toast(c.isFavorite.value ? '已收藏' : '已取消收藏');
      }
    },
    'parseseed': (arg) async {
      // TV 验收种子：新设备「我的解析器」为空，灌 3 条示例供遥控遍历/
      // 菜单排序验收（幂等：同名跳过，已有 ≥3 个时提示跳过）
      final mgr = ParseManager.to;
      if (mgr.parsers.length >= 3) {
        _toast('已有 ${mgr.parsers.length} 个解析器，跳过种子');
        return;
      }
      const seeds = [
        ('JSON演示A', 'https://jx.a.example.com/?url=', 1),
        ('JSON演示B', 'https://jx.b.example.com/?url=', 1),
        ('嗅探演示C', 'https://jx.c.example.com/?url=', 0),
      ];
      for (final (name, url, type) in seeds) {
        if (mgr.parsers.any((p) => p.name == name)) continue;
        mgr.add(T4Parser(
          id: T4Parser.genId(),
          name: name,
          url: url,
          type: type,
        ));
      }
      _toast('已灌入解析器种子，共 ${mgr.parsers.length} 个');
    },
    'nav': (arg) async {
      // 路由跳转：settings/favorite/history 等安全可达页（B2 全量补齐，
      // AI/MCP 打开页面 = UiActions 控件面随注册可达）；
      // settings 支持带初始 tab 下标（settings / settings:2=外观）
      final arg0 = arg ?? '';
      if (arg0 == 'settings' || arg0.startsWith('settings:')) {
        final idx = int.tryParse(arg0.split(':').length > 1 ? arg0.split(':')[1] : '') ?? 0;
        Get.toNamed(Routes.settings, arguments: idx);
      } else if (arg0 == 'lab') {
        // 实验室已可作常驻 tab（2026-10-20）：开启时切 tab，避免与 tab 内
        // 实例形成两份 LabPage（关闭时回落到路由页）
        final shell = Get.find<ShellController>();
        if (shell.showLabTab.value) {
          shell.switchTab(shell.labTabIndex);
          _toast('已切到实验室 tab');
        } else {
          Get.toNamed(Routes.lab);
          _toast('已打开 lab（实验室常驻未开启，走路由页）');
        }
      } else {
        // 行动页（/action*，参数复杂）与 disclaimer 刻意不进表
        const table = <String, String>{
          'favorite': Routes.favorite,
          'history': Routes.history,
          'plugins': Routes.plugins,
          'pysources': Routes.pySources,
          'customtabs': Routes.customTabs,
          'backup-center': Routes.backupCenter,
          'source-check': Routes.sourceCheck,
          'site-trash': Routes.siteTrash,
          'workspace': Routes.workspace,
          'sandbox': Routes.sandbox,
          'shell-t4': Routes.shellT4,
          'folder': Routes.folder,
          'child-lock': Routes.childLock,
          'push': Routes.push,
        };
        final route = table[arg0];
        if (route != null) {
          // 勿 await：get fork 的 toNamed Future 在路由 pop 时才完成——
          // await 会把 AutomationCore 串行链挂到页面退出（真机实锤：nav
          // backup-center 后 30s MCP 超时、后续 app_action 全排队）
          Get.toNamed(route);
          _toast('已打开 $arg0');
        } else {
          _toast('nav 支持: ${table.keys.join('/')}/settings[:0-4]');
        }
      }
    },
    'tap': (arg) async {
      // 按语义 id 点击自绘控件（UiActions 注册表）
      final err = UiActions.invoke(arg ?? '');
      _toast(err ?? '已触发 $arg');
    },
    'marketadd': (arg) async {
      // 市场自测直驱：arg=索引 URL/本地路径 → addSource（含拉取验证与
      // 失败回滚），UI 弹层留给人工验收
      if (arg == null || arg.isEmpty) {
        _toast('marketadd 需要 arg=索引地址');
      } else {
        await MarketManager.ensureLoaded();
        final err = await MarketManager.addSource(arg);
        _toast(err ?? '已添加市场 $arg');
      }
    },
    'marketrefresh': (arg) async {
      // 市场自测直驱：重拉全部启用市场 + 本地探测
      await MarketManager.ensureLoaded();
      final fails = await MarketManager.refreshAll();
      await MarketManager.probeLocal();
      _toast(fails == 0 ? '市场已刷新' : '$fails 个市场拉取失败');
    },
    'marketdel': (arg) async {
      // 市场自测直驱：arg=来源 url 子串匹配删除
      await MarketManager.ensureLoaded();
      final s = MarketManager.sources
          .firstWhereOrNull((x) => x.url.contains(arg ?? '§'));
      if (s == null) {
        _toast('未找到匹配市场');
      } else {
        MarketManager.removeSource(s.id);
        _toast('已删除 ${s.url}');
      }
    },
    'mktinstall': (arg) async {
      // 市场自测直驱：arg=条目 id → 装最高版本条目（下载/md5/类型分发
      // 全走 MarketManager.install 官方链），UI 弹层留给人工验收
      await MarketManager.ensureLoaded();
      final m = MarketManager.merged().firstWhereOrNull((x) => x.id == arg);
      if (m == null) {
        _toast('未找到市场条目: $arg（先 marketrefresh）');
      } else {
        try {
          await MarketManager.install(m.best);
          await MarketManager.probeLocal();
          _toast('已安装 ${m.name} v${m.version}');
        } catch (e) {
          _toast('安装失败 $arg: $e');
        }
      }
    },
    'svc': (arg) async {
      // 服务自测直驱：arg="start|stop|restart <服务 id>" 或
      // "autostart <服务 id> on|off"（开合冷启动自动拉起）
      final sp = (arg ?? '').trim().split(RegExp(r'\s+'));
      final sid = sp.length > 1 ? sp[1] : '';
      try {
        switch (sp.first) {
          case 'start':
            await ServiceManager.start(sid, userInitiated: true);
            _toast('服务 $sid 已启动');
          case 'stop':
            await ServiceManager.stop(sid);
            _toast('服务 $sid 已停止');
          case 'restart':
            await ServiceManager.restart(sid);
            _toast('服务 $sid 已重启');
          case 'autostart':
            final c = ServiceManager.byId(sid);
            if (c == null) {
              _toast('服务不存在: $sid');
            } else {
              final v = sp.length > 2 && sp[2] == 'on';
              ServiceManager.update(ServiceConfig(
                id: c.id,
                name: c.name,
                executable: c.executable,
                params: c.params,
                workDir: c.workDir,
                env: c.env,
                pidFile: c.pidFile,
                autoStart: v,
                keepAlive: c.keepAlive,
                healthType: c.healthType,
                healthPath: c.healthPath,
                healthPort: c.healthPort,
                portField: c.portField,
                desc: c.desc,
              ));
              _toast('服务 $sid 自启动 ${v ? '已开' : '已关'}');
            }
          default:
            _toast('用法: svc --es arg "start|stop|restart|autostart <服务id> [on|off]"');
        }
      } catch (e) {
        _toast('svc $sid 失败: $e');
      }
    },
    'danmaku_base': (arg) async {
      // 弹幕接口注入（匹配联调）：arg=base URL；空串重置官方端点
      Pref.danmakuApiBase = (arg == null || arg.trim().isEmpty)
          ? 'https://api.dandanplay.net'
          : arg.trim();
      _toast('弹幕接口已设为 ${Pref.danmakuApiBase}');
    },
    'qjsipc': (arg) async {
      // QJS 进程隔离灰度开关（Phase B 联调）：arg on/off/空=查询
      final v = (arg ?? '').trim();
      if (v == 'on' || v == 'true') {
        Pref.setQjsIpcEnabled(true);
        _toast('QJS 进程隔离已开启（下次调用走 :qjs 进程）');
      } else if (v == 'off' || v == 'false') {
        Pref.setQjsIpcEnabled(false);
        _toast('QJS 进程隔离已关闭（回落进程内执行）');
      } else {
        _toast('qjsipc=${Pref.qjsIpcEnabled ? 'on' : 'off'}'
            '（arg on/off 切换）');
      }
    },
    'childlock': (arg) async {
      // 童锁开关（自动化免手动拼图）：arg on/off，空=关闭。
      // 仅影响 Pref，不绕过启动验证本身
      final v = (arg ?? 'off').trim() != 'off';
      Pref.childLockEnabled = v;
      _toast('童锁 ${v ? '已开启' : '已关闭'}');
    },
    'qjs': (arg) async {
      // :qjs 引擎进程隔离验证（docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md §六）。
      // arg 支持：start（bind+引导）/ ping（进程信息）/ crash（故意崩引擎进程，
      // 验证主进程存活+死亡感知）/ stat（pid + 死亡计数）
      switch ((arg ?? 'stat').trim()) {
        case 'start':
          final ok = await QjsEngineIpc.ensureStarted(configJson: '{}');
          final cd = QjsEngineIpc.cooldownRemaining;
          _toast(ok
              ? '引擎进程已启动 pid=${QjsEngineIpc.pid.value}'
              : '引擎进程启动失败${cd != null ? '（崩溃冷却中，剩 ${cd.inSeconds}s）' : ''}');
        case 'ping':
          final r = await QjsEngineIpc.ping();
          _toast('ping: $r');
        case 'crash':
          await QjsEngineIpc.crashForTest();
          _toast('已请求引擎进程自杀（观察主进程存活）');
        default:
          _toast('qjs: pid=${QjsEngineIpc.pid.value} '
              'deaths=${QjsEngineIpc.deathCount.value}');
      }
    },
    'agent_open': (arg) async {
      // AI 助手冒烟入口（AGENT-TAB-DESIGN §四.1 路由退役）：切壳内
      // AI tab（未开启时自动开启并提示）；arg 已无语义（原 hash 路由）。
      // 有全屏路由盖着（设置/插件页等）先关掉——否则 tab 静默切换
      // 被盖住，后续截图验证全拍在旧页面上
      if (Get.isRegistered<ShellController>()) {
        final nav = Navigator.of(Get.context!, rootNavigator: true);
        if (nav.canPop()) nav.pop();
        ShellController.to.openAgentTab();
        _toast('已打开 AI 助手 tab');
      } else {
        _toast('壳未就绪，稍后重试');
      }
    },
    'agent_send': (arg) async {
      // 向 NextChat 输入框注入文本并派发 Enter（arg=文本；经 _agentWebView
      // 静态句柄，页面未开时提示）
      if (arg == null || arg.isEmpty) {
        _toast('用法：agent_send --es arg <文本>');
      } else {
        _agentSendText(arg);
      }
    },
    'agent_eval': (arg) async {
      // AI 页 WebView 注入任意 JS（arg=表达式；结果进 LogBus——荣耀等
      // logcat 被封真机靠 logpull 取，WebView 内部状态排障唯一通道）
      if (arg == null || arg.isEmpty) {
        _toast('用法：agent_eval --es arg <js 表达式>');
      } else {
        _agentEval(arg);
      }
    },
    'agent_interrupt': (arg) async {
      // 打断当前 Agent 循环（等同 AppBar 停止按钮）
      AgentRuntime.current?.interrupt();
      _toast(AgentRuntime.current != null ? '已打断' : '当前无活跃 Agent 循环');
    },
    'agent_cfg': (arg) async {
      // AI 助手 LLM 配置注入（json：baseUrl/apiKey/model）——mock 联调用
      final cfg = JsonUtils.parseMap(arg ?? '');
      if (cfg == null) {
        _toast('用法：agent_cfg --es arg {"baseUrl":"..","apiKey":"..","model":".."}');
      } else {
        if (cfg['baseUrl'] != null) Pref.agentBaseUrl = cfg['baseUrl'].toString();
        if (cfg['apiKey'] != null) Pref.agentApiKey = cfg['apiKey'].toString();
        if (cfg['model'] != null) Pref.agentModel = cfg['model'].toString();
        _toast('agent 配置已注入（${cfg['model'] ?? 'model 不变'}）');
      }
    },
    'list': (arg) async {
      // logcat 列出当前全部可点 id
      UiActions.dumpToLog();
      _toast('可点控件见 logcat（共 ${UiActions.ids.length} 个）');
    },
    'vodopen': (arg) async {
      // 排查通道：直入任意源任意 vodId 的详情——与收藏/历史入口完全
      // 同构（byKey + DetailArgs），无 UI 依赖。arg = siteKey,vodId（逗号
      // 分隔：竖线会被设备端 shell 当管道吃掉）
      final parts = (arg ?? '').split(',');
      if (parts.length != 2 || parts[0].isEmpty || parts[1].isEmpty) {
        _toast('用法：vodopen --es arg <siteKey>,<vodId>');
        return;
      }
      final site = SiteController.to.byKey(parts[0]);
      if (site == null) {
        _toast('源不存在：${parts[0]}');
        return;
      }
      Get.toNamed(
        Routes.detail,
        arguments: DetailArgs(
          siteKey: site.key,
          vod: T4Vod(vodId: parts[1], vodName: '(vodopen 排查)'),
        ),
      );
    },
    'sourcecheck': (arg) async {
      // 一键全量源检测（复现「检测中/检测完闪退」，2026-10-15）：与检测页
      // 等价走 SiteChecker.run（分桶并发，引擎源经 :qjs 进程执行）。
      // arg = HTTP 桶并发（缺省 16）；进度每 20 条打 [DSDEBUG]
      // 执行层散射守卫（2026-10-20）：automation 通道绕不过 UI 门，
      // 执行层散射守卫（open 版改为 mediaVisible 恒放行）
      if (!ProCatalog.mediaVisible) {
        _toast('源检测不可用');
        return;
      }
      final n = (int.tryParse(arg ?? '') ?? 16).clamp(1, 32);
      final sites = SiteController.to.sites
          .where((s) => scopeMatches(s, SiteCheckScope.all))
          .toList();
      if (sites.isEmpty) {
        _toast('无源可检测');
        return;
      }
      debugPrint('[DSDEBUG] sourcecheck: start count=${sites.length} 并发=$n');
      final r = await SiteChecker.run(
        sites: sites,
        options: SiteCheckOptions(
          scope: SiteCheckScope.all,
          mode: SiteCheckMode.full,
          concurrency: n,
        ),
        onProgress: (d, t) {
          if (d % 20 == 0 || d == t) debugPrint('[DSDEBUG] sourcecheck: $d/$t');
        },
      );
      debugPrint('[DSDEBUG] sourcecheck: done ${r?.length ?? -1} 条');
    },
    'qjsstress': (arg) async {
      // qjs 引擎并发压测（2026-10-14 多实例并存放开后的崩溃极限测量）：
      // arg = 「并发[:源 key 片段]」（并发缺省 4，1-32；片段=只跑 key 含
      // 该片段的源，崩溃源二分定位用，如 qjsstress --es arg 8:drpy2_）。
      // 全部 qjs 源（isQjs）按 cursor 滑动窗口并发 homeContent，每源完成/
      // 失败打 [DSDEBUG]，结束汇总——进程存活 = 该并发档通过；SIGABRT/
      // 闪退 = 找到崩溃极限
      final parts = (arg ?? '').split(':');
      final n = (int.tryParse(parts[0]) ?? 4).clamp(1, 32);
      final filter = parts.length > 1 ? parts.sublist(1).join(':') : '';
      var sites = SiteController.to.activeSites.where((s) => s.isQjs).toList();
      if (filter.isNotEmpty) {
        sites = sites.where((s) => s.key.contains(filter)).toList();
      }
      if (sites.isEmpty) {
        _toast(filter.isEmpty ? '无 qjs 源' : '无匹配源：$filter');
        return;
      }
      debugPrint(
          '[DSDEBUG] qjsstress: start 并发=$n 源数=${sites.length}${filter.isEmpty ? '' : ' filter=$filter'}');
      final sw = Stopwatch()..start();
      var ok = 0;
      var fail = 0;
      var cursor = 0;
      Future<void> worker() async {
        while (cursor < sites.length) {
          final s = sites[cursor++];
          try {
            final r = await QjsRunnerPool.instance.homeContent(s, true);
            ok++;
            debugPrint('[DSDEBUG] qjsstress ok: ${s.key} len=${r.length}');
          } catch (e) {
            fail++;
            debugPrint('[DSDEBUG] qjsstress err: ${s.key} $e');
          }
        }
      }

      await Future.wait([
        for (var i = 0; i < n.clamp(1, sites.length); i++) worker(),
      ]);
      debugPrint('[DSDEBUG] qjsstress: done 并发=$n ok=$ok fail=$fail '
          '耗时=${sw.elapsedMilliseconds}ms（进程存活=该档通过）');
    },
    'play': (arg) async {
      // arg = 列表序号（0 起），缺省 0。走 openVod 统一入口（action/folder
      // 三态分发）并透传当前分类 tid——与分类页真实点击等价（mergeList
      // 源合并上下文；推荐模式 tid 空 → 自然走无 tid 退化路径）
      final idx = int.tryParse(arg ?? '') ?? 0;
      final vod = VodController.to.list.elementAtOrNull(idx);
      final site = SiteController.to.current.value;
      if (vod == null || site == null) {
        _toast('点播列表为空或序号越界（$idx），先 tab 1 并等数据');
      } else {
        // 与分类页真实点击等价：注册来源列表（续播下一部依赖）
        DetailSourceQueue.register(VodController.to.list);
        unawaited(openVod(
          Get.context!,
          site,
          vod,
          categoryTid: VodController.to.currentTid.value,
          categoryName: VodController.to.tabIndex.value == 0
              ? '推荐'
              : VodController.to.classes[VodController.to.tabIndex.value - 1].name,
          onAction: (_) {},
        ));
      }
    },
    'subload': (arg) async {
      // 字幕路径直通装载（TV 盒子无 DocumentsUI，SAF 通道不可达——
      // 当贝实锤；arg = 设备本地路径 /sdcard/...）
      if (arg == null || arg.isEmpty) {
        _toast('subload 需要 arg=字幕文件路径');
        return;
      }
      if (!Get.isRegistered<DetailController>()) {
        _toast('subload 需要在详情播放页调用');
        return;
      }
      await Get.find<DetailController>().loadSubtitleFromPath(arg);
      _toast('subload $arg');
    },
    'sandbox': (arg) async {
      // 实验室 Linux 沙盒命令直通（arg = shell 命令串；自动化与 TV 补齐
      // 通道——TV 无键盘输入场景）。输出逐行打 logcat [DSDEBUG]
      if (arg == null || arg.isEmpty) {
        _toast('sandbox 需要 arg=命令');
        return;
      }
      debugPrint('[DSDEBUG] [sandbox] \$ $arg');
      final code = await SandboxService.runCommand(
        arg,
        onLine: (line, isErr) =>
            debugPrint('[DSDEBUG] ${isErr ? '[E] ' : ''}$line'),
      );
      debugPrint('[DSDEBUG] [sandbox] exit=$code');
    },
    'category': (arg) async {
      // arg = 分类 chips 序号（0=推荐，i>0 = classes[i-1]）；切完自动拉数据
      final catIdx = int.tryParse(arg ?? '') ?? 0;
      unawaited(VodController.to.switchTab(catIdx));
      _toast('切分类 tab=$catIdx');
    },
    'srcaction': (arg) async {
      // 源内 action 通道直驱（探针源/action 条目调试，2026-09-28）：对
      // 当前源调 T4Client.action(arg)，返回与 dispatch 类型全打 logcat
      final sa = arg ?? '';
      final ssite = SiteController.to.current.value;
      if (ssite == null || sa.isEmpty) {
        _toast('srcaction 需 arg=动作名 且已切源');
        return;
      }
      try {
        final res = await T4Client(ssite).action(action: sa);
        debugPrint('[DSDEBUG] srcaction ${ssite.key} $sa raw=${res.toString()}');
        final result = dispatchActionResult(res);
        debugPrint('[DSDEBUG] srcaction $sa dispatch=${result.runtimeType}');
        if (result is ToastResult) _toast(result.text);
      } catch (e) {
        debugPrint('[DSDEBUG] srcaction $sa error=$e');
        _toast('srcaction 失败: $e');
      }
    },
    'actiontest': (arg) async {
      // 诊断 push 推送链路：模拟设置中心「推送视频播放」input 提交 →
      // 源返回 → dispatchActionResult → __detail__ 跳转，逐步 logcat。
      // arg = 推送内容（直链/网盘/cctv:// 等，与 selectData 同形态）
      final url = arg ?? '';
      final site = SiteController.to.current.value;
      if (site == null || url.isEmpty) {
        _toast('actiontest 需 arg=推送内容 且已切源');
        return;
      }
      debugPrint('[DSDEBUG] actiontest site=${site.key} url=$url');
      try {
        final res = await T4Client(site).action(
            action: '推送视频播放',
            value: jsonEncode({'push': url}));
        debugPrint('[DSDEBUG] actiontest raw=${res.toString()}');
        final result = dispatchActionResult(res);
        debugPrint('[DSDEBUG] actiontest dispatch=${result.runtimeType}');
        if (result is SpecialResult && result.actionId == '__detail__') {
          final skey = result.data['skey']?.toString() ?? '';
          final ids = result.data['ids']?.toString() ??
              result.data['id']?.toString() ??
              '';
          final target = skey.isEmpty || skey == site.key
              ? site
              : SiteController.to.byKey(skey);
          debugPrint('[DSDEBUG] actiontest __detail__ skey=$skey '
              'target=${target?.key ?? 'NULL(回落当前源)'} ids=$ids');
          // 与真实 UI 路径同源：直接走 executeSpecialAction（含
          // detail→detail offNamed 替换逻辑），勿再手写跳转
          await executeSpecialAction(site, result.actionId, result.data);
          debugPrint('[DSDEBUG] actiontest navigated');
        }
      } catch (e) {
        debugPrint('[DSDEBUG] actiontest ERROR $e');
      }
    },
    'perf': (arg) async {
      // 帧时间埋点（docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T18，debug-only，
      // release 零开销）：perf start 开采样，滚动采集后 perf stop 输出
      // build/raster/total 的 p50/p95 到 logcat [DSDEBUG]（供 E1/E2/E3
      // 对照实验与 A 系列验收采集）
      if (arg == 'start') {
        _perfStart();
      } else if (arg == 'stop') {
        _perfStop();
      } else {
        _toast('perf 需 arg=start|stop');
      }
    },
    'homesource': (arg) async {
      // 首页内容源模式（2026-10-20）：arg = follow / custom / status。
      // 与设置-源管理「首页源」的单选同一写入口。
      final effective =
          ProCatalog.homeSourceModeEffective(Pref.homeSourceMode);
      final a = (arg ?? '').trim();
      if (a.isEmpty || a == 'status') {
        // 日志只打状态值，**不打授权判据符号**（2026-10-20 用 MT MCP 实测：
        // `mediaVisible=` 字样会留在 libapp.so 的 .rodata 里，给逆向者一个
        // 可搜的符号锚点）
        debugPrint('[DSDEBUG] homesource: effective=$effective '
            'stored=${Pref.homeSourceMode}');
        _toast('首页源：$effective');
        return;
      }
      if (!ProCatalog.homeSourceModes.contains(a)) {
        _toast('首页源模式「$a」当前不可用（未授权的规则模式已隐藏）');
        return;
      }
      ProCatalog.setHomeSourceMode(a);
      debugPrint('[DSDEBUG] homesource: set=$a');
      _toast('首页源已切换为 $a');
    },
    'factoryreset': (arg) async {
      // 恢复出厂（自动化/售后通道，2026-10-20）：与关于页确认框**同一实现**
      //（AboutTab.applyFactoryReset），语义 = UI 全重置 + 用户配置保留。
      // 破坏性操作：必须显式 arg=yes 才执行，裸调用只回报范围说明。
      final a = (arg ?? '').trim();
      if (a != 'yes') {
        _toast('factoryreset 需 arg=yes 确认；将重置 UI 偏好、保留接口/插件/授权/收藏历史');
        return;
      }
      await applyFactoryReset();
      debugPrint('[DSDEBUG] factoryreset: done');
      _toast('已恢复出厂（用户配置已保留）');
    },
    'license': (arg) async {
      // Pro 授权运维通道（open 版：授权逻辑已移除，进出口为展示性占位）。
      // 兼容旧脚本：device/status 均回报 open 占位；off/key/lease/renew
      // 无实际动作，仅提示 open 版不涉及授权。
      final a = arg ?? '';
      if (a == 'device') {
        debugPrint('[DSDEBUG] license: device=open ready=true');
        _toast('设备码：open');
        return;
      }
      if (a.isEmpty || a == 'status') {
        debugPrint('[DSDEBUG] license: status=open');
        _toast('授权状态：open');
        return;
      }
      if (a == 'off') {
        debugPrint('[DSDEBUG] license: open 版无需退出授权');
        _toast('open 版无需退出授权');
        return;
      }
      if (a == 'lease') {
        debugPrint('[DSDEBUG] license: lease=open');
        _toast('租约状态：open');
        return;
      }
      if (a == 'renew') {
        debugPrint('[DSDEBUG] license: renew → open');
        _toast('已续期（open 版恒有效）：open');
        return;
      }
      if (a.startsWith('key:')) {
        debugPrint('[DSDEBUG] license: open 版无需激活码');
        _toast('open 版无需激活码，功能已全部放开');
        return;
      }
      _toast('license 需 arg=status|key:<激活码>|lease|renew（open 版均为占位）');
    },
    'logpull': (arg) async {
      // 日志免交互落盘（AI/自动化排查用）：写 sdcard 固定目录并回报路径，
      // 配合 `adb pull` 一条命令取回。荣耀等 ROM 屏蔽 logcat 时唯一通道。
      final path = await LogExporter.saveToSdcard();
      _toast(path == null
          ? '日志落盘失败（检查存储权限）'
          : '日志已落盘：$path');
    },
    'log': (arg) async {
      // 悬浮日志驱动（docs/infra/LOGGER-DESIGN.md §3.6）：
      // on/off 开关 | export 快照落 logcat | dump 统计 | stress 压测灌入
      switch (arg) {
        case 'on':
          LogSettings.setEnabled(true);
          _toast('悬浮日志已开启');
        case 'off':
          LogSettings.setEnabled(false);
          _toast('悬浮日志已关闭');
        case 'export':
          final content = LogExporter.buildContent();
          for (final line in content.split('\n')) {
            debugPrint('[LOGEXPORT] $line');
          }
          _toast('日志快照已输出到 logcat（${content.length} 字符）');
        case 'dump':
          final bus = LogBus.instance;
          debugPrint('[DSDEBUG] logbus: total=${bus.totalCount} '
              'capacity=${bus.capacity} dropped=${bus.dropped} '
              'unreadWE=${bus.unreadWE} paused=${bus.collectPaused} '
              'enabled=${LogSettings.enabled.value} '
              'floor=${Pref.logLevel}');
        case 'stress':
          // 压测：500 条/秒 × 10 秒等效（合批/环形淘汰验收数据源）
          unawaited(() async {
            for (var i = 0; i < 5000; i++) {
              LogBus.instance.log(LogLevel.info, 'stress',
                  '压测日志 #$i —— ${DateTime.now().millisecondsSinceEpoch}');
              if (i % 500 == 499) {
                await Future<void>.delayed(const Duration(seconds: 1));
              }
            }
          }());
          _toast('压测灌入开始：5000 条');
        default:
          _toast('log 需要 arg=on|off|export|dump|stress');
      }
    },
    'lock': (arg) async {
      // 童锁旁路（自动化验收用，与 DS_SELFTEST 旁路同语义）：arg=off 关锁
      // 即进 shell；arg=on 恢复开锁
      final lockOff = arg == 'off';
      GStorage.setting.put(SettingBoxKey.childLockEnabled, !lockOff);
      _toast(lockOff ? '童锁已旁路（重启后生效于冷启动）' : '童锁已恢复');
      if (lockOff && Get.currentRoute == Routes.childLock) {
        Get.offNamed(Routes.shell);
      }
    },
    'back': (arg) async {
      Get.back();
    },
    'saf': (arg) async {
      // 选目录链调试（真机验证 PathPicker.pickDirectory/持久化授权）：
      // 无需幽灵态即可触发 picker，授权结果 toast + 状态回显
      unawaited(() async {
        final before = await StoragePermission.has();
        final uri = await PathPicker.pickDirectory();
        final after = await StoragePermission.has();
        debugPrint('[DSDEBUG] saf: uri=$uri before=$before after=$after');
        _toast(uri == null ? 'SAF 授权取消（before=$before）'
            : 'SAF 已授权（after=$after）');
      }());
    },
    'safdoc': (arg) async {
      // 选文件链调试（真机验证 PathPicker.pickFile 回传，与添加接口
      // 「从 sdcard 选本地配置」同通道）：结果回显 toast + 日志
      unawaited(() async {
        final uri = await PathPicker.pickFile();
        debugPrint('[DSDEBUG] safdoc: uri=$uri');
        _toast(uri == null ? 'SAF 选文件取消' : '已选: $uri');
      }());
    },
    'reload': (arg) async {
      VodController.to.reload();
      // 首页一并补拉（tv34 reverse 断链实锤：首页自愈耗尽后空态，
      // 只 reload 点播救不了首页）
      if (Get.isRegistered<HomeController>()) {
        unawaited(Get.find<HomeController>().reload());
      }
    },
    'exit': (arg) async {
      _toast('exit');
      // binary 插件 + 用户服务全停（含 keepAlive）后再 pop——无前台服务就
      // 没有常驻资格，孤儿进程用户不可见不可管（2026-09-17 用户拍板）；
      // pop 实为 moveTaskToBack，stopAll 若 unawaited 会被引擎销毁打断
      //（收养服务漏杀实锤）；autoStart 随下次启动拉回
      await BinaryPluginManager.stopAll();
      await ServiceManager.stopAll();
      await PyWorkerClient.shutdown(); // PC py worker 常驻进程清算（§5.2）
      await SystemNavigator.pop();
    },
    'install': (arg) async {
      // 插件包导入自动化（arg=zip/apk 绝对路径；binary 导入链路验收用，
      // 免手动 FilePicker）：导入后失效 binary 扫描缓存
      try {
        final r = await PluginCenter.installFromFile(arg!);
        BinaryPluginManager.invalidateScan();
        _toast('已安装 ${r.installed} 个组件（版本 ${r.version}）');
      } catch (e) {
        _toast('安装失败：$e');
      }
    },
    'binplug': (arg) async {
      // binary 插件自动化（arg=status|start|stop|restart|kill9 [插件名]，
      // 缺省 status；不指定插件名取首个扫描到的插件——多插件共存时须按名，
      // 否则改 A 插件却启停了 B 插件（2026-10-16 filebrowser 验收实锤））：
      // 服务启停免 UI 导航，模拟器验收主力
      final list = await BinaryPluginManager.scan();
      if (list.isEmpty) {
        _toast('无 binary 插件（未导入）');
      } else {
        final sp = (arg ?? 'status').trim().split(RegExp(r'\s+'));
        final nameArg = sp.length > 1 ? sp[1] : null;
        final info = nameArg == null
            ? list.first
            : list.firstWhereOrNull((e) => e.name == nameArg);
        if (info == null) {
          _toast('未找到插件 $nameArg'
              '（已装: ${list.map((e) => e.name).join(', ')}）');
          return;
        }
        final op = sp.first.toLowerCase();
        try {
          switch (op) {
            case 'start':
              await BinaryPluginManager.start(info.name);
            case 'stop':
              await BinaryPluginManager.stop(info.name);
            case 'restart':
              await BinaryPluginManager.restart(info.name);
            case 'kill9':
              // 模拟外部强杀（SIGKILL）→ crashed 状态机验收
              if (!BinaryPluginManager.killHard(info.name)) {
                _toast('kill9 失败：服务未在运行');
              }
          }
        } catch (e) {
          _toast('binplug $op 失败：$e');
        }
        debugPrint('[DSDEBUG] binplug ${info.name}: '
            'status=${BinaryPluginManager.statusOf(info.name).name} '
            'pid=${BinaryPluginManager.pidOf(info.name)} '
            'port=${BinaryPluginManager.portOf(info.name)} '
            'exit=${BinaryPluginManager.exitNoteOf(info.name)} '
            'err=${BinaryPluginManager.lastErrorOf(info.name)}');
        _toast('binplug ${info.name}: '
            '${BinaryPluginManager.statusOf(info.name).name}');
      }
    },
    'services': (arg) async {
      // 用户服务自动化（docs/plugin/SERVICES-DESIGN.md §八）：arg=list|
      // stopall|start:<名>|stop:<名>|status:<名>；也是常驻通知「全部停止」
      // action 的落地通道（ServiceHostService 原生杀完补发此广播同步 UI）
      unawaited(() async {
        await ServiceManager.ensureLoaded();
        final op = (arg ?? 'list').trim();
        if (op == 'list') {
          final rows = [
            for (final c in ServiceManager.all)
              {
                'name': c.name,
                'id': c.id,
                'status': ServiceManager.statusOf(c.id).name,
                'pid': ServiceManager.pidOf(c.id),
                // 运行端口仅在 start 后存在；未运行时回落配置端口
                'port': ServiceManager.portOf(c.id) ?? c.resolvePort(),
                'autoStart': c.autoStart,
                'keepAlive': c.keepAlive,
              }
          ];
          for (final c in ServiceManager.all) {
            debugPrint('[DSDEBUG] service ${c.name}: '
                'status=${ServiceManager.statusOf(c.id).name} '
                'pid=${ServiceManager.pidOf(c.id)} '
                'port=${ServiceManager.portOf(c.id)} '
                'auto=${c.autoStart} keep=${c.keepAlive}');
          }
          // B4/M4：结构化回执（logcat 输出保留）
          lastData = {'count': rows.length, 'services': rows};
          _toast('services: ${ServiceManager.all.length} 个');
          return;
        }
        if (op == 'stopall') {
          await ServiceManager.stopAll();
          _toast('services: 全部停止');
          return;
        }
        if (op.startsWith('del:')) {
          // del:<服务名>（先停后删，测试数据清理用）
          final c = ServiceManager.byName(op.substring(4).trim());
          if (c == null) {
            _toast('services: 未找到「${op.substring(4).trim()}」');
            return;
          }
          try {
            await ServiceManager.stop(c.id);
          } catch (_) {}
          await ServiceManager.remove(c.id);
          _toast('services: 已删除 ${c.name}');
          return;
        }
        if (op.startsWith('demo:')) {
          // demo:<node|php>[:<端口>]（一键创建演示服务，SERVICE-DEMO-DESIGN
          // 验收自动化通道；探针资产落盘 + 建服务，绕过弹层）
          final parts = op.split(':');
          final dRt = parts[1].trim();
          if (dRt == 'python') {
            // PyT4 预设（musl python 运行时，真机验收通道）：已存在跳过
            try {
              final cfg = ServiceDemo.pyT4Preset(
                port: int.tryParse(parts.elementAtOrNull(2)?.trim() ?? '') ??
                    5758,
              );
              if (ServiceManager.byName(cfg.name) == null) {
                ServiceManager.add(cfg);
              }
              await ServiceManager.start(
                  ServiceManager.byName(cfg.name)!.id, userInitiated: true);
              _toast('PyT4-demo 已启动');
            } catch (e) {
              _toast('PyT4 demo 失败：$e');
            }
            return;
          }
          if (dRt != 'node' && dRt != 'php') {
            _toast('demo 运行时仅支持 node/php/python');
            return;
          }
          try {
            await ServiceManager.createDemo(
              rt: dRt,
              port: int.tryParse(parts.elementAtOrNull(2)?.trim() ?? '') ??
                  (dRt == 'node' ? 10000 : 10001),
            );
            _toast('demo 已创建：$dRt-demo');
          } catch (e) {
            _toast('demo 创建失败：$e');
          }
          return;
        }
        if (op.startsWith('add:')) {
          // add:<ServiceConfig JSON>（真机全链路启停验收用）
          try {
            final v = jsonDecode(op.substring(4));
            if (v is! Map) throw 'JSON 非对象';
            ServiceManager.add(ServiceConfig.fromJson(v)!);
            _toast('services: 已添加');
          } catch (e) {
            _toast('services add 失败：$e');
          }
          return;
        }
        if (op.startsWith('update:')) {
          // update:<ServiceConfig JSON>（按 id 原位更新，真机改配置通道；
          // JSON 需完整——先 `services list` 取现有全量 JSON 改字段后回发）
          try {
            final v = jsonDecode(op.substring(7));
            if (v is! Map) throw 'JSON 非对象';
            final cfg = ServiceConfig.fromJson(v)!;
            final old =
                ServiceManager.all.where((c) => c.id == cfg.id).firstOrNull;
            if (old == null) throw '未找到 id=${cfg.id}';
            ServiceManager.update(cfg);
            _toast('services: 已更新 ${cfg.name}');
          } catch (e) {
            _toast('services update 失败：$e');
          }
          return;
        }
        final sep = op.indexOf(':');
        final name = sep < 0 ? op : op.substring(sep + 1);
        final action = sep < 0 ? 'status' : op.substring(0, sep);
        final c = ServiceManager.byName(name);
        if (c == null) {
          _toast('services: 未找到「$name」');
          return;
        }
        try {
          switch (action) {
            case 'start':
              await ServiceManager.start(c.id, userInitiated: true);
            case 'stop':
              await ServiceManager.stop(c.id);
          }
        } catch (e) {
          _toast('services $action 失败：$e');
        }
        debugPrint('[DSDEBUG] service ${c.name}: '
            'status=${ServiceManager.statusOf(c.id).name} '
            'pid=${ServiceManager.pidOf(c.id)} '
            'err=${ServiceManager.lastErrorOf(c.id)}');
        _toast('service ${c.name}: ${ServiceManager.statusOf(c.id).name}');
      }());
    },
    'plugininstall': (arg) async {
      // 装本地插件包（zip/apk 绝对路径，走 PluginCenter 完整导入链路；
      // 插件自动化验收通道——SAF 选文件无法全自动）
      final p = (arg ?? '').trim();
      if (p.isEmpty) {
        _toast('plugininstall 需要包路径');
        return;
      }
      try {
        final r = await PluginCenter.installFromFile(p);
        // installFromFile 不含扫描失效（market 链路的 invalidateAll 在上层），
        // 此处补齐：binary 类包落盘后立即对 scan/依赖管理可见
        BinaryPluginManager.invalidateScan();
        debugPrint('[DSDEBUG] plugininstall: name=${r.name} '
            'installed=${r.installed} version=${r.version}');
        _toast('已安装 ${r.name} ${r.version}');
      } catch (e) {
        debugPrint('[DSDEBUG] plugininstall failed: $e');
        _toast('安装失败：$e');
      }
    },
    'pydepsui': (arg) async {
      // 打开「依赖管理」弹层（UI 验收通道：卡片按钮坐标随滚动漂移，
      // 广播打开绕开坐标依赖；弹层内交互仍真实 UI）
      final ctx = Get.context;
      if (ctx == null) {
        _toast('pydepsui: 无 context');
        return;
      }
      unawaited(showPyDepsSheet(ctx));
    },
    'pydeps': (arg) async {      // Python 运行时依赖管理通道（与「依赖管理」弹层同产品代码路径）：
      // arg=list | install:<spec> | uninstall:<包名>
      unawaited(() async {
        final op = (arg ?? 'list').trim();
        final rt = await PyRuntime.locate();
        if (rt == null) {
          _toast('pydeps: 未安装 Python 运行时插件');
          return;
        }
        if (op == 'list') {
          for (final p in rt.installedPackages()) {
            debugPrint('[DSDEBUG] pydep ${p.name} ${p.version}'
                '${p.builtin ? ' (内置)' : ''}');
          }
          _toast('pydeps: ${rt.installedPackages().length} 个');
          return;
        }
        if (op.startsWith('install:')) {
          final spec = op.substring(8).trim();
          try {
            final r = await rt.pipInstall(
              spec,
              PyRuntime.mirrors.entries.first.value,
              onLine: (line, _) => debugPrint('[DSDEBUG] pip: $line'),
            );
            _toast('pip ${r.exitCode == 0 ? '成功' : '失败 exit=${r.exitCode}'}');
          } catch (e) {
            _toast('pip 失败：$e');
          }
          return;
        }
        if (op.startsWith('uninstall:')) {
          final name = op.substring(10).trim().toLowerCase();
          final pkg = rt
              .installedPackages()
              .where((p) =>
                  p.name.replaceAll('_', '-').toLowerCase() == name)
              .firstOrNull;
          if (pkg == null) {
            _toast('pydeps: 未找到 $name');
            return;
          }
          rt.uninstall(pkg);
          _toast('已卸载 ${pkg.name}');
          return;
        }
        _toast('pydeps: list | install:<spec> | uninstall:<包名>');
      }());
    },
    'assetcheck': (arg) async {
      // 内置资产包自检（2026-10-21 L0★ 改造验收用）：逐项读加密包，
      // 报告每一项是否解开 + 长度。解密失败会返回 null（fail closed）。
      const keys = [
        'assets/agent/system_prompt.md',
        'assets/agent/source_risk_prompt.md',
        'assets/agent/drpy3-源写作指南.md',
        'assets/agent/源本地代理指南.md',
        'assets/security/risk_rules.json',
        'assets/services_demo/node_probe.js',
        'assets/services_demo/php_probe.php',
        // 第二批：规则引擎本体
        'assets/drpy3/drpy3-qjs.bundle.js',
        'assets/qjs/drpy2/drpy2.min.js',
        'assets/qjs/drpy2/htmlParser.js',
        'assets/qjs/drpy2/url_join.js',
      ];
      final sb = StringBuffer('[DSDEBUG] assetcheck: ');
      for (final k in keys) {
        final v = await AssetPack.read(k);
        sb.write('${k.split('/').last}=${v == null ? 'FAIL' : '${v.length}B'} ');
      }
      debugPrint(sb.toString());
      _toast('资产自检已输出到 logcat');
    },
    'dump': (arg) async {
      // 整段 try：dump 依赖多个常驻 controller（童锁 initialRoute 等场景
      // 可能有个别未注册），任一抛异常会让整条 dump 静默无输出
      // （2026-09-25 tv34 实锤：dump 广播无任何回显而 tap 正常）
      try {
        _dumpDetail();
      } catch (e) {
        debugPrint('[DSDEBUG] dump error: $e');
      }
    },
  };
    return m;
  }

  // ---- release 动作白名单（2026-10-21 外部安全评估 P0 修复）----
  //
  // ## 背景（实锤）
  // 2.0.2 / 2.1.1 的 release 包把完整调试 CLI 打了进去，且 `handle()` 无任何
  // 构建类型门控：设备上**任何已安装应用**或 adb 发一条广播即可执行
  // `sandbox <shell命令>`（宿主任意命令）、`factoryreset yes`（清数据）、
  // `agent_cfg`（把 LLM 请求指向攻击者服务器）、`install`（导入任意插件包）。
  // 已实测：2.1.1 release 包上四类动作全部执行成功。
  //
  // ## 修法：白名单，而非黑名单
  // release 只放行**明确只读、无副作用**的诊断与导航动作（排障/自动化验收
  // 仍可用）；其余一律拒绝。黑名单的问题是新加动作默认就漏，白名单则默认
  // 安全——新增动作若要 release 可用，必须在此显式登记并想清楚副作用。
  //
  // **纪律**：此表只在 release 生效（debug 全放行，开发体验不变）。
  static const Set<String> _releaseAllowed = {
    // 只读状态查询
    'dump', 'list', 'license', 'pystate', 'services', 'log', 'logpull',
    // 纯读性能采样
    'perf',
    // 导航（不改变持久化配置、不触发外部副作用）
    'tab', 'nav', 'labtab', 'back', 'reload',
    // 授权门控自检（只读，配合测试使用）
    'homesource',
  };

  /// 该动作是否允许在 release 构建执行。
  ///
  /// debug 一律放行（开发/自动化验收）；release 只认白名单。
  static bool actionAllowedInRelease(String? action) =>
      !kReleaseMode || (action != null && _releaseAllowed.contains(action));

  static Future<void> handle(String? action, String? arg) async {
    _lastResult = null;
    lastData = null;
    // release 门控（见 [_releaseAllowed] 的背景说明）：
    // **必须在查表之前**——高危动作的实现仍随包存在（tree-shaking 依赖
    // 常量传播，字符串 key 无法被证明未使用），所以唯一可靠的边界是这里。
    if (!actionAllowedInRelease(action)) {
      _lastResult = '该操作仅在调试版可用';
      debugPrint('[DSDEBUG] blocked in release: $action');
      return;
    }
    final handler = _actions[action];
    if (handler == null) {
      // 原 switch 无 default 的静默语义保持；logcat 提示防 typo 排障
      debugPrint('[DSDEBUG] 未知 action: $action');
      return;
    }
    await handler(arg);
  }

  static void _dumpDetail() {
    final detail = _detail;
    final vod =
        Get.isRegistered<VodController>() ? VodController.to : null;
        debugPrint('[DSDEBUG] route=${Get.currentRoute} '
            'tab=${Get.isRegistered<ShellController>() ? Get.find<ShellController>().index.value : '?'} '
            'uiForm=${Pref.uiForm.name} landscape=$isLandscapeUiForm tvkb=${Pref.debugTvKb} '
            'kernel=${Pref.playerKernel.name} hwRender=${Pref.hwRender} '
            'site=${SiteController.to.current.value?.name ?? 'null'} '
            'homeSite=${SiteController.to.homeSite?.name ?? 'null'} '
            'vodList=${vod?.list.length ?? '-'} '
            'classes=${vod?.classes.length ?? '-'} '
            'lines=${detail?.lines.length ?? '-'} '
            'episode=${detail?.episodeIndex.value ?? '-'} '
            'dataStatus=${detail?.player?.dataStatus.value ?? '-'} '
            'pip=${PipService.isInPip.value} '
            'logSuppressed=${LogSettings.suppressed.value}');
        // TV 焦点诊断：primaryFocus 身份与归属（AVD tv34 D-pad 排障）
        debugPrint('[DSDEBUG] focus: '
            'tv=${PlatformUtils.isTv} '
            'primary=${FocusManager.instance.primaryFocus?.toString() ?? 'NULL'} '
            'ancestors=${FocusManager.instance.primaryFocus?.ancestors.length ?? 'NULL'}');
        // 焦点祖先链 widget 类型（tv34 isTv=false 无焦点视觉时的定位手段）：
        // 按键后 dump 一次即可读出焦点挂在哪类控件下
        final pfCtxAlive = FocusManager.instance.primaryFocus?.context;
        debugPrint('[DSDEBUG] focusAlive: ctxMounted=${pfCtxAlive?.mounted}');
        // 童锁状态（导航图按键排障：亮段/目标实时可见）
        if (Get.isRegistered<ChildLockController>()) {
          final cl = Get.find<ChildLockController>();
          debugPrint('[DSDEBUG] childlock: target=${cl.target} '
              'lit=${cl.lit.toList()..sort()}');
        }
        try {
          final pfCtx = FocusManager.instance.primaryFocus?.context;
          if (pfCtx != null) {
            final types = <String>[];
            pfCtx.visitAncestorElements((el) {
              final t = el.widget.runtimeType.toString();
              if (types.isEmpty || types.last != t) types.add(t);
              return types.length < 22;
            });
            debugPrint('[DSDEBUG] focusChain: ${types.join(' < ')}');
          }
        } catch (e) {
          debugPrint('[DSDEBUG] focusChain error: $e');
        }
        if (detail != null) {
          debugPrint('[DSDEBUG] detail: '
              'site=${detail.site.name} vodId=${detail.vod.vodId} '
              'loading=${detail.loading.value} error=${detail.error.value}');
        }
        debugPrint('[DSDEBUG] sites=${SiteController.to.sites.length} '
            'dr2Local=${SiteController.to.sites.where((s) => s.key.startsWith('dr2local_')).map((s) => s.key).join('/')} '
            'qjsLocal=${SiteController.to.sites.where((s) => s.key.startsWith('local_js_')).map((s) => s.key).join('/')} '
            'pushAgent=${SiteController.to.pushAgent?.key ?? 'NULL'} '
            'pushLike=${SiteController.to.sites.where((s) => s.key.toLowerCase().contains('push')).map((s) => s.key).join('/')}');
        // 自定义标签页段（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §七：自动化
        // 验收主通道——id/label/条件摘要/命中数/各作用域当前源）
        if (Get.isRegistered<ShellController>()) {
          final shell = Get.find<ShellController>();
          final allSites = SiteController.to.sites.toList();
          for (final c in shell.customTabs) {
            debugPrint('[DSDEBUG] customtab: id=${c.id} label=${c.label} '
                'enabled=${c.enabled} '
                'summary=${matchSummary(allSites, c)} '
                'hit=${matchSites(allSites, c).length} '
                'scoped=${SiteController.to.scopedSite(c.id)?.name ?? 'NULL'}');
          }
        }
        debugPrint('[DSDEBUG] gateway=${LocalGatewayDump.line} '
            'mcpToken=${Pref.mcpToken.isEmpty ? '-' : Pref.mcpToken}');
  }

  static void _toast(String msg) {
    // logcat 与屏显双通道：agent 读 logcat、人看 toast；第三通道=回执
    // 记录（AutomationCore 经 lastResult 读取，供 MCP/Agent 拿结果）
    _lastResult = msg;
    debugPrint('[DSDEBUG] $msg');
    try {
      SmartDialog.showToast(msg, displayTime: const Duration(seconds: 2));
    } catch (_) {
      // SmartDialog 未就绪（单测/early 调用链）静默：logcat+回执通道已够
    }
  }

  /// agent_send 实现：向活跃 Agent 页的 WebView 注入文本并派发 Enter。
  /// 结果落 logcat（send 脚本返回值），无页面/无输入框时如实提示。
  static Future<void> _agentSendText(String text) async {
    final web = AgentPane.activeWebView;
    if (web == null) {
      _toast('Agent 页未打开（先 agent_open）');
      return;
    }
    try {
      final r = await web.evaluateJavascript(
          source: AgentController.sendScript(text));
      _toast('agent_send: $r');
    } catch (e) {
      _toast('agent_send 失败：$e');
    }
  }

  /// agent_eval 实现：WebView 内执行任意 JS，结果打 LogBus（logpull 可取）。
  /// 防泄露：结果截 600 字符（读 localStorage 摘要时不会落全量 token/key）
  static Future<void> _agentEval(String expr) async {
    final web = AgentPane.activeWebView;
    if (web == null) {
      LogBus.instance.log(LogLevel.warn, 'dsdebug',
          'agent_eval: Agent 页未打开（先 tab 5 进 AI 页）');
      return;
    }
    try {
      final r = await web.evaluateJavascript(source: expr);
      LogBus.instance.log(LogLevel.info, 'dsdebug',
          'agent_eval => ${'$r'.substring(0, '$r'.length.clamp(0, 600))}');
    } catch (e) {
      LogBus.instance.log(LogLevel.warn, 'dsdebug', 'agent_eval 失败：$e');
    }
  }

  // ============ 帧时间埋点（T18，debug-only） ============

  static bool _perfOn = false;
  static final List<FrameTiming> _frameTimings = [];

  static void _perfStart() {
    if (kReleaseMode) {
      _toast('帧时间埋点仅 debug 可用');
      return;
    }
    if (_perfOn) return;
    _perfOn = true;
    _frameTimings.clear();
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    _toast('帧时间采样已开（操作完发 perf stop）');
  }

  static void _onTimings(List<FrameTiming> timings) {
    if (!_perfOn) return;
    _frameTimings.addAll(timings);
  }

  static void _perfStop() {
    if (kReleaseMode) return;
    if (!_perfOn) {
      _toast('帧时间采样未开启（先 perf start）');
      return;
    }
    _perfOn = false;
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
    final ts = List.of(_frameTimings);
    _frameTimings.clear();
    if (ts.isEmpty) {
      debugPrint('[DSDEBUG] perf: 无帧样本');
      return;
    }
    String pct(List<int> v, double q) {
      v.sort();
      return (v[((v.length - 1) * q).round()] / 1000).toStringAsFixed(1);
    }

    final builds = ts.map((t) => t.buildDuration.inMicroseconds).toList();
    final rasters = ts.map((t) => t.rasterDuration.inMicroseconds).toList();
    final totals = ts.map((t) => t.totalSpan.inMicroseconds).toList();
    debugPrint('[DSDEBUG] perf: frames=${ts.length} '
        'build p50=${pct(builds, 0.5)}/p95=${pct(builds, 0.95)}ms '
        'raster p50=${pct(rasters, 0.5)}/p95=${pct(rasters, 0.95)}ms '
        'total p50=${pct(totals, 0.5)}/p95=${pct(totals, 0.95)}ms');
  }
}
