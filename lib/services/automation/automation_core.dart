import 'package:ds_player/services/automation/debug_automation.dart';

/// 自动化动作共享层（docs/agent/AICHAT-REMOTE-DESIGN.md §4.1、
/// docs/ui/VOICE-REMOTE-DESIGN.md §3.1 三线共享重构点）。
///
/// **改分发层不改动作实现**：全部动作实现仍住在 DebugAutomation.handle 的
/// 大 switch（约 65 个顶层 action）里，本类是它的进程内消费口——
/// DebugAutomation 的 MethodChannel/broadcast receiver、MCP `app_action`、
/// AgentRuntime 工具面、未来的语音遥控四端共同消费此入口，动作行为
/// 天然一致（换源/切集/切台语义只有一份）。
///
/// 回执语义：`ActionResult.message` = 动作的 _toast 文本（与真机屏显/
/// logcat 一致，业务成败语义在文本里，如「未找到源: x」）；`ok` 只表达
/// 执行链路未抛异常（Get.find 未注册、序号 parse 越界等），调用方
/// （LLM/MCP 客户端）应读 message 自行判断并重试/换路。
abstract final class AutomationCore {
  /// 动作串行链（评审 P2-2 根修）：`lastResult` 是静态单槽（handle 前清空、
  /// 动作中 _toast 写入、完成后读取），两动作交叠时后发者会读走先发者的
  /// 回执（AI 多客户端并发真实存在）。串行排队后回执不再串扰，且与真机
  /// UI 操作语义一致（同一时刻只应有一个 UI 动作在执行）。_doHandle 永不
  /// 抛，链恒恢复；MCP 侧 30s 工具超时兜底「极端挂起堵队列」的用户体验面
  static Future<void> _chain = Future.value();

  static Future<ActionResult> handle(String? action, String? arg) {
    final next = _chain.then((_) => _doHandle(action, arg));
    _chain = next.then<void>((_) {}, onError: (_) {});
    return next;
  }

  static Future<ActionResult> _doHandle(String? action, String? arg) async {
    if (action == null || action.isEmpty) {
      return const ActionResult(false, 'action 不能为空');
    }
    try {
      await DebugAutomation.handle(action, arg);
      return ActionResult(
          true, DebugAutomation.lastResult ?? '已执行 $action（无文本回执）',
          data: DebugAutomation.lastData);
    } catch (e) {
      return ActionResult(
          false, '执行 $action 失败: $e（页面/controller 可能未就绪）');
    }
  }

  /// 动作清单文档（进 MCP `app_action` 工具描述与 AgentRuntime system
  /// prompt——与 debug_automation.dart 的动作注册表对账由
  /// test/automation_catalog_test.dart **双向**守护：catalog 声明了不存在的
  /// 动作、或实际动作漏登记，任一方向都红灯；每行 `- name` 只写一个动作）。
  static const String actionCatalog = '''
壳子自动化动作清单（action [arg]）——导航与页面：
- tab <0首页/1点播/2电视/3搜索/4插件/5我的>   切 tab（非数字=label 包含唯一匹配自定义 tab）
- tabcfg <tab> [on|off]          底栏常驻开关：home/vod/live/search/agent/lab，省略开关=翻转
- labtab [on|off]                切实验室 tab；on/off 开关常驻（默认开）
- homesource [follow|custom|status]  首页内容源模式
- factoryreset yes               恢复出厂：UI 偏好重置、用户配置保留（须显式 yes）
- nav <页面>                     路由跳转：settings[:0-4]/favorite/history/plugins/pysources/customtabs/backup-center/source-check/site-trash/workspace/lab/sandbox/shell-t4/folder/child-lock/push
- play [序号]                    进点播列表第 n 项详情并自动播放（默认 0）
- search <关键词>                切搜索 tab 并直接发起搜索
- vodopen <siteKey,vodId>        直开任意源任意影片详情（逗号分隔，与收藏/历史入口同构）
- folder <名称片段>              当前列表找首个 folder 条目并进目录页
- category <序号>                切点播分类（0=推荐，i>0=classes[i-1]）
- subload <路径>                 按设备本地路径装载并激活字幕（TV 无 SAF 通道）
源与配置：
- site <名称或序号>              切换规则源（纯数字=序号，否则名称包含匹配）
- sitecfg <接口URL>              添加接口配置并激活
- homesite <名称>                设置首页默认源（无参=恢复跟随点播）
- live <URL>                     配置并启用电视地址（重进电视页生效）
- parseseed <JSON>               灌入解析器种子
- danmaku_base <baseURL>         弹幕接口注入（空串重置官方）
- theme light|system|dark        主题模式（color:<索引> 同动作切主题色）
- kernel exo|mpv|ijk             切播放内核
- hwrender 0|1                   硬件直渲开关（重进播放页生效）
- tvkb 0|1                       TV 键盘语义调试开关
播放控制（详情/播放页）：
- ep <序号>                      跳第 n 集（0 起，按播放序列）
- lastep                         跳真最后一集
- line <序号>                    切线路（0 起）
- quality <序号>                 切画质（0 起）
- seekend                        seek 至片尾-2s 并恢复播放
- speed <倍速>                   倍速（如 2.0）
- repeat 0|1|2|3                 循环模式（0停止/1顺序/2列表循环/3单集循环）
- fs                             进全屏（走真实全屏路由）
- parserui                       打开解析器切换面板（UI 验收；面板内用 parser.item.N / parser.manage）
- binge                          进刷剧模式（竖屏视频源；形态不支持回 unsupported 原因）
- pip                            画中画
- danmu                          弹幕开关
- fixad on|off                   m3u8 智能去广告开关（空=toggle；在播保进度重载）
- fav                            收藏/取消收藏当前片
- controls                       唤出播放控制栏（控制栏 3s 自动隐藏，点控件前先唤起）
电视（电视页已加载时）：
- channel <名称或序号>           切台（按名包含/纯数字序号）
- source <序号>                  当前频道切源（1 起）
插件与市场：
- install <zip/apk 绝对路径>     插件包导入（binary 导入链路，免 FilePicker）
- plugininstall <zip/apk 路径>   装本地插件包（PluginCenter 完整导入链）
- binplug status|start|stop|restart   binary 插件服务控制（首个扫描插件）
- mktinstall <条目id>            安装市场条目（官方 install 链）
- marketadd <索引URL/路径>       添加市场来源（含拉取验证与失败回滚）
- marketdel <id>                 删除市场来源
- marketrefresh                  重拉全部启用市场 + 本地探测
py/qjs 引擎：
- py <名称片段>                  切 py 源（缺省取第一个 py 源）
- pyseed                         以 app 身份在本地源目录种测试源
- pysync                         重新扫描本地 py 源目录（无种子副作用）
- pywrite on|off                 py 写入守卫开关（on=全放行/off=audit，缺省=翻转）
- pykeepalive 0|1                py 抗杀保活开关
- pystate                        py 引擎状态转储（回执含结构化 data）
- pydeps list|install:<spec>|uninstall:<包名>   py 依赖管理
- pydepsui                       打开「依赖管理」弹层
- qjs start|ping|crash|stat      :qjs 引擎进程隔离验证
- qjsipc on|off                  QJS 进程隔离灰度开关（空=查询）
服务：
- svc <服务id> start|stop|restart|autostart   进程服务控制
- services list|stopall|start:<名>|stop:<名>|status:<名>|del:<名>   服务查询与控制（list 回执含结构化 data）
实验室 / Web 源 / 沙盒：
- sandbox <shell 命令>           实验室 Linux 沙盒命令直通（输出走 logcat）
- sourcecheck [并发]             一键全量源检测（分钟级长任务，进度走 logcat）
- srcaction <arg>                当前源 action 通道直驱（返回走 logcat）
- webapi <web://url 或 file://xx.html>   Web 源快捷配置
- webfs                          Web 全屏开关（无参=toggle）
- webautofs [on|off]             当前 Web 源「默认全屏打开」（无参=toggle）
- webeval <JS>                   最近活跃 WebPane 页面 JS 求值（结果走 logcat）
- wineval <JS>                   Web 多开窗口 JS 求值（结果走 logcat）
- prowebeval <JS>                服务端托管 Pro 页面 JS 求值（open 版已移除，占位回执）
- saf                            SAF 选目录链调试（PathPicker 授权回显）
- safdoc                         SAF 选文件链调试（与选本地配置同通道）
- childlock on|off               童锁开关（仅影响 Pref，空=关闭）
- lock on|off                    童锁旁路（off 关锁进 shell / on 恢复开锁）
系统：
- back                           返回
- reload                         刷新点播列表
- exit                           退出 app
- assetcheck                     内置加密资产包自检（7 项解密结果，调试用）
- dump                           状态转储（logcat [DSDEBUG]）
- tap <UiActions id>             按语义 id 点击自绘控件（配合 list 查询）
- list                           logcat 列出当前全部可点 id
- log on|off|export|dump|stress  悬浮日志
- logpull                        内存日志缓冲导出到 sdcard
- license status|key:<码>          Pro 授权运维（release 只开这两项；device/off 仅 debug）
调试动作（自测/验收通道）：
- agent_open                     切壳内 AI tab（未开启时自动开启）
- agent_send <文本>              向 AI 助手输入框注入文本并派发
- agent_eval <JS>                AI 页 WebView 注入 JS（结果进 LogBus）
- agent_interrupt                打断当前 Agent 循环
- agent_cfg <JSON>               AI 助手 LLM 配置注入（baseUrl/apiKey/model）
- perf start|stop                帧时间采样（debug-only，p50/p95 到 logcat）
- qjsstress <并发[:key片段]>     qjs 引擎并发压测（崩溃极限测量）
- actiontest <推送内容>          push 推送链路模拟（直链/网盘/cctv:// 等）
''';
}

/// 自动化动作执行结果。ok = 执行链路未抛异常；message = 与真机 toast/
/// logcat 一致的回执文本（业务成败在文本里）。[data] = 可选结构化结果
///（B4/M4：查询类动作写入——services/pystate 等；null 时 toJson 省略，
/// 既有测试契约 {'ok','message'} 不变）。
class ActionResult {
  final bool ok;
  final String message;
  final Map<String, dynamic>? data;
  const ActionResult(this.ok, this.message, {this.data});

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'message': message,
        // ignore: use_null_aware_elements
        if (data != null) 'data': data,
      };
}
