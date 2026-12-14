/// 源开发工具（docs/agent/MCP-CAPABILITY-DESIGN.md §九）。
///
/// 「写源 → 试跑 → 落盘 → 入库」闭环：spider 源树读写 + 任意 drpy3 源草稿
/// 直跑 + JS 求值通道。后来者扩展新引擎（如新的 JS 运行时）时，按同样
/// 形态在这里加 `xxx_run` 工具即可，无需改协议层。
library;

import 'dart:convert';
import 'dart:io';

import 'package:ds_player/pages/lab/lab_sniff_page.dart'
    show LabSniffPageArgs;
import 'package:ds_player/pages/sniff/sniff_runner.dart' show SniffRunner;
import 'package:ds_player/router/app_pages.dart' show Routes;
import 'package:ds_player/services/drpy3/drpy3_service.dart';
import 'package:ds_player/services/gateway/mcp_jobs.dart';
import 'package:ds_player/services/gateway/mcp_tools/mcp_shared.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/pages/web/web_host_controller.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';

/// 源开发工具表
final List<McpToolDef> devTools = [
  McpToolDef(
    name: 'read_source',
    title: '读本地源文件',
    desc: '读本地源目录（/storage/emulated/0/cmplayer pro/spider/ 下 dr3/dr2/js/'
        'hipy/html 各引擎源）。不带 path=递归列出全部源文件（相对路径+'
        '字节数）；带 path=读该文件全文',
    inputSchema: mcpSchema(const {
      'path': {'type': 'string', 'description': 'spider 相对路径（如 dr3/x.js）'},
    }),
    execute: (args, {onProgress}) => mcpJson(() async {
      final rel = args['path']?.toString();
      if (rel == null || rel.isEmpty) {
        return {'root': McpSourcePaths.root, 'files': McpSourcePaths.listFiles()};
      }
      final f = File(McpSourcePaths.resolve(rel));
      if (!f.existsSync()) throw StateError('文件不存在: $rel');
      return {'path': rel, 'bytes': f.lengthSync(), 'content': f.readAsStringSync()};
    }),
  ),
  McpToolDef(
    name: 'write_source',
    title: '写本地源文件',
    desc: '写入/更新本地源文件（spider 树内，如 dr3/我的源.js）。写入 dr3/ '
        '后自动扫描入库——壳子「设置-源管理」立即可见（懒装载：切到该源才'
        '真正加载）。返回 {written, bytes, siteSynced}',
    inputSchema: mcpSchema(const {
      'path': {'type': 'string', 'description': 'spider 相对路径'},
      'content': {'type': 'string', 'description': '文件全文'},
    }, required: ['path', 'content']),
    control: true,
    destructive: false,
    idempotent: false,
    execute: (args, {onProgress}) => mcpJson(() async {
      final path = args['path']?.toString() ?? '';
      final content = args['content']?.toString() ?? '';
      final f = File(McpSourcePaths.resolve(path));
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(content, flush: true);
      var synced = false;
      if (path.startsWith('dr3/') && Get.isRegistered<SiteController>()) {
        try {
          await SiteController.to.syncDrpy3LocalSources();
          synced = true;
        } catch (_) {}
      }
      return {
        'written': f.path,
        'bytes': content.length,
        'siteSynced': synced,
      };
    }),
  ),
  McpToolDef(
    name: 'delete_source',
    title: '删本地源文件',
    desc: '删除 spider 源树内的一个源文件（仅文件，不递归目录）。'
        '**直接删除不进回收站，不可恢复**。删除 dr3/ 内文件后自动扫描入库',
    inputSchema: mcpSchema(const {
      'path': {'type': 'string', 'description': 'spider 相对路径'},
    }, required: ['path']),
    control: true,
    destructive: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      final path = args['path']?.toString() ?? '';
      final f = File(McpSourcePaths.resolve(path));
      if (!f.existsSync()) throw StateError('文件不存在: $path');
      f.deleteSync();
      var synced = false;
      if (path.startsWith('dr3/') && Get.isRegistered<SiteController>()) {
        try {
          await SiteController.to.syncDrpy3LocalSources();
          synced = true;
        } catch (_) {}
      }
      return {'deleted': f.path, 'siteSynced': synced};
    }),
  ),
  McpToolDef(
    name: 'dr3_run',
    title: 'drpy3 源试跑',
    desc: '试跑一个 drpy3 源的指定环节（无需导入壳子）——源开发调试核心工具。'
        'source=源代码全文（草稿直跑）或 path=spider 树内已存在文件（源内相对'
        '资产按其目录解析）。method ∈ home/homeVod/category/search/detail/'
        'play/action；不传 args 用缺省参数（home=[]，category=["1",1,false,'
        '{}]，search=["测试",false,1]，detail=[""]，play=["","",[]]）。'
        '返回结果 JSON（超 8KB 截断）。⚠️ 与播放页共用单例引擎，被占用时排队',
    inputSchema: mcpSchema(const {
      'method': {'type': 'string', 'description': 'home/homeVod/category/search/detail/play/action'},
      'source': {'type': 'string', 'description': '源代码全文（与 path 二选一）'},
      'path': {'type': 'string', 'description': 'spider 相对路径（与 source 二选一）'},
      'args': {'type': 'array', 'description': '覆盖缺省参数（可选）'},
    }, required: ['method']),
    execute: (args, {onProgress}) => mcpJson(() async {
      final method = args['method']?.toString() ?? 'home';
      const defaults = <String, List<dynamic>>{
        'home': [],
        'homeVod': [],
        'category': ['1', 1, false, {}],
        'search': ['测试', false, 1],
        'detail': [''],
        'play': ['', '', <dynamic>[]],
        'action': [''],
      };
      if (!defaults.containsKey(method)) {
        throw StateError(
            '不支持的 method: $method（${defaults.keys.join('/')}）');
      }
      final srcArg = args['source']?.toString();
      final pathArg = args['path']?.toString();
      String code;
      String? localDir;
      if (srcArg != null && srcArg.isNotEmpty) {
        code = srcArg;
      } else if (pathArg != null && pathArg.isNotEmpty) {
        final f = File(McpSourcePaths.resolve(pathArg));
        if (!f.existsSync()) throw StateError('文件不存在: $pathArg');
        code = f.readAsStringSync();
        localDir = f.parent.path;
      } else {
        throw StateError('source 与 path 至少提供一个');
      }
      final av = await Drpy3Service.availability();
      if (!av.usable) throw StateError(av.reason ?? 'drpy3 引擎不可用');
      const key = 'agent_dr3_run'; // 固定隔离 key：反复覆盖不影响业务源
      final callArgs = args['args'] is List
          ? (args['args'] as List).toList()
          : defaults[method]!;
      // 引擎被播放页占用时排队可达 60s：软作业兜窗，超 20s 回 jobId 不丢结果
      return runWithJobSoft(
        kind: 'dr3_run',
        label: 'dr3 $method',
        body: () async {
          await Drpy3Service.loadSource(code, key, localDir: localDir);
          // action 钩子返回 toast 字符串（非 Map 契约）→ callDynamic
          final r = method == 'action'
              ? await Drpy3Service.callDynamic(key, method, callArgs)
              : await Drpy3Service.call(key, method, callArgs);
          var json = jsonEncode(r);
          if (json.length > 8192) {
            json = '${json.substring(0, 8192)}…（截断，总长 ${json.length} 字符）';
          }
          return {'ok': true, 'method': method, 'result': json};
        },
      );
    }),
  ),
  McpToolDef(
    name: 'sniff_url',
    title: '嗅探网页直链',
    desc: '对任意网页做直链嗅探（壳子浏览器内核，等价于实验室「嗅探测试」）。'
        '**两级策略**：mode=auto（默认）先跑后台嗅探（屏外 WebView，用户完全'
        '无感、看不到界面），抓不到再升级到前台嗅探（WebView 显示在壳子前台，'
        '验证码/点播放/手势解锁等由用户自己操作，闭壳自动收尾）。'
        'mode=background 只跑后台；mode=foreground 直接前台。'
        '\n\n**这是一定要作业化的长任务**：立即返回 jobId，用 job_status 轮询'
        '（前台模式会一直 running 直到用户操作完或超时）。后台命中时通常数秒'
        '内 job 就 done',
    inputSchema: mcpSchema(const {
      'url': {
        'type': 'string',
        'description': '要嗅探的网页地址（http/https）',
      },
      'mode': {
        'type': 'string',
        'description': 'auto（默认，后台失败自动升级前台）/ background / foreground',
      },
      'timeoutMs': {
        'type': 'number',
        'description': '后台嗅探超时毫秒（默认取设置值，上限 60000）',
      },
      'foregroundTimeoutSec': {
        'type': 'number',
        'description': '前台嗅探总时限秒（默认 180，上限 600）',
      },
      'headers': {
        'type': 'object',
        'description': '附加请求头（Referer / User-Agent 等，可选）',
      },
    }, required: ['url']),
    control: true,
    idempotent: false,
    execute: (args, {onProgress}) => mcpJson(() async {
      final url = args['url']?.toString().trim() ?? '';
      if (url.isEmpty) throw StateError('url 不能为空');
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        throw StateError('url 必须是完整 http/https 地址');
      }
      final mode = (args['mode']?.toString() ?? 'auto').toLowerCase();
      if (!['auto', 'background', 'foreground'].contains(mode)) {
        throw StateError('mode 仅支持 auto/background/foreground');
      }
      final headers = <String, String>{};
      final rawHeaders = args['headers'];
      if (rawHeaders is Map) {
        rawHeaders.forEach((k, v) {
          if (v != null) headers[k.toString()] = v.toString();
        });
      }
      final bgTimeout = (int.tryParse('${args['timeoutMs']}') ?? Pref.snifferTimeoutMs)
          .clamp(3000, 60000);
      final fgTimeout = (int.tryParse('${args['foregroundTimeoutSec']}') ?? 180)
          .clamp(10, 600);

      McpJob job;
      switch (mode) {
        case 'background':
          job = McpJobs.create('sniff', '嗅探(后台) $url');
        case 'foreground':
          job = McpJobs.create('sniff', '嗅探(前台) $url');
        default:
          job = McpJobs.create('sniff', '嗅探(auto) $url');
      }

      /// 后台嗅探（屏外 WebView，无界面）
      Future<Map<String, dynamic>?> runBackground() async {
        try {
          final outcome = await SniffRunner.webSniff(
            url,
            timeoutMs: bgTimeout,
            autoRetry: false,
            headers: headers,
          );
          if (outcome == null || !outcome.isHit) return null;
          return {
            'hit': true,
            'mode': 'background',
            'url': outcome.url,
            'headers': outcome.headers,
          };
        } catch (e) {
          job.append('后台嗅探异常：$e');
          return null;
        }
      }

      if (mode == 'background') {
        job
          ..phase = '后台嗅探中'
          ..progress = 0.2;
        final r = await runBackground();
        if (r != null) {
          McpJobs.finish(job, result: r);
        } else {
          McpJobs.fail(job, '后台嗅探未捕获到直链');
        }
        return {
          'jobId': job.id,
          'mode': 'background',
          'done': true,
          'hit': r != null,
          'result': r,
        };
      }

      // auto：先后台，失败升级前台
      if (mode == 'auto') {
        job
          ..phase = '后台嗅探中'
          ..progress = 0.1;
        final bg = await runBackground();
        if (bg != null) {
          McpJobs.finish(job, result: bg);
          return {
            'jobId': job.id,
            'mode': 'auto',
            'escalated': false,
            'done': true,
            'hit': true,
            'result': bg,
          };
        }
        job.append('后台未命中，升级前台嗅探（需用户在页面内操作）');
      }

      // 前台：打开受控嗅探页，结果由页面回写作业表
      if (Get.key.currentState == null) {
        McpJobs.fail(job, '路由未就绪，无法打开前台嗅探页');
        throw StateError('路由未就绪（壳子可能未启动完成），稍后重试');
      }
      job
        ..phase = '前台嗅探中（等待用户操作）'
        ..progress = 0.5;
      // 不用 await 路由 future（pop 才完成，会把本工具挂死到用户关闭为止）
      Get.toNamed(
        Routes.labSniff,
        arguments: LabSniffPageArgs(
          url: url,
          jobId: job.id,
          autoClose: true,
          autoTimeoutSec: fgTimeout,
        ),
      );
      return {
        'jobId': job.id,
        'mode': mode,
        'escalated': mode == 'auto',
        'done': false,
        'status': 'running',
        'hint': '前台嗅探页已打开：请用户在页面里过验证码/点播放；'
            '命中后会写回本作业并自动关页。用 job_status 轮询 jobId',
      };
    }),
  ),
  McpToolDef(
    name: 'qjs_eval',
    title: 'QJS 脚本求值',
    desc: '在 QJS 引擎里执行一段 JS 并取回结果（引擎每 eval 新建/销毁，'
        '全局不残留）。返回 {result, log} 或 {error, stack, log}——'
        '验证 so 能力（cheerio/crypto/zlib/GBK 等）与源片段行为的直通口',
    inputSchema: mcpSchema(const {
      'code': {'type': 'string', 'description': 'JS 表达式/脚本全文'},
    }, required: ['code']),
    control: true,
    execute: (args, {onProgress}) => mcpJson(() {
      final code = args['code']?.toString() ?? '';
      if (code.trim().isEmpty) throw StateError('code 不能为空');
      // 引擎冷 spawn + 执行可超 30s 协议窗：软作业兜窗
      return runWithJobSoft(
        kind: 'qjs_eval',
        label: 'qjs eval ${code.length}B',
        body: () async =>
            await QjsRunnerPool.instance.evalScript(code) ??
            {'error': '引擎无返回'},
      );
    }),
  ),
  McpToolDef(
    name: 'web_eval',
    title: 'Web 页面求值',
    desc: '在当前活跃 Web 源页面（WebPane）里执行 JS 并取回结果。'
        'Web 源/booster 调试通道——HTML 内注入按钮等无法注册 UiActions id'
        '的场景走它。支持 await（Promise-aware）',
    inputSchema: mcpSchema(const {
      'code': {'type': 'string', 'description': 'JS 表达式（可含 await）'},
    }, required: ['code']),
    control: true,
    execute: (args, {onProgress}) => mcpJson(() async {
      final js = args['code']?.toString() ?? '';
      if (js.isEmpty) throw StateError('code 不能为空');
      final c = WebHostController.lastController;
      if (c == null) throw StateError('无活跃 Web 页面');
      final r = await c.callAsyncJavaScript(
        functionBody: 'return eval(jsSrc);',
        arguments: {'jsSrc': js},
      );
      return {'result': r?.value};
    }),
  ),
];
