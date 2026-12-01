/// 媒体与内容库读取工具（docs/agent/MCP-CAPABILITY-DESIGN.md §六）。
///
/// 「AI 只能写不能看」的补完面：收藏 / 历史 / 书架 / 电视 / 音乐 / 当前
/// 播放。全部只读，数据源是各 service 的内存态（与 UI 同源），不新增缓存。
library;

import 'package:ds_player/pages/detail/detail_controller.dart';
import 'package:ds_player/pages/live/live_page.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/gateway/mcp_tools/mcp_shared.dart';
import 'package:get/get.dart';

/// 媒体库工具表
final List<McpToolDef> mediaTools = [
  McpToolDef(
    name: 'fav_list',
    title: '收藏列表',
    desc: '收藏列表（片名/源/备注/收藏时间，按时间倒序）',
    inputSchema: mcpSchema(const {
      'limit': {'type': 'number', 'description': '最多条数（默认 50，上限 500）'},
      'siteKey': {'type': 'string', 'description': '只列该源的收藏（可空）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      final limit = (int.tryParse('${args['limit']}') ?? 50).clamp(1, 500);
      final siteKey = args['siteKey']?.toString();
      final favs = Get.isRegistered<FavoriteService>()
          // ignore: invalid_use_of_protected_member
          ? Get.find<FavoriteService>().favorites.value
          : const {};
      final entries = favs.entries
          .where((e) => e.value is Map)
          .map((e) => Map<String, dynamic>.from(e.value as Map))
          .where((m) =>
              siteKey == null ||
              siteKey.isEmpty ||
              (m['site'] as Map?)?['key']?.toString() == siteKey)
          .toList()
        ..sort((a, b) =>
            ((b['time'] as int?) ?? 0).compareTo((a['time'] as int?) ?? 0));
      return {
        'count': entries.length,
        'list': [
          for (final e in entries.take(limit))
            {
              'vodName': e['vodName'],
              'vodId': e['vodId'],
              'siteKey': (e['site'] as Map?)?['key'],
              'remarks': e['vodRemarks'],
              'time': e['time'],
            }
        ],
      };
    }),
  ),
  McpToolDef(
    name: 'history_list',
    title: '观看历史',
    desc: '观看历史（片名/源/线路/集数/进度秒/时长，按时间倒序）',
    inputSchema: mcpSchema(const {
      'limit': {'type': 'number', 'description': '最多条数（默认 50，上限 500）'},
      'siteKey': {'type': 'string', 'description': '只列该源（可空）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      final limit = (int.tryParse('${args['limit']}') ?? 50).clamp(1, 500);
      final siteKey = args['siteKey']?.toString();
      var entries = Get.isRegistered<HistoryService>()
          ? Get.find<HistoryService>().sortedEntries
          : const <MapEntry<String, Map<String, dynamic>>>[];
      if (siteKey != null && siteKey.isNotEmpty) {
        entries = entries
            .where((e) =>
                (e.value['site'] as Map?)?['key']?.toString() == siteKey)
            .toList();
      }
      return {
        'count': entries.length,
        'list': [
          for (final e in entries.take(limit))
            {
              'vodName': e.value['vodName'],
              'vodId': e.value['vodId'],
              'siteKey': (e.value['site'] as Map?)?['key'],
              'remarks': e.value['vodRemarks'],
              'lineIndex': e.value['lineIndex'],
              'episodeIndex': e.value['episodeIndex'],
              'position': e.value['position'],
              'duration': e.value['duration'],
              'time': e.value['time'],
            }
        ],
      };
    }),
  ),
  McpToolDef(
    name: 'playing_now',
    title: '当前播放',
    desc: '当前播放详情（片名/源/线路/集/集 URL/内核/数据态/进度）——'
        '换源/切集/切画质后程序化确认结果用',
    inputSchema: emptySchema,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<DetailController>()) return {'playing': false};
      final d = Get.find<DetailController>();
      final line = d.lines.isEmpty
          ? null
          : d.lines[d.lineIndex.value.clamp(0, d.lines.length - 1)];
      final eps = line?.episodes ?? const [];
      final ei = d.episodeIndex.value;
      final ep = (ei >= 0 && ei < eps.length) ? eps[ei] : null;
      final k = d.player;
      final status = k?.dataStatus.value.name;
      return {
        'playing': status != null,
        'vodName': d.vod.vodName,
        'vodId': d.vod.vodId,
        'site': d.site.name,
        'siteKey': d.site.key,
        'line': line?.name,
        'lineIndex': d.lineIndex.value,
        'lineCount': d.lines.length,
        'episode': ep?.name,
        'episodeIndex': ei,
        'episodeCount': eps.length,
        'episodeUrl': ep?.url,
        'dataStatus': status,
        'position': k?.position.value,
        'duration': k?.duration.value,
        'speed': k?.playbackSpeed,
        'fullScreen': k?.isFullScreen.value,
      };
    }),
  ),
  McpToolDef(
    name: 'live_list',
    title: '电视频道',
    desc: '电视频道表（分组 → 频道 + 备线数 + 台标 + 当前频道标记）。'
        '电视页未加载时返回 loaded=false',
    inputSchema: mcpSchema(const {
      'group': {'type': 'string', 'description': '只看该分组（名称包含，可空）'},
      'limit': {'type': 'number', 'description': '最多频道数（默认 300）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<LiveController>()) {
        return {'loaded': false, 'reason': '电视页未打开'};
      }
      final c = Get.find<LiveController>();
      final groupFilter = args['group']?.toString() ?? '';
      final limit = (int.tryParse('${args['limit']}') ?? 300).clamp(1, 2000);
      final cur = c.currentChannel.value;
      var count = 0;
      final groups = <Map<String, dynamic>>[];
      for (final g in c.groups) {
        if (groupFilter.isNotEmpty && !g.name.contains(groupFilter)) continue;
        final channels = <Map<String, dynamic>>[];
        for (final ch in g.channels) {
          if (count >= limit) break;
          channels.add({
            'name': ch.name,
            'urls': ch.urls.length,
            'currentUrl': ch.currentUrl,
            if (ch.logo.isNotEmpty) 'logo': ch.logo,
            'isCurrent': identical(ch, cur),
            if (ch.epg != null) 'hasEpg': true,
          });
          count++;
        }
        groups.add({'name': g.name, 'channels': channels});
      }
      return {
        'loaded': true,
        'sourceName': c.sourceName,
        'groupCount': c.groups.length,
        'channelCount': count,
        'current': cur == null
            ? null
            : {'name': cur.name, 'url': cur.currentUrl},
        'favorites': c.favChannels,
        'groups': groups,
      };
    }),
  ),
  McpToolDef(
    name: 'live_epg',
    title: '电视节目单',
    desc: '当前（或指定）频道的 EPG 节目表：正在播/下一档/完整列表。'
        '「现在电视上在演什么」用这个（需电视页已加载）',
    inputSchema: mcpSchema(const {
      'channel': {
        'type': 'string',
        'description': '频道名（名称包含匹配；省略 = 当前频道）',
      },
      'limit': {'type': 'number', 'description': '最多节目数（默认 50）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<LiveController>()) {
        return {'loaded': false, 'reason': '电视页未打开'};
      }
      final c = Get.find<LiveController>();
      final want = args['channel']?.toString() ?? '';
      final limit = (int.tryParse('${args['limit']}') ?? 50).clamp(1, 500);
      dynamic target = c.currentChannel.value;
      if (want.isNotEmpty) {
        target = null;
        for (final g in c.groups) {
          for (final ch in g.channels) {
            if (ch.name.contains(want)) {
              target = ch;
              break;
            }
          }
          if (target != null) break;
        }
      }
      if (target == null) {
        return {
          'found': false,
          'reason': want.isEmpty ? '当前无频道' : '未找到频道: $want',
        };
      }
      final epg = target.epg;
      if (epg == null) {
        return {
          'found': true,
          'channel': target.name,
          'hasEpg': false,
          'reason': '该频道无节目单（源未提供 EPG）',
        };
      }
      Map<String, dynamic>? prog(dynamic p) => p == null
          ? null
          : {
              'title': p.title,
              'start': p.start.toIso8601String(),
              'end': p.end.toIso8601String(),
              'range': p.rangeText,
            };
      return {
        'found': true,
        'channel': target.name,
        'hasEpg': true,
        'current': prog(epg.current),
        'next': prog(epg.next),
        'count': epg.programs.length,
        'programs': [
          for (final p in epg.programs.take(limit))
            {
              'title': p.title,
              'range': p.rangeText,
              'isNow': p.isNow,
            }
        ],
      };
    }),
  ),

  // ── 库写入面（控制类）：收藏/历史的精确增删与导入导出 ──

  McpToolDef(
    name: 'fav_remove',
    title: '删除收藏',
    desc: '按 `siteKey:vodId` 精确删除收藏（可批量）。比 fav 动作更适合'
        '「清理若干条收藏」',
    inputSchema: mcpSchema(const {
      'keys': {
        'type': 'array',
        'description': '形如 s1:v1 的键列表（fav_list 的 siteKey + vodId）',
      },
    }, required: ['keys']),
    control: true,
    destructive: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<FavoriteService>()) {
        throw StateError('收藏服务未注册');
      }
      final svc = Get.find<FavoriteService>();
      final keys = [
        for (final k in (args['keys'] as List? ?? const [])) k.toString(),
      ];
      if (keys.isEmpty) throw StateError('keys 不能为空');
      final removed = <String>[];
      for (final k in keys) {
        if (!svc.favorites.containsKey(k)) continue;
        svc.remove(k);
        removed.add(k);
      }
      return {'removed': removed, 'remaining': svc.favorites.length};
    }),
  ),
  McpToolDef(
    name: 'fav_export',
    title: '导出收藏',
    desc: '导出全部收藏为 JSON 字符串（可原样交给 fav_import 或写文件备份）',
    inputSchema: emptySchema,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<FavoriteService>()) {
        throw StateError('收藏服务未注册');
      }
      // ignore: invalid_use_of_protected_member
      return Get.find<FavoriteService>().exportJson();    }),
  ),
  McpToolDef(
    name: 'fav_import',
    title: '导入收藏',
    desc: '导入 fav_export 产出的 JSON（合并写入，同键覆盖）。返回导入条数',
    inputSchema: mcpSchema(const {
      'content': {'type': 'string', 'description': 'favorites JSON 全文'},
    }, required: ['content']),
    control: true,
    idempotent: false,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<FavoriteService>()) {
        throw StateError('收藏服务未注册');
      }
      final n = Get.find<FavoriteService>()
          .importJson(args['content']?.toString() ?? '');
      return {'imported': n};
    }),
  ),
  McpToolDef(
    name: 'history_remove',
    title: '删除历史',
    desc: '按 `siteKey:vodId` 精确删除观看历史（可批量；有删除墓碑防'
        '播放中回写复活）',
    inputSchema: mcpSchema(const {
      'keys': {'type': 'array', 'description': '形如 s1:v1 的键列表'},
    }, required: ['keys']),
    control: true,
    destructive: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<HistoryService>()) {
        throw StateError('历史服务未注册');
      }
      final svc = Get.find<HistoryService>();
      final keys = [
        for (final k in (args['keys'] as List? ?? const [])) k.toString(),
      ];
      if (keys.isEmpty) throw StateError('keys 不能为空');
      for (final k in keys) {
        svc.remove(k);
      }
      return {
        'removed': keys,
        'remaining': svc.sortedEntries.length,
      };
    }),
  ),
  McpToolDef(
    name: 'history_clear',
    title: '清空历史',
    desc: '清空全部观看历史（同步作废历史备份快照，防下次启动整箱复活）',
    inputSchema: emptySchema,
    control: true,
    destructive: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      if (!Get.isRegistered<HistoryService>()) {
        throw StateError('历史服务未注册');
      }
      await Get.find<HistoryService>().clear();
      return {'cleared': true};
    }),
  ),
];

