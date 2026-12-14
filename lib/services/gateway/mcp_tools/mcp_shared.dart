/// MCP 工具共享底座（docs/agent/MCP-CAPABILITY-DESIGN.md §二）。
///
/// 这里只放**与域无关**的东西：工具声明模型、JSON 入参 schema 助手、
/// 输出包装、spider 源树路径沙箱、壳子状态转储。具体工具按域分文件：
/// - `source_query_tools.dart`  源内容查询（只读）
/// - `source_admin_tools.dart`  源配置管理（控制类）
/// - `media_tools.dart`         收藏/历史/电视/音乐/书架/当前播放（只读）
/// - `system_tools.dart`        市场/服务/设置/日志/备份/投屏/作业（混合）
/// - `dev_tools.dart`           本地源文件读写 + dr3 试跑（源开发）
/// - `sandbox_tools.dart`       实验室 Linux 沙盒
/// - `control_tools.dart`       壳子自动化动作/语义点击/状态/截图
///
/// **新增工具只改对应域文件**，MCP 与内置 AI 助手两线自动同时生效
///（`McpToolRegistry` 是唯一聚合点）。
library;

import 'dart:async' show TimeoutException;
import 'dart:convert';
import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/detail/detail_controller.dart';
import 'package:ds_player/pages/shell/shell_page.dart';
import 'package:ds_player/pages/vod/vod_controller.dart';
import 'package:ds_player/services/gateway/mcp_jobs.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';

/// 工具执行输出：content 数组（text/image 混排）+ isError。
/// MCP 侧直接作为 tools/call 的 result；AgentRuntime 侧 text 部分拼成
/// tool result 字符串（图片对 OpenAI 兼容中转不可靠，见 §六.4）。
class McpToolOutput {
  final List<Map<String, dynamic>> content;
  final bool isError;
  McpToolOutput.text(String text, {this.isError = false})
      : content = [
          {'type': 'text', 'text': text},
        ];
  McpToolOutput(this.content, {this.isError = false});
}

/// 工具定义 + 执行闭包。`control=true` 的工具受 MCP 控制开关门控。
///
/// [title] 短标题（中文，UI/客户端展示）；[readOnly] / [destructive] /
/// [idempotent] 映射到 MCP 标准 `annotations`，让客户端/AI 在调用前就能
/// 判断读写与风险（协议基线 2025-06-18 的 Tool.annotations）。
class McpToolDef {
  final String name;
  final String title;
  final String desc;
  final Map<String, dynamic> inputSchema;
  final bool control;
  final bool readOnly;
  final bool destructive;
  final bool idempotent;
  final Future<McpToolOutput> Function(
    Map<String, dynamic> args, {
    void Function(double progress, String message)? onProgress,
  }) execute;

  const McpToolDef({
    required this.name,
    required this.desc,
    required this.inputSchema,
    required this.execute,
    this.title = '',
    this.control = false,
    bool? readOnly,
    this.destructive = false,
    this.idempotent = true,
  }) : readOnly = readOnly ?? !control;

  Map<String, dynamic> toDeclaration() => {
        'name': name,
        'description': desc,
        'inputSchema': inputSchema,
        if (title.isNotEmpty) 'title': title,
        'annotations': {
          'readOnlyHint': readOnly,
          if (!readOnly) 'destructiveHint': destructive,
          'idempotentHint': idempotent,
        },
      };
}

// ============ schema 助手 ============

/// 入参 schema：`mcpSchema({'siteKey': 'string', 'pg': {'type': 'number',
/// 'description': '页码'}})`——值可以是类型串（简写）或完整属性对象。
Map<String, dynamic> mcpSchema(
  Map<String, Object?> props, {
  List<String> required = const [],
}) =>
    {
      'type': 'object',
      'properties': {
        for (final e in props.entries) e.key: _propSchema(e.value),
      },
      if (required.isNotEmpty) 'required': required,
    };

Map<String, dynamic> _propSchema(Object? v) {
  if (v is String) return {'type': v};
  if (v is Map) {
    return {for (final e in v.entries) e.key.toString(): e.value};
  }
  return {'type': 'string'};
}

/// 无参工具 schema（tools/list 里必须是合法 object）
Map<String, dynamic> get emptySchema => mcpSchema(const {});

/// 执行体 → JSON 文本输出。返回 String 时原样输出（源侧纯文本回执），
/// 其余 JSON 编码。
Future<McpToolOutput> mcpJson(Future<Object?> Function() body) async {
  final r = await body();
  return McpToolOutput.text(r is String ? r : jsonEncode(r));
}

// ============ 通用取数助手 ============

/// 列表条目的极简投影（源列表类工具统一口径）
List<Map<String, dynamic>> vodListJson(List<T4Vod> list) => list
    .map((v) => {
          'vod_id': v.vodId,
          'vod_name': v.vodName,
          if (v.vodRemarks.isNotEmpty) 'vod_remarks': v.vodRemarks,
        })
    .toList();

/// 分类列表投影
List<Map<String, dynamic>> categoryListJson(List<T4Category> list) => list
    .map((c) => {'type_id': c.typeId, 'type_name': c.name})
    .toList();

/// 筛选元数据投影：`{tid: [{key,name,options:[{value,label}]}]}`。
/// 用户明确诉求的「源的筛选分类」读取面（2026-10-18）；空表恒输出 `{}`。
Map<String, dynamic> filtersJson(Map<String, List<T4FilterGroup>> filters) => {
      for (final e in filters.entries)
        e.key: [
          for (final g in e.value)
            {
              'key': g.key,
              'name': g.name,
              'options': [
                for (final o in g.options) {'value': o.value, 'label': o.label},
              ],
            }
        ],
    };

/// 线路/选集投影（详情页消费的解析结果，AI「打开第 N 集」需要集 URL）
List<Map<String, dynamic>> linesJson(List<T4PlayLine> lines) => [
      for (var i = 0; i < lines.length; i++)
        {
          'index': i,
          'name': lines[i].name,
          'episodes': [
            for (var j = 0; j < lines[i].episodes.length; j++)
              {
                'index': j,
                'name': lines[i].episodes[j].name,
                'url': lines[i].episodes[j].url,
              }
          ],
        }
    ];

/// 源分派：查无此源抛 StateError（MCP tools/call 外层统一转 isError）。
/// 与 UI 同路径——qjs/py/drpy3/cms/http 全走 T4Client 单一入口。
T4Client mcpClientOf(Map<String, dynamic> args) {
  final siteKey = args['siteKey']?.toString() ?? '';
  final site = SiteController.to.byKey(siteKey);
  if (site == null) throw StateError('site not found: $siteKey');
  return T4Client(site);
}

/// 简单并发窗口（顺序无关的只读扇出）：不让聚合搜索把设备打爆。
/// 入参元素与产出元素可以是不同类型（[I] → [O]）。
Future<List<O>> mapPool<I, O>(
  List<I> items,
  Future<O> Function(I item) fn, {
  required int concurrency,
}) async {
  final out = <O>[];
  var cursor = 0;
  Future<void> worker() async {
    while (cursor < items.length) {
      final i = cursor++;
      out.add(await fn(items[i]));
    }
  }

  final n = concurrency.clamp(1, items.isEmpty ? 1 : items.length);
  await Future.wait([for (var i = 0; i < n; i++) worker()]);
  return out;
}

// ============ 等待式作业（MCP 30s 窗口友好） ============

/// 在响应窗口内等结果，超窗自动转作业轮询。
///
/// 返回 `{done:true, result:...}` 或 `{jobId, status:'running', waitedMs}`
/// ——调用方（AI/客户端）拿到前者直接用，拿到后者按 `job_status` 轮询。
/// 任务本体照常跑完并写进作业表，**不会因超窗被取消**。
Future<Map<String, dynamic>> runWithJobWait({
  required String kind,
  required String label,
  required Future<Map<String, dynamic>> Function() body,
  int waitSec = 20,
}) async {
  final job = McpJobs.create(kind, label);
  // 未捕获异常不能被「超窗转作业」路径吞掉（用户仍可用 job_status 看到 failed）
  final fut = _runJobBody(job, body)..ignore();
  try {
    final result = await fut.timeout(Duration(seconds: waitSec));
    return {'done': true, 'jobId': job.id, 'result': result};
  } on TimeoutException {
    return {
      'done': false,
      'jobId': job.id,
      'status': job.status,
      'waitedMs': waitSec * 1000,
      'hint': '任务仍在执行，用 job_status 轮询 jobId',
    };
  }
}

/// 作业体包装：完成/失败写回作业表后原样抛出（供 [runWithJobWait] 复用）
Future<Map<String, dynamic>> _runJobBody(
  McpJob job,
  Future<Map<String, dynamic>> Function() body,
) async {
  try {
    final result = await body();
    McpJobs.finish(job, result: result);
    return result;
  } catch (e) {
    McpJobs.fail(job, '$e');
    rethrow;
  }
}

/// 软作业等待（保留原返回形态）：窗内完成直接返回 [body] 的结果对象
/// （调用方合约不变）；超窗返回 `{ok:false, pending:true, jobId, ...}`，
/// 任务继续跑完并可用 `job_status` 取结果。
///
/// 与 [runWithJobWait] 的区别：那个是"提交即作业"（结果包一层），本函数
/// 给**既有工具补窗**用——`dr3_run` / `qjs_eval` 这类可能排队或慢执行、
/// 原本撞 30s 协议超时会丢结果的通道。
Future<Object?> runWithJobSoft({
  required String kind,
  required String label,
  required Future<Object?> Function() body,
  int waitSec = 20,
}) async {
  final job = McpJobs.create(kind, label);
  final fut = () async {
    try {
      final result = await body();
      McpJobs.finish(job, result: {'result': result});
      return result;
    } catch (e) {
      McpJobs.fail(job, '$e');
      rethrow;
    }
  }()
    ..ignore();
  try {
    return await fut.timeout(Duration(seconds: waitSec));
  } on TimeoutException {
    return {
      'ok': false,
      'pending': true,
      'jobId': job.id,
      'hint': '执行未在 ${waitSec}s 内返回，任务仍在跑；用 job_status 取结果',
    };
  }
}

// ============ spider 源树（本地源文件沙箱） ============

/// spider 源树根（dr3/dr2/js/hipy/html 等本地源目录的公共父目录）。
/// 生产恒此路径；测试主机无该路径，单测临时指向临时目录后还原。
/// **调用方必须经 [resolveSpiderPath] 解析**，禁止自行拼路径。
abstract final class McpSourcePaths {
  static String root = '/storage/emulated/0/cmplayer pro/spider';

  /// 相对路径 → spider 树内绝对路径；逐段校验防穿越（`..`、点段、
  /// 反斜杠、隐藏文件一律拒绝）。
  static String resolve(String rel) {
    final segs = rel.split('/').where((s) => s.isNotEmpty).toList();
    if (segs.isEmpty) throw StateError('空路径');
    for (final s in segs) {
      if (s == '..' || s == '.' || s.contains(r'\') || s.startsWith('.')) {
        throw StateError('非法路径段: $s');
      }
    }
    return [root, ...segs].join('/');
  }

  /// 源树内全部可读源文件（相对路径 + 字节数，统一 `/` 分隔——Windows
  /// 桌面反斜杠会被 [resolve] 拒收，读写回环会断）。
  static List<Map<String, Object?>> listFiles() {
    final dir = Directory(root);
    if (!dir.existsSync()) return const [];
    final files = <Map<String, Object?>>[];
    for (final f in dir.listSync(recursive: true, followLinks: false)) {
      if (f is! File) continue;
      final lower = f.path.toLowerCase();
      if (!['.js', '.py', '.json', '.txt', '.html', '.htm']
          .any(lower.endsWith)) {
        continue;
      }
      files.add({
        'path': f.path.substring(root.length + 1).replaceAll(r'\', '/'),
        'bytes': f.lengthSync(),
      });
    }
    files.sort((a, b) => '${a['path']}'.compareTo('${b['path']}'));
    return files;
  }
}

// ============ 壳子状态转储 ============

/// 结构化状态转储（取数口径对齐 debug_automation 的 dump + 控件 id）。
/// 诊断面：任何 controller 未注册/字段不可读一律 null，永不抛。
/// 公开给 AgentRuntime 状态注入（每轮请求附当前壳子状态摘要）。
Map<String, dynamic> mcpAppDump() {
  T? pick<T>() => Get.isRegistered<T>() ? Get.find<T>() : null;
  final shell = pick<ShellController>();
  final vod = pick<VodController>();
  final detail = pick<DetailController>();
  return {
    'route': Get.currentRoute,
    'tab': shell?.index.value,
    'uiForm': Pref.uiForm.name,
    'tv': PlatformUtils.isTv,
    'kernel': Pref.playerKernel.name,
    'hwRender': Pref.hwRender,
    'currentSite': SiteController.to.current.value?.name,
    'vodList': vod?.list.length,
    'classes': vod?.classes.length,
    'lines': detail?.lines.length,
    'episode': detail?.episodeIndex.value,
    'dataStatus': detail?.player?.dataStatus.value.name,
    'uiIds': UiActions.ids,
  };
}
