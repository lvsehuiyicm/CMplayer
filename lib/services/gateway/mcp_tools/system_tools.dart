/// 系统与运维工具（docs/agent/MCP-CAPABILITY-DESIGN.md §七）。
///
/// 覆盖：已装插件 / 进程服务（含日志与启停）/ 插件市场 / 设置读写 /
/// 运行日志 / 备份快照 / 投屏 DLNA / 异步作业表。
///
/// 设置读写走**白名单**（`settingsSchema`），不是任意 Pref 键直通——
/// 白名单外的键一律拒绝并回可写清单，防 AI 误改凭据/一次性标记/迁移位。
library;

import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/models/common/theme/theme_color_type.dart'
    show colorThemeTypes;
import 'package:ds_player/services/backup/backup_service.dart';
import 'package:ds_player/pages/shell/shell_page.dart' show ShellController;import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/cast/cast_service.dart';
import 'package:ds_player/services/gateway/mcp_jobs.dart';
import 'package:ds_player/services/gateway/mcp_tools/mcp_shared.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/plugin_market/market_manager.dart';
import 'package:ds_player/services/sandbox/sandbox_jobs.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:get/get.dart';

/// 可读设置的清单：key → (中文名, 读值闭包)。**新增可读项只改这里**。
final Map<String, (String, Object? Function())> settingsSchema = {
  // 外观
  'themeMode': ('主题模式 0=跟随系统/1=亮/2=暗', () => Pref.themeMode.index),
  'customColor': ('主题色索引', () => Pref.customColor),
  'dynamicColor': ('动态取色', () => Pref.dynamicColor),
  'isPureBlackTheme': ('纯黑主题', () => Pref.isPureBlackTheme),
  'uiScale': ('界面缩放', () => Pref.uiScale),
  'uiForm': ('界面形态 0=跟随设备/1=竖屏/2=横屏', () => Pref.uiForm.index),
  'pageTransition': ('页面转场', () => Pref.pageTransition),
  'bgType': ('背景类型', () => Pref.bgType),
  'bgOpacity': ('背景不透明度', () => Pref.bgOpacity),
  'bgBlurSigma': ('背景模糊', () => Pref.bgBlurSigma),
  'loadingAnimMode': ('加载动画模式', () => Pref.loadingAnimMode),
  // 播放器
  'playerKernel': ('播放内核 exo/mpv/ijk', () => Pref.playerKernel.name),
  'exoDecoderMode': ('Exo 解码方式 auto/hw/sw', () => Pref.exoDecoderMode),
  'autoSwitchKernel': ('播放失败自动切内核', () => Pref.autoSwitchKernel),
  'hwRender': ('硬件直渲', () => Pref.hwRender),
  'defaultSpeed': ('默认倍速', () => Pref.playSpeedDefault),
  'rememberSpeed': ('记住倍速', () => Pref.rememberSpeed),
  'autoPlayEnable': ('自动播放', () => Pref.autoPlayEnable),
  'autoNextEpisode': ('自动下一集', () => Pref.autoNextEpisode),
  'autoEnterFullScreen': ('自动进全屏', () => Pref.autoEnterFullScreen),
  'autoExitFullscreen': ('自动退全屏', () => Pref.autoExitFullscreen),
  'skipHeadSeconds': ('片头跳过秒', () => Pref.skipHeadSeconds),
  'skipTailSeconds': ('片尾跳过秒', () => Pref.skipTailSeconds),
  'preloadNextEpisode': ('预解析下一集', () => Pref.preloadNextEpisode),
  'enableLongShowControl': ('长按显示控制栏', () => Pref.enableLongShowControl),
  'enableSlideVolumeBrightness': ('滑动调音量亮度', () => Pref.enableSlideVolumeBrightness),
  'enableSlideFS': ('滑动手势可进全屏', () => Pref.enableSlideFS),
  'enableBackgroundPlay': ('后台播放', () => Pref.enableBackgroundPlay),
  'continuePlayInBackground': ('后台继续播放', () => Pref.continuePlayInBackground),
  'autoPiP': ('自动画中画', () => Pref.autoPiP),
  'bingeEnabled': ('刷剧模式入口开关', () => Pref.bingeEnabled),
  'fastPlay': ('极速播放', () => Pref.fastPlay),
  'm3u8FixAd': ('m3u8 智能去广告', () => Pref.m3u8FixAd),
  'proxyPlayEnabled': ('代理播放', () => Pref.proxyPlayEnabled),
  'localSourceLimit': ('本地源限速档', () => Pref.localSourceLimit),
  'snifferMode': ('嗅探模式', () => Pref.snifferMode),
  'snifferTimeoutMs': ('嗅探超时毫秒', () => Pref.snifferTimeoutMs),
  // 弹幕/字幕
  'enableShowDanmaku': ('弹幕开关', () => Pref.enableShowDanmaku),
  'danmakuOpacity': ('弹幕不透明度', () => Pref.danmakuOpacity),
  'danmakuFontScale': ('弹幕字号缩放', () => Pref.danmakuFontScale),
  'danmakuShowArea': ('弹幕显示区域', () => Pref.danmakuShowArea),
  'danmakuSpeed': ('弹幕滚动时长秒', () => Pref.danmakuDuration),
  'danmakuApiBase': ('弹幕接口地址', () => Pref.danmakuApiBase),
  'subtitleFontScale': ('字幕字号缩放', () => Pref.subtitleFontScale),
  'subtitleBgOpacity': ('字幕背景不透明度', () => Pref.subtitleBgOpacity),
  'subtitleTextColor': ('字幕文字颜色', () => Pref.subtitleTextColor),
  // 网络
  'requestTimeout': ('请求超时秒', () => Pref.requestTimeout),
  'retryCount': ('重试次数', () => Pref.retryCount),
  'retryDelay': ('重试间隔毫秒', () => Pref.retryDelay),
  'badCertificateCallback': ('忽略证书错误', () => Pref.badCertificateCallback),
  'customUserAgent': ('自定义 UA', () => Pref.customUserAgent),
  'imageWorkers': ('图片并发', () => Pref.imageWorkers),
  'diskCacheMaxMb': ('磁盘缓存上限 MB', () => Pref.diskCacheMaxMb),
  // 电视/源
  'liveLastChannel': ('上次电视频道', () => Pref.liveLastChannel),
  'epgGlobalUrl': ('全局 EPG 地址', () => Pref.epgGlobalUrl),
  'epgFollowInterface': ('EPG 跟随接口', () => Pref.epgFollowInterface),
  'siteCheckScope': ('源检测范围', () => Pref.siteCheckScope),
  'siteCheckMode': ('源检测模式', () => Pref.siteCheckMode),
  'siteCheckConcurrency': ('源检测并发', () => Pref.siteCheckConcurrency),
  'siteCheckTimeout': ('源检测单步超时秒', () => Pref.siteCheckTimeout),
  'siteCheckKeyword': ('源检测搜索词', () => Pref.siteCheckKeyword),
  'siteCheckPlayCheck': ('源检测验证播放', () => Pref.siteCheckPlayCheck),
  'qjsEngineConcurrency': ('QJS 引擎并发', () => Pref.qjsEngineConcurrency),
  'pyEngineConcurrency': ('Py 引擎并发', () => Pref.pyEngineConcurrency),
  // 系统/其它
  'childLockEnabled': ('童锁', () => Pref.childLockEnabled),
  'mcpControlEnabled': ('MCP 控制类工具开关', () => Pref.mcpControlEnabled),
  'showShelfTab': ('书架常驻 tab', () => Pref.showShelfTab),
  'showSearchTab': ('搜索 tab', () => Pref.showSearchTab),
  'showHomeTab': ('首页 tab', () => Pref.showHomeTab),
  'showAgentTab': ('AI tab', () => Pref.showAgentTab),
  'showLabTab': ('实验室常驻 tab', () => Pref.showLabTab),
  'showVodTab': ('点播常驻 tab', () => Pref.showVodTab),
  'showLiveTab': ('电视常驻 tab', () => Pref.showLiveTab),
  'homeSourceMode': ('首页内容源模式', () => Pref.homeSourceMode),
  'closeToTray': ('关闭窗口最小化到托盘', () => Pref.closeToTray),
  // 播放循环（快照值，写用 app_action repeat）
  'playRepeatMode': ('播放循环模式索引', () => Pref.playRepeatMode),
};

/// 写入分派：可写的 key → 写闭包（字符串入参，内部解析校验）。
/// 未列出的 key 一律只读（或整体拒绝）——白名单语义。
final Map<String, void Function(String)> _settingsWriters = {
  'themeMode': (v) {
    final idx = switch (v) {
      'system' => 0,
      'light' => 1,
      'dark' => 2,
      _ => int.tryParse(v),
    };
    if (idx == null || idx < 0 || idx > 2) {
      throw StateError('themeMode 只接受 system/light/dark 或 0-2');
    }
    GStorage.setting.put(SettingBoxKey.themeMode, idx);
    ThemeUtils.bumpRevision();
  },
  'customColor': (v) {
    final i = int.tryParse(v);
    if (i == null || i < 0 || i >= colorThemeTypes.length) {
      throw StateError('customColor 越界（0-${colorThemeTypes.length - 1}）');
    }
    GStorage.setting.put(SettingBoxKey.customColor, i);
    ThemeUtils.bumpRevision();
  },
  'uiScale': (v) {
    final d = double.tryParse(v);
    if (d == null || d < 0.5 || d > 2.0) throw StateError('uiScale 范围 0.5-2.0');
    GStorage.setting.put(SettingBoxKey.uiScale, d);
    ThemeUtils.bumpRevision();
  },
  'playerKernel': (v) {
    // 内核名解析集中在 Pref setter 的 KernelId.parse（未知值回落缺省）
    Pref.playerKernel = Pref.playerKernel; // 触发一次读，确保 Hive 就绪
    GStorage.setting.put(SettingBoxKey.playerKernel, v);
  },
  'exoDecoderMode': (v) {
    if (!['auto', 'hw', 'sw'].contains(v)) {
      throw StateError('exoDecoderMode 只接受 auto/hw/sw');
    }
    Pref.exoDecoderMode = v;
  },
  'autoSwitchKernel': (v) => Pref.autoSwitchKernel = _bool(v),
  'hwRender': (v) => GStorage.setting.put(SettingBoxKey.hwRender, _bool(v)),
  'bingeEnabled': (v) => Pref.bingeEnabled = _bool(v),
  'fastPlay': (v) => GStorage.setting.put(SettingBoxKey.fastPlay, _bool(v)),
  'm3u8FixAd': (v) => GStorage.setting.put(SettingBoxKey.m3u8FixAd, _bool(v)),
  'proxyPlayEnabled': (v) =>
      GStorage.setting.put(SettingBoxKey.proxyPlayEnabled, _bool(v)),
  'enableShowDanmaku': (v) =>
      GStorage.setting.put(SettingBoxKey.enableShowDanmaku, _bool(v)),
  'danmakuOpacity': (v) => _numInRange(v, 0, 1, (d) =>
      GStorage.setting.put(SettingBoxKey.danmakuOpacity, d)),
  'danmakuFontScale': (v) => _numInRange(v, 0.5, 3, (d) =>
      GStorage.setting.put(SettingBoxKey.danmakuFontScale, d)),
  'danmakuShowArea': (v) => _numInRange(v, 0, 1, (d) =>
      GStorage.setting.put(SettingBoxKey.danmakuShowArea, d)),
  'subtitleFontScale': (v) => _numInRange(v, 0.5, 3, (d) =>
      GStorage.setting.put(SettingBoxKey.subtitleFontScale, d)),
  'subtitleBgOpacity': (v) => _numInRange(v, 0, 1, (d) =>
      GStorage.setting.put(SettingBoxKey.subtitleBgOpacity, d)),
  'requestTimeout': (v) => _intInRange(v, 3, 120, (i) =>
      GStorage.setting.put(SettingBoxKey.requestTimeout, i)),
  'retryCount': (v) => _intInRange(v, 0, 5, (i) =>
      GStorage.setting.put(SettingBoxKey.retryCount, i)),
  'imageWorkers': (v) => _intInRange(v, 1, 32, (i) =>
      GStorage.setting.put(SettingBoxKey.imageWorkers, i)),
  'diskCacheMaxMb': (v) => _intInRange(v, 0, 4096, (i) =>
      GStorage.setting.put(SettingBoxKey.diskCacheMaxMb, i)),
  'siteCheckKeyword': (v) => Pref.siteCheckKeyword = v,
  'childLockEnabled': (v) => Pref.childLockEnabled = _bool(v),
  'mcpControlEnabled': (v) => Pref.mcpControlEnabled = _bool(v),
  'autoPlayEnable': (v) => GStorage.setting.put(SettingBoxKey.autoPlayEnable, _bool(v)),
  'autoNextEpisode': (v) =>
      GStorage.setting.put(SettingBoxKey.autoNextEpisode, _bool(v)),
  'skipHeadSeconds': (v) => _intInRange(v, 0, 600, (i) =>
      GStorage.setting.put(SettingBoxKey.skipHeadSeconds, i)),
  'skipTailSeconds': (v) => _intInRange(v, 0, 600, (i) =>
      GStorage.setting.put(SettingBoxKey.skipTailSeconds, i)),
  'danmakuApiBase': (v) => Pref.danmakuApiBase = v,
  'epgGlobalUrl': (v) => Pref.epgGlobalUrl = v,
  'customUserAgent': (v) => GStorage.setting.put(SettingBoxKey.customUserAgent, v),
  // 底栏常驻开关（2026-10-20）：Pref 落盘 + ShellController Rx 双写，
  // 否则 GUI 底栏要重启才变（与外观页开关同一条纪律）
  'showVodTab': (v) {
    final b = _bool(v);
    Pref.showVodTab = b;
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.showVodTab.value = b;
    }
  },
  'showLiveTab': (v) {
    final b = _bool(v);
    Pref.showLiveTab = b;
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.showLiveTab.value = b;
    }
  },
  'showLabTab': (v) {
    final b = _bool(v);
    Pref.showLabTab = b;
    if (Get.isRegistered<ShellController>()) {
      ShellController.to.showLabTab.value = b;
    }
  },
};

bool _bool(String v) {
  final lower = v.toLowerCase();
  if (lower == 'true' || lower == '1' || lower == 'on') return true;
  if (lower == 'false' || lower == '0' || lower == 'off') return false;
  throw StateError('布尔值只接受 true/false/1/0/on/off');
}

void _numInRange(String v, double min, double max, void Function(double) put) {
  final d = double.tryParse(v);
  if (d == null || d < min || d > max) {
    throw StateError('取值需在 $min-$max 之间');
  }
  put(d);
}

void _intInRange(String v, int min, int max, void Function(int) put) {
  final i = int.tryParse(v);
  if (i == null || i < min || i > max) {
    throw StateError('取值需为 $min-$max 的整数');
  }
  put(i);
}

/// 系统与运维工具表
final List<McpToolDef> systemTools = [
  McpToolDef(
    name: 'plugins_list',
    title: '已装插件',
    desc: '已装 binary/native 插件（名称/版本/类别/启用态）',
    inputSchema: emptySchema,
    execute: (args, {onProgress}) => mcpJson(() async {
      final items = await BinaryPluginManager.scan();
      return {
        'count': items.length,
        'list': [
          for (final i in items)
            {
              'name': i.name,
              'title': i.title,
              'version': i.version,
              'isRuntime': i.isRuntime,
              'enabled': Pref.binaryPluginEnabled(i.name),
            }
        ],
      };
    }),
  ),
  McpToolDef(
    name: 'services_list',
    title: '进程服务列表',
    desc: '进程服务列表（名称/状态/pid/端口/自启/常驻/最近错误）',
    inputSchema: emptySchema,
    execute: (args, {onProgress}) => mcpJson(() async {
      await ServiceManager.ensureLoaded();
      return {
        'count': ServiceManager.all.length,
        'list': [
          for (final c in ServiceManager.all)
            {
              'name': c.name,
              'id': c.id,
              'status': ServiceManager.statusOf(c.id).name,
              'pid': ServiceManager.pidOf(c.id),
              'port': ServiceManager.portOf(c.id) ?? c.resolvePort(),
              'autoStart': c.autoStart,
              'keepAlive': c.keepAlive,
              if (ServiceManager.lastErrorOf(c.id) != null)
                'lastError': ServiceManager.lastErrorOf(c.id),
            }
        ],
      };
    }),
  ),
  McpToolDef(
    name: 'service_logs',
    title: '服务日志',
    desc: '读某个进程服务的最近输出（环形缓冲尾部 N 行）。'
        '「服务起了但没反应」的排查入口',
    inputSchema: mcpSchema(const {
      'id': {'type': 'string', 'description': '服务 id（services_list）'},
      'lines': {'type': 'number', 'description': '尾部行数（默认 100，上限 1000）'},
    }, required: ['id']),
    execute: (args, {onProgress}) => mcpJson(() async {
      await ServiceManager.ensureLoaded();
      final id = args['id']?.toString() ?? '';
      if (ServiceManager.byId(id) == null) {
        throw StateError('服务不存在: $id');
      }
      final n = (int.tryParse('${args['lines']}') ?? 100).clamp(1, 1000);
      final logs = ServiceManager.logsOf(id);
      return {
        'id': id,
        'status': ServiceManager.statusOf(id).name,
        'total': logs.length,
        'lines': logs.length <= n ? logs : logs.sublist(logs.length - n),
      };
    }),
  ),
  McpToolDef(
    name: 'market_sources',
    title: '插件市场来源',
    desc: '已添加的插件市场来源（id/名称/URL/启用态）+ 各源缓存条目数',
    inputSchema: emptySchema,
    execute: (args, {onProgress}) => mcpJson(() async {
      await MarketManager.ensureLoaded();
      return {
        'count': MarketManager.sources.length,
        'activeGithubProxy': MarketManager.activeGithubProxy,
        'list': [
          for (final s in MarketManager.sources)
            {
              'id': s.id,
              'name': s.name,
              'url': s.url,
              'enabled': s.enabled,
              'addedAt': s.addedAt.millisecondsSinceEpoch,
            }
        ],
      };
    }),
  ),
  McpToolDef(
    name: 'market_entries',
    title: '市场条目',
    desc: '归并后的市场条目（id/名称/版本/类型/是否已装/本地版本/是否可更新）。'
        'query 按名称/id 过滤',
    inputSchema: mcpSchema(const {
      'query': {'type': 'string', 'description': '名称/id 包含匹配（可空）'},
      'onlyUpgradable': {
        'type': 'boolean',
        'description': 'true = 只返回可更新条目（默认 false）',
      },
      'limit': {'type': 'number', 'description': '最多条数（默认 200）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      await MarketManager.ensureLoaded();
      final q = (args['query']?.toString() ?? '').trim().toLowerCase();
      final onlyUpgradable = args['onlyUpgradable'] == true ||
          args['onlyUpgradable']?.toString() == 'true';
      final limit = (int.tryParse('${args['limit']}') ?? 200).clamp(1, 2000);
      var merged = MarketManager.merged();
      if (q.isNotEmpty) {
        merged = merged
            .where((e) =>
                e.name.toLowerCase().contains(q) ||
                e.id.toLowerCase().contains(q))
            .toList();
      }
      if (onlyUpgradable) {
        merged = merged
            .where((e) =>
                e.hasUpdate(MarketManager.local[e.id]?.$2 ?? ''))
            .toList();
      }
      return {
        'count': merged.length,
        'list': [
          for (final e in merged.take(limit))
            {
              'id': e.id,
              'name': e.name,
              'version': e.version,
              'type': e.best.entry.type,
              'offerCount': e.offers.length,
              'installed': MarketManager.local[e.id]?.$1 ?? false,
              'localVersion': MarketManager.local[e.id]?.$2 ?? '',
              'hasUpdate':
                  e.hasUpdate(MarketManager.local[e.id]?.$2 ?? ''),
              if (e.best.entry.desc.isNotEmpty) 'desc': e.best.entry.desc,
            }
        ],
      };
    }),
  ),
  McpToolDef(
    name: 'market_install',
    title: '安装市场条目',
    desc: '按市场条目 id 安装/升级（官方 install 链：下载→md5 校验→按类型'
        '导入）。分钟级任务走等待式作业：窗内完成回结果，超窗回 jobId',
    inputSchema: mcpSchema(const {
      'id': {'type': 'string', 'description': '条目 id（market_entries）'},
      'waitSec': {'type': 'number', 'description': '同步等待秒数（默认 22，上限 28）'},
    }, required: ['id']),
    control: true,
    destructive: false,
    idempotent: false,
    execute: (args, {onProgress}) => mcpJson(() async {
      await MarketManager.ensureLoaded();
      final id = args['id']?.toString() ?? '';
      final all = MarketManager.merged();
      final hit = all.where((e) => e.id == id).toList();
      if (hit.isEmpty) {
        throw StateError('市场里没有条目: $id（market_entries 可查）');
      }
      final offer = hit.first.best;
      final waitSec = (int.tryParse('${args['waitSec']}') ?? 22).clamp(1, 28);
      return runWithJobWait(
        kind: 'market_install',
        label: '安装 ${offer.entry.name} v${offer.entry.version}',
        waitSec: waitSec,
        body: () async {
          await MarketManager.install(offer);
          return {
            'id': id,
            'name': offer.entry.name,
            'version': offer.entry.version,
            'type': offer.entry.type,
            'localVersion': MarketManager.local[id]?.$2 ?? '',
          };
        },
      );
    }),
  ),
  McpToolDef(
    name: 'plugin_toggle',
    title: '插件启用/停用',
    desc: '启用或停用已装 binary/native 插件（写 Pref 开关 + 失效探测缓存，'
        '下次加载生效）',
    inputSchema: mcpSchema(const {
      'name': {'type': 'string', 'description': '插件名（plugins_list 的 name）'},
      'enabled': {'type': 'boolean', 'description': 'true=启用 / false=停用'},
    }, required: ['name', 'enabled']),
    control: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      final name = args['name']?.toString() ?? '';
      final enabled = args['enabled'] == true ||
          args['enabled']?.toString() == 'true';
      final items = await BinaryPluginManager.scan();
      final exists = items.any((i) => i.name == name);
      if (!exists) throw StateError('插件不存在: $name');
      Pref.setBinaryPluginEnabled(name, enabled);
      BinaryPluginManager.invalidateScan();
      return {'name': name, 'enabled': Pref.binaryPluginEnabled(name)};
    }),
  ),
  McpToolDef(
    name: 'service_control',
    title: '服务启停',
    desc: '启动/停止/重启进程服务（结构化回执，替代 svc 的文本回执）',
    inputSchema: mcpSchema(const {
      'id': {'type': 'string', 'description': '服务 id（services_list）'},
      'action': {'type': 'string', 'description': 'start（默认）/stop/restart'},
    }, required: ['id']),
    control: true,
    destructive: false,
    idempotent: false,
    execute: (args, {onProgress}) => mcpJson(() async {
      await ServiceManager.ensureLoaded();
      final id = args['id']?.toString() ?? '';
      final cfg = ServiceManager.byId(id);
      if (cfg == null) throw StateError('服务不存在: $id');
      final action = (args['action']?.toString() ?? 'start').toLowerCase();
      switch (action) {
        case 'start':
          await ServiceManager.start(id, userInitiated: true);
        case 'stop':
          await ServiceManager.stop(id);
        case 'restart':
          await ServiceManager.restart(id);
        default:
          throw StateError('action 只支持 start/stop/restart');
      }
      return {
        'id': id,
        'name': cfg.name,
        'action': action,
        'status': ServiceManager.statusOf(id).name,
        'pid': ServiceManager.pidOf(id),
        'port': ServiceManager.portOf(id) ?? cfg.resolvePort(),
        if (ServiceManager.lastErrorOf(id) != null)
          'lastError': ServiceManager.lastErrorOf(id),
      };
    }),
  ),
  McpToolDef(
    name: 'settings_get',
    title: '读设置',
    desc: '读取设置项。key 省略 = 返回全部可读项快照；给 key = 只返回该项。'
        '可写清单见 settings_set 的说明',
    inputSchema: mcpSchema(const {
      'key': {'type': 'string', 'description': '设置键（省略 = 全部）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      final key = args['key']?.toString();
      if (key != null && key.isNotEmpty) {
        final entry = settingsSchema[key];
        if (entry == null) {
          throw StateError('未知设置键: $key（可读清单见 settings_get 无参）');
        }
        return {
          'key': key,
          'label': entry.$1,
          'value': entry.$2(),
          'writable': _settingsWriters.containsKey(key),
        };
      }
      return {
        'count': settingsSchema.length,
        'writableKeys': _settingsWriters.keys.toList(),
        'settings': {
          for (final e in settingsSchema.entries)
            e.key: {
              'label': e.value.$1,
              'value': e.value.$2(),
              'writable': _settingsWriters.containsKey(e.key),
            }
        },
      };
    }),
  ),
  McpToolDef(
    name: 'settings_set',
    title: '写设置',
    desc: '写一个设置项（白名单）。布尔值接受 true/false/1/0/on/off；'
        '数值项有范围校验，越界直接报错不写。主题类写入即时生效',
    inputSchema: mcpSchema(const {
      'key': {'type': 'string', 'description': '设置键（settings_get 查可写清单）'},
      'value': {'type': 'string', 'description': '目标值（一律字符串传入）'},
    }, required: ['key', 'value']),
    control: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      final key = args['key']?.toString() ?? '';
      final value = args['value']?.toString() ?? '';
      final writer = _settingsWriters[key];
      if (writer == null) {
        throw StateError(
            '设置项不可写: $key（可写：${_settingsWriters.keys.join('/')}）');
      }
      writer(value);
      return {
        'key': key,
        'value': value,
        'now': settingsSchema[key]?.$2(),
      };
    }),
  ),
  McpToolDef(
    name: 'logs_read',
    title: '运行日志',
    desc: '读壳内运行日志环形缓冲（可按级别/模块/关键词过滤）。'
        '排查「刚才那步为什么失败」首选；荣耀等 logcat 被封机型唯一通道',
    inputSchema: mcpSchema(const {
      'level': {
        'type': 'string',
        'description': '最低级别 verbose/debug/info/warn/error/audit（默认 info）',
      },
      'tag': {'type': 'string', 'description': '模块 tag 包含匹配（可空）'},
      'query': {'type': 'string', 'description': '正文/详情包含匹配（可空）'},
      'limit': {'type': 'number', 'description': '尾部条数（默认 100，上限 1000）'},
      'includeDetail': {'type': 'boolean', 'description': '带详情（默认 false）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      final minMask = switch (args['level']?.toString()) {
        'verbose' => 1,
        'debug' => 2,
        'info' => 4,
        'warn' => 8,
        'error' => 16,
        'audit' => 32,
        _ => 4,
      };
      final tag = (args['tag']?.toString() ?? '').toLowerCase();
      final query = (args['query']?.toString() ?? '').toLowerCase();
      final limit = (int.tryParse('${args['limit']}') ?? 100).clamp(1, 1000);
      final includeDetail = args['includeDetail'] == true ||
          args['includeDetail']?.toString() == 'true';
      var rows = LogBus.instance.snapshot();
      // 级别过滤：warn 及以上 / info 及以上等「最低档」语义
      rows = rows
          .where((r) => r.level.mask >= minMask || r.level.mask == 32)
          .where((r) => tag.isEmpty || r.tag.toLowerCase().contains(tag))
          .where((r) =>
              query.isEmpty ||
              r.message.toLowerCase().contains(query) ||
              (r.detail ?? '').toLowerCase().contains(query))
          .toList();
      final tail = rows.length <= limit ? rows : rows.sublist(rows.length - limit);
      return {
        'total': rows.length,
        'dropped': LogBus.instance.dropped,
        'count': tail.length,
        'lines': [
          for (final r in tail)
            {
              'time': r.time.toIso8601String(),
              'level': r.level.label,
              'tag': r.tag,
              'message': r.message,
              if (r.traceId != null) 'traceId': r.traceId,
              if (includeDetail && r.detail != null) 'detail': r.detail,
            }
        ],
      };
    }),
  ),
  McpToolDef(
    name: 'backup_list',
    title: '备份快照列表',
    desc: '本机备份快照（时间/版本/类型 auto|manual|pre_restore/是否含文件/'
        '条目数/大小）',
    inputSchema: emptySchema,
    execute: (args, {onProgress}) => mcpJson(() async {
      final snaps = await BackupService.listSnapshots();
      return {
        'count': snaps.length,
        'list': [
          for (final s in snaps)
            {
              'file': s.file.uri.pathSegments.last,
              'createdAt': s.createdAt.toIso8601String(),
              'appVersion': s.appVersion,
              'tag': s.tag,
              'withFiles': s.withFiles,
              'sectionCount': s.sectionCount,
              'bytes': s.file.existsSync() ? s.file.lengthSync() : 0,
            }
        ],
      };
    }),
  ),
  McpToolDef(
    name: 'backup_now',
    title: '立即备份',
    desc: '立即导出一份备份快照。默认只备份数据（不含插件/服务文件）；'
        'includeFiles=true 时连本体文件一起打包（体积大、耗时长）。'
        'waitSec 内完成直接回文件信息，超窗回 jobId（任务照常跑完，'
        '用 job_status 轮询）',
    inputSchema: mcpSchema(const {
      'includeFiles': {
        'type': 'boolean',
        'description': '是否打包插件/服务本体文件（默认 false）',
      },
      'tag': {'type': 'string', 'description': '快照标签（默认 manual）'},
      'waitSec': {'type': 'number', 'description': '同步等待秒数（默认 22，上限 28）'},
    }),
    control: true,
    idempotent: false,
    execute: (args, {onProgress}) => mcpJson(() {
      final includeFiles = args['includeFiles'] == true ||
          args['includeFiles']?.toString() == 'true';
      final tag = args['tag']?.toString().isNotEmpty == true
          ? args['tag'].toString()
          : 'manual';
      final waitSec = (int.tryParse('${args['waitSec']}') ?? 22).clamp(1, 28);
      return runWithJobWait(
        kind: 'backup',
        label: '备份 tag=$tag files=$includeFiles',
        waitSec: waitSec,
        body: () async {
          final f = await BackupService.export(
            sectionIds: {for (final d in BackupService.sectionDefs) d.id},
            includeFiles: includeFiles,
            tag: tag,
          );
          if (f == null) {
            throw StateError('备份导出失败（详情见 logs_read tag=backup）');
          }
          return {
            'file': f.uri.pathSegments.last,
            'bytes': f.lengthSync(),
            'path': f.path,
          };
        },
      );
    }),
  ),
  McpToolDef(
    name: 'cast_status',
    title: '投屏状态',
    desc: 'DLNA 投屏状态：链路态/目标设备/当前标题/进度 + 已扫描到的设备',
    inputSchema: emptySchema,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<CastService>()) {
        return {'available': false, 'reason': '投屏服务未注册'};
      }
      final c = CastService.to;
      return {
        'available': true,
        'state': c.linkState.value.name,
        'active': c.active,
        'scanning': c.scanning.value,
        'device': c.device.value?.name,
        'title': c.title.value,
        'positionMs': c.positionMs.value,
        'durationMs': c.durationMs.value,
        'transportState': c.transportState.value?.name,
        'devices': [for (final d in c.devices) {'name': d.name, 'host': d.host}],
      };
    }),
  ),
  McpToolDef(
    name: 'cast_scan',
    title: '扫描投屏设备',
    desc: 'SSDP 扫描局域网 DLNA 设备（约 4s）。返回发现的设备列表',
    inputSchema: emptySchema,
    control: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<CastService>()) {
        throw StateError('投屏服务未注册');
      }
      final c = CastService.to;
      await c.scan();
      return {
        'count': c.devices.length,
        'devices': [for (final d in c.devices) {'name': d.name, 'host': d.host}],
      };
    }),
  ),
  McpToolDef(
    name: 'cast_disconnect',
    title: '断开投屏',
    desc: '断开当前投屏会话（与「投屏面板断开」同一实现）',
    inputSchema: emptySchema,
    control: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<CastService>()) {
        throw StateError('投屏服务未注册');
      }
      final c = CastService.to;
      final wasActive = c.active;
      await c.disconnect();
      return {'disconnected': wasActive, 'state': c.linkState.value.name};
    }),
  ),
  McpToolDef(
    name: 'job_list',
    title: '作业列表',
    desc: '通用作业表 + 沙盒作业表的合并视图（新→旧），含状态/进度/摘要',
    inputSchema: mcpSchema(const {
      'kind': {'type': 'string', 'description': '按作业类型过滤（可空）'},
      'includeFinished': {'type': 'boolean', 'description': '含已完成（默认 true）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      final kind = args['kind']?.toString();
      final includeFinished = args['includeFinished'] != false &&
          args['includeFinished']?.toString() != 'false';
      final jobs = <Map<String, dynamic>>[
        for (final j in McpJobs.list())
          if (kind == null || kind.isEmpty || j.kind == kind)
            if (includeFinished || j.isRunning) j.toJson(includeOutput: false),
        for (final j in SandboxJobs.list())
          if (kind == null || kind.isEmpty || j.kind == kind)
            if (includeFinished || j.isRunning)
              {
                'jobId': j.id,
                'kind': 'sandbox.${j.kind}',
                'label': j.command,
                'status': j.status,
                'startedAt': j.startedAt.toIso8601String(),
                if (j.finishedAt != null)
                  'finishedAt': j.finishedAt!.toIso8601String(),
                if (j.exitCode != null) 'exitCode': j.exitCode,
                if (j.progress != null) 'progress': j.progress,
                if (j.error != null) 'error': j.error,
              },
      ];
      return {'count': jobs.length, 'jobs': jobs};
    }),
  ),
  McpToolDef(
    name: 'job_status',
    title: '作业状态',
    desc: '查询通用作业状态与输出（jobId 来自 site_check 等提交类工具）。'
        '沙盒作业请用 sandbox_job',
    inputSchema: mcpSchema(const {
      'jobId': {'type': 'string', 'description': '作业 id'},
      'includeOutput': {'type': 'boolean', 'description': '带输出（默认 true）'},
    }, required: ['jobId']),
    execute: (args, {onProgress}) => mcpJson(() async {
      final job = McpJobs.get(args['jobId']?.toString() ?? '');
      if (job == null) throw StateError('作业不存在或已被清理');
      return job.toJson(
          includeOutput: args['includeOutput']?.toString() != 'false');
    }),
  ),
  McpToolDef(
    name: 'job_cancel',
    title: '取消作业',
    desc: '取消一个运行中的通用作业（协作式停止；已完成作业返回 false）',
    inputSchema: mcpSchema(const {
      'jobId': {'type': 'string', 'description': '作业 id'},
    }, required: ['jobId']),
    control: true,
    destructive: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      final job = McpJobs.get(args['jobId']?.toString() ?? '');
      if (job == null) throw StateError('作业不存在或已被清理');
      final triggered = McpJobs.cancel(job);
      return {
        'jobId': job.id,
        'status': job.status,
        'cancelTriggered': triggered,
      };
    }),
  ),
];

/// 供文档/测试使用：可写设置键清单
List<String> get writableSettingKeys => _settingsWriters.keys.toList();
