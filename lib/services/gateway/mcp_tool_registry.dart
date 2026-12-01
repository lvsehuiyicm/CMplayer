/// MCP 工具注册表（docs/agent/AICHAT-REMOTE-DESIGN.md §4.3、
/// docs/agent/MCP-CAPABILITY-DESIGN.md）。
///
/// 工具声明的**唯一聚合点**，两个消费端从同一份声明生成各自视图：
/// ①MCP server 的 tools/list + tools/call；②未来的语音遥控 L1
/// 工具表。
///
/// 工具**实现**按域拆在 `mcp_tools/` 下（见 `mcp_shared.dart` 顶部导览），
/// 新增工具只改对应域文件，MCP 线同时生效。本文件只负责：
/// 聚合顺序、按名查找、门控（`control=true` 受 `Pref.mcpControlEnabled`）。
///
/// 命名约定（给后来者）：`<域>_<动>`，只读用 `list/get/read`，控制用
/// `set/add/remove/apply`，长任务提交用动词原型（返回 jobId）。
library;

import 'package:ds_player/services/gateway/mcp_tools/control_tools.dart';
import 'package:ds_player/services/gateway/mcp_tools/dev_tools.dart';
import 'package:ds_player/services/gateway/mcp_tools/mcp_shared.dart';
import 'package:ds_player/services/gateway/mcp_tools/media_tools.dart';
import 'package:ds_player/services/gateway/mcp_tools/sandbox_tools.dart';
import 'package:ds_player/services/gateway/mcp_tools/source_admin_tools.dart';
import 'package:ds_player/services/gateway/mcp_tools/source_query_tools.dart';
import 'package:ds_player/services/gateway/mcp_tools/system_tools.dart';
import 'package:ds_player/utils/storage_pref.dart';

// 类型与应用状态转储从共享底座转出，既有 import 点
// 与测试无需改路径
export 'package:ds_player/services/gateway/mcp_tools/mcp_shared.dart'
    show
        McpToolDef,
        McpToolOutput,
        mcpAppDump,
        mcpSchema,
        McpSourcePaths;

abstract final class McpToolRegistry {
  /// 控制类工具总开关关闭时，tools/list 过滤掉 control 工具
  static bool _gated(McpToolDef t) => !t.control || Pref.mcpControlEnabled;

  /// 全部工具（未门控，按域分组顺序即 tools/list 顺序）：
  /// 源查询 → 源管理 → 媒体库 → 系统运维 → 源开发 → 沙盒 → 壳子控制。
  /// **只读域在前**：客户端先看到「能看什么」，再看到「能改什么」。
  static final List<McpToolDef> tools = [
    ...sourceQueryTools,
    ...sourceAdminTools,
    ...mediaTools,
    ...systemTools,
    ...devTools,
    ...sandboxTools,
    ...controlTools,
  ];

  /// 当前可见工具（门控后）——MCP tools/list 用
  static List<McpToolDef> get visibleTools =>
      tools.where(_gated).toList(growable: false);

  /// 按名查找（门控外；call 侧再拦一次）
  static McpToolDef? byName(String name) {
    for (final t in tools) {
      if (t.name == name) return t;
    }
    return null;
  }

  /// 只读工具（无控制开关也能用）——供文档/客户端分组展示
  static List<McpToolDef> get readOnlyTools =>
      visibleTools.where((t) => t.readOnly).toList(growable: false);

  /// 控制工具（受开关门控）——同上
  static List<McpToolDef> get controlToolsVisible =>
      visibleTools.where((t) => t.control).toList(growable: false);

  /// spider 源树根（保留旧公开字段名，测试与工具实现同源直用）
  static String get spiderRoot => McpSourcePaths.root;
  static set spiderRoot(String v) => McpSourcePaths.root = v;

  /// 结构化状态转储（MCP app_dump 工具用）
  static Map<String, dynamic> appDump() => mcpAppDump();
}
