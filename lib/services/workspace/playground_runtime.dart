import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io';

import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/node_fuse_bypass.dart';
import 'package:ds_player/services/binary_plugin/one_shot_runner.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/services/workspace/run_log_buffer.dart';
import 'package:ds_player/services/workspace/workspace_service.dart';

/// 编程调试四通道分发（docs/plugin/PLAYGROUND-DESIGN.md §四/§十二.3）。
///
/// 单飞行互斥在 controller（_running 标志），不在本层。onLine 由调用方
/// 提供并 append 进 RunLogBuffer；qjs/py 为完成后批量回调（引擎模型
/// 决定），php/node 为真流式——如实展示不伪装。
enum PlaygroundRuntimeId { auto, qjs, node, php, py, pybin, sh }

class PlaygroundRunResult {
  final bool success;
  final bool timedOut;
  final int? exitCode; // php/node 有；qjs/py 无
  final String? result; // qjs 最后表达式 / py `_result`（repr 后）
  final String? error;
  final Duration elapsed;

  const PlaygroundRunResult({
    required this.success,
    this.timedOut = false,
    this.exitCode,
    this.result,
    this.error,
    required this.elapsed,
  });
}

/// 各运行时可用性探测（复用现行统一口径，§三）：
/// qjs = resolveLibPath（Drpy3Service.availability 同闸，Stage 5b 起内置，
/// 无停用开关）；py = isInstalled + 存储授权；php/node = binary runtime 插件已装。
abstract final class PlaygroundAvailability {
  static Future<bool> qjs() async =>
      await QjsPluginManager.instance.resolveLibPath() != null;

  static Future<bool> py() async =>
      await PyPluginManager.isInstalled() &&
      await PyPluginManager.hasStoragePermission();

  /// Python 3.12 binary 运行时插件（name='python'，pyRuntime.pythonBin
  /// 是包内真解释器）：已装且二进制文件在即可用
  static Future<bool> pybin() async =>
      await PlaygroundRuntime._pythonCommand() != null;

  static Future<bool> php() => _hasRuntime('php');

  static Future<bool> node() => _hasRuntime('nodejs');

  static Future<bool> _hasRuntime(String id) async {
    try {
      return (await BinaryPluginManager.scan()).any(
        // 双形态互认（Android nodejs / PC win 包 nodejs-win）
        (i) => i.isRuntime && BinaryPluginInfo.matchesRuntimeRole(i.name, id),
      );
    } catch (_) {
      return false;
    }
  }
}

abstract final class PlaygroundRuntime {
  /// auto 解析纯核心（单测覆盖）：按语言给出具体档位；[reason] 非 null =
  /// 不可用引导文案（与目录层级无关，后缀判定在 WorkspaceService.langOf）。
  /// py 双引擎：chaquopy 优先（base.spider + pip 源生态），binary 运行时
  /// 兜底（快、原生 argv，但无源生态依赖）。
  static (PlaygroundRuntimeId, String?) resolveAuto(
    String lang, {
    required bool qjsOk,
    required bool nodeOk,
    required bool phpOk,
    required bool pyOk,
    bool pyBinOk = false,
  }) {
    switch (lang) {
      case 'py':
        if (pyOk) return (PlaygroundRuntimeId.py, null);
        if (pyBinOk) return (PlaygroundRuntimeId.pybin, null);
        return (
          PlaygroundRuntimeId.py,
          '未安装 Python 引擎插件 / Python 运行时插件 → 去插件中心安装'
        );
      case 'php':
        return (
          PlaygroundRuntimeId.php,
          phpOk ? null : '未安装 PHP 运行时插件 → 去插件中心安装'
        );
      case 'js':
        if (qjsOk) return (PlaygroundRuntimeId.qjs, null);
        if (nodeOk) return (PlaygroundRuntimeId.node, null);
        return (
          PlaygroundRuntimeId.qjs,
          '未安装/已停用 QJS 引擎插件，且 Node.js 运行时未安装 → 可在「插件」页处理'
        );
    }
    return (PlaygroundRuntimeId.qjs, '未知语言：$lang');
  }

  /// 主入口：[id] 必须已是具体档位（auto 在调用前经 [resolveAuto] 解析）。
  /// [onLine] 收到的是带前缀的最终展示文本。[args] = 终端带参执行的用户
  /// 参数（普通「运行」恒空表，但 qjs/py 的 argv 注入恒做——两入口行为
  /// 一致，脚本可无条件读 process.argv / sys.argv）。
  static Future<PlaygroundRunResult> runPlaygroundFile({
    required String absPath,
    required PlaygroundRuntimeId id,
    required void Function(RunLogLevel, String) onLine,
    List<String> args = const [],
  }) async {
    final sw = Stopwatch()..start();
    switch (id) {
      case PlaygroundRuntimeId.qjs:
        return _runQjs(absPath, sw, onLine, args);
      case PlaygroundRuntimeId.php:
        return _runOneShot(
          pluginId: 'php',
          binaryFallback: 'bin/php',
          absPath: absPath,
          fuseBypass: false,
          args: args,
          sw: sw,
          onLine: onLine,
        );
      case PlaygroundRuntimeId.node:
        return _runOneShot(
          pluginId: 'nodejs',
          binaryFallback: 'bin/node24-arm64',
          absPath: absPath,
          fuseBypass: true,
          args: args,
          sw: sw,
          onLine: onLine,
        );
      case PlaygroundRuntimeId.py:
        return _runPy(absPath, sw, onLine, args);
      case PlaygroundRuntimeId.pybin:
        return _runOneShot(
          pluginId: 'python',
          binaryFallback: '',
          absPath: absPath,
          fuseBypass: false,
          usePythonBin: true,
          args: args,
          sw: sw,
          onLine: onLine,
        );
      case PlaygroundRuntimeId.sh:
        return PlaygroundRunResult(
          success: false,
          error: '内部错误：shell 通道不走 runPlaygroundFile（runShell 独立入口）',
          elapsed: sw.elapsed,
        );
      case PlaygroundRuntimeId.auto:
        return PlaygroundRunResult(
          success: false,
          error: '内部错误：auto 未解析',
          elapsed: sw.elapsed,
        );
    }
  }

  /// shell 回落通道（终端方案 A，2026-10-03 拍板）：未知命令交
  /// `/system/bin/sh -c`——管道/重定向/&& 由 sh 原生承接，toybox 工具链
  /// 可用；仅 Android（桌面另套 shell，冻结条款不做）。工作目录 =
  /// 终端的 cd 内建维护的持久 cwd。停止/超时与 php/node 同为 OneShotRunner。
  static Future<PlaygroundRunResult> runShell({
    required String raw,
    required String workingDirectory,
    required void Function(RunLogLevel, String) onLine,
  }) async {
    final r = await OneShotRunner.run(
      executable: '/system/bin/sh',
      args: ['-c', raw],
      workingDirectory: workingDirectory,
      onLine: (line, isStderr) => onLine(
          isStderr ? RunLogLevel.err : RunLogLevel.out,
          isStderr ? '[stderr] $line' : '[stdout] $line'),
    );
    if (r.timedOut) {
      onLine(RunLogLevel.err, '✗ 超时');
      return PlaygroundRunResult(
          success: false, timedOut: true, elapsed: r.elapsed);
    }
    return PlaygroundRunResult(
        success: r.exitCode == 0, exitCode: r.exitCode, elapsed: r.elapsed);
  }

  // ============ qjs 通道（evalScript，60s 硬超时内含）============

  static Future<PlaygroundRunResult> _runQjs(
    String absPath,
    Stopwatch sw,
    void Function(RunLogLevel, String) onLine,
    List<String> args,
  ) async {
    String code;
    try {
      code = await File(absPath).readAsString();
    } catch (e) {
      onLine(RunLogLevel.err, '✗ 读文件失败：$e');
      return PlaygroundRunResult(
          success: false, error: '$e', elapsed: sw.elapsed);
    }
    try {
      final r = await QjsRunnerPool.instance
          .evalScript('${qjsArgvPrelude(absPath, args)}$code');
      // log 形态兼容：eval worker 实际回传 String（StringBuffer.toString，
      // qjs_worker.dart answer），设计稿的 List 形态留兼容
      final log = r?['log'];
      if (log is List) {
        for (final l in log) {
          onLine(RunLogLevel.out, '[console] $l');
        }
      } else if (log is String && log.trim().isNotEmpty) {
        // 引擎 sink 每行自带 [log] 标记：剥掉后逐行统一 [console] 前缀
        //（多行文本一次 onLine，调用方 appendBulk 拆行）
        final lines = log.trimRight().split('\n').map((l) {
          final t = l.startsWith('[log] ') ? l.substring(5) : l;
          return '[console] $t';
        });
        onLine(RunLogLevel.out, lines.join('\n'));
      }
      final err = r?['error']?.toString();
      if (err != null && err.isNotEmpty) {
        onLine(RunLogLevel.err, '[error] $err');
        final stack = r?['stack']?.toString();
        if (stack != null && stack.isNotEmpty) {
          onLine(RunLogLevel.err, stack);
        }
        return PlaygroundRunResult(
            success: false, error: err, elapsed: sw.elapsed);
      }
      final result = r?['result']?.toString();
      if (result != null && result != 'undefined') {
        onLine(RunLogLevel.result, '⇒ $result');
      }
      return PlaygroundRunResult(
          success: true, result: result, elapsed: sw.elapsed);
    } on QjsException catch (e) {
      final msg = e.message;
      final timedOut = msg.contains('超时');
      onLine(RunLogLevel.err, '✗ $msg');
      return PlaygroundRunResult(
          success: false, timedOut: timedOut, error: msg, elapsed: sw.elapsed);
    }
  }

  // ============ php / node 通道（OneShotRunner）============

  static Future<PlaygroundRunResult> _runOneShot({
    required String pluginId,
    required String binaryFallback,
    required String absPath,
    required bool fuseBypass,
    bool usePythonBin = false,
    required List<String> args,
    required Stopwatch sw,
    required void Function(RunLogLevel, String) onLine,
  }) async {
    List<String> leading = const [];
    String? exe;
    if (usePythonBin) {
      // musl 动态链接二进制必须经自带 ld-musl 加载器 exec（ELF interp 指向
      // /lib/... Android 上不存在，直接 exec python3.12 报 ENOENT——插件
      // py.sh 同款 `ld-musl python3.12 "$@"`）
      final cmd = await _pythonCommand();
      if (cmd == null) {
        const guide = '未安装运行时插件 → 去插件中心安装';
        onLine(RunLogLevel.err, '✗ $guide');
        return PlaygroundRunResult(
            success: false, error: guide, elapsed: sw.elapsed);
      }
      exe = cmd[0];
      leading = cmd.sublist(1);
    } else {
      exe = await _runtimeBinary(pluginId, binaryFallback);
    }
    if (exe == null) {
      const guide = '未安装运行时插件 → 去插件中心安装';
      onLine(RunLogLevel.err, '✗ $guide');
      return PlaygroundRunResult(
          success: false, error: guide, elapsed: sw.elapsed);
    }
    var args2 = <String>[...leading, absPath, ...args];
    if (fuseBypass) {
      // node 必须套 FUSE 绕行（sdcard 入口逐段 realpath 必挂，§四·B）
      final roots = await ServiceManager.resolveRoots();
      args2 = await NodeFuseBypass.rewriteArgs(args2, sdcardRoot: roots.sdcard);
    }
    final r = await OneShotRunner.run(
      executable: exe,
      args: args2,
      workingDirectory: File(absPath).parent.path,
      onLine: (line, isStderr) => onLine(
          isStderr ? RunLogLevel.err : RunLogLevel.out,
          isStderr ? '[stderr] $line' : '[stdout] $line'),
    );
    if (r.timedOut) {
      onLine(RunLogLevel.err, '✗ 超时');
      return PlaygroundRunResult(
          success: false, timedOut: true, elapsed: r.elapsed);
    }
    return PlaygroundRunResult(
        success: r.exitCode == 0, exitCode: r.exitCode, elapsed: r.elapsed);
  }

  /// runtime 插件二进制解析（scan 声明优先，兜底名；缺失返回 null）
  static Future<String?> _runtimeBinary(
      String pluginId, String binaryFallback) async {
    try {
      // 实体名双形态互认（win 包 nodejs-win/php-win）；目录按实体名解析
      final info = (await BinaryPluginManager.scan())
          .where((i) => i.isRuntime &&
              BinaryPluginInfo.matchesRuntimeRole(i.name, pluginId))
          .firstOrNull;
      if (info == null) return null;
      final dir = await BinaryPluginManager.pluginDir(info.name);
      // 当前平台键解析（PC-PLUGIN-DESIGN §4.6-1，原 resolveBinary('android')
      // 硬编码收敛）
      final rel = info.resolveBinaryForCurrentPlatform();
      final candidates = [
        if (rel != null) '${dir.path}/bin/$rel',
        if (binaryFallback.isNotEmpty) '${dir.path}/$binaryFallback',
      ];
      for (final p in candidates) {
        if (File(p).existsSync()) return p;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Python 运行时插件的启动命令头。Android musl 形态：pyRuntime.pythonBin
  /// = 包内真解释器，必须经自带加载器（binaries.android = ld-musl）exec——
  /// ELF interp 指向 /lib/... 在 Android 不存在，直接 exec python3.12 报
  /// ENOENT；返回 `[loader, python]`（有加载器）或 `[python]`（静态链接兜底）。
  /// win32 形态：binaries.win32 = bin/python.exe 本体直跑，无 loader 段
  ///（PC-PLUGIN-DESIGN §4.4/§4.6-1）。null = 不可用。
  static Future<List<String>?> _pythonCommand() async {
    try {
      // 实体名双形态互认（win 包 python-win）；目录按实体名解析
      final info = (await BinaryPluginManager.scan())
          .where((i) => i.isRuntime &&
              BinaryPluginInfo.matchesRuntimeRole(i.name, 'python'))
          .firstOrNull;
      if (info == null) return null;
      final dir = await BinaryPluginManager.pluginDir(info.name);
      if (BinaryPluginInfo.platformKey() == 'win32') {
        final rel = info.resolveBinary('win32');
        if (rel == null || rel.isEmpty) return null;
        final py = File('${dir.path}/bin/$rel');
        return py.existsSync() ? [py.path] : null;
      }
      final bin = info.pyBin;
      if (bin.isEmpty) return null;
      final py = File('${dir.path}/$bin');
      if (!py.existsSync()) return null;
      final loaderRel = info.resolveBinary('android');
      if (loaderRel != null && loaderRel.isNotEmpty) {
        final loader = File('${dir.path}/bin/$loaderRel');
        if (loader.existsSync()) return [loader.path, py.path];
      }
      return [py.path];
    } catch (_) {
      return null;
    }
  }

  // ============ py 通道（execCode fd 通道，超时重启插件进程）============

  static Future<PlaygroundRunResult> _runPy(
    String absPath,
    Stopwatch sw,
    void Function(RunLogLevel, String) onLine,
    List<String> args,
  ) async {
    // 预检可读（权限错误提前暴露）；正文由插件端 wrapper 经 open 读
    try {
      await File(absPath).readAsString();
    } catch (e) {
      onLine(RunLogLevel.err, '✗ 读文件失败：$e');
      return PlaygroundRunResult(
          success: false, error: '$e', elapsed: sw.elapsed);
    }
    try {
      final r = await PyPluginManager.execCode(
        fileName: absPath.split('/').last,
        code: pyArgvWrapper(absPath, args),
        workDir: File(absPath).parent.path,
      );
      // 多行文本一次 onLine：调用方（controller）以 appendBulk 承接——
      // 拆行 + 5000 行限流都在 buffer 层（§十二.2 双层防线）
      if (r.stdout.isNotEmpty) {
        onLine(RunLogLevel.out,
            [for (final l in r.stdout.split('\n')) '[stdout] $l'].join('\n'));
      }
      if (r.stderr.isNotEmpty) {
        onLine(RunLogLevel.err,
            [for (final l in r.stderr.split('\n')) '[stderr] $l'].join('\n'));
      }
      if (!r.success) {
        if (r.error != null) onLine(RunLogLevel.err, '[error] ${r.error}');
        if (r.traceback != null && r.traceback!.isNotEmpty) {
          onLine(RunLogLevel.err, r.traceback!);
        }
        return PlaygroundRunResult(
            success: false, error: r.error, elapsed: sw.elapsed);
      }
      final result = r.result;
      if (result != null && result != 'None') {
        onLine(RunLogLevel.result, '⇒ $result');
      }
      return PlaygroundRunResult(
          success: true, result: result, elapsed: sw.elapsed);
    } on TimeoutException catch (e) {
      onLine(RunLogLevel.err, '✗ ${e.message}');
      onLine(RunLogLevel.system, '※ 已重启 Python 插件进程（中断 py 的唯一可靠手段）');
      onLine(RunLogLevel.system, '※ 期间其它 py 源调用短暂不可用，稍后自动恢复');
      return PlaygroundRunResult(
          success: false, timedOut: true, error: e.message, elapsed: sw.elapsed);
    } on PyPluginException catch (e) {
      onLine(RunLogLevel.err, '✗ ${e.message}');
      return PlaygroundRunResult(
          success: false, error: e.message, elapsed: sw.elapsed);
    }
  }

  // ============ 终端 argv 注入（qjs/py 本体侧包装，零插件改动）============

  /// qjs 脚本头注入：process.argv（node 兼容形态）+ scriptArgs（纯参数）。
  /// globalThis 赋值而非 var 声明——用户代码同名声明遮蔽即可，不冲突。
  static String qjsArgvPrelude(String absPath, List<String> args) {
    final argv = jsonEncode(['qjs', absPath, ...args]);
    return 'globalThis.process = globalThis.process || { argv: $argv };\n'
        'globalThis.scriptArgs = ${jsonEncode(args)};\n';
  }

  /// py 包装：设 sys.argv 后以 __main__ 语义 exec 文件正文。globals()
  /// 透传 = `_result` 约定落回 exec_code 读得到的 globs（⇒ 行不失效）；
  /// jsonEncode 产物直接内嵌（JSON 字面量 Python 全兼容，天然防注入）。
  static String pyArgvWrapper(String absPath, List<String> args) {
    final p = jsonEncode(absPath);
    final argv = jsonEncode([absPath, ...args]);
    return 'import sys as __ds_sys\n'
        '__ds_sys.argv = $argv\n'
        '__ds_src = open($p, encoding="utf-8").read()\n'
        'exec(compile(__ds_src, $p, "exec"), globals())\n'
        'del __ds_sys, __ds_src\n';
  }
}

// ============ 终端命令解析（控制台「终端」tab，纯函数单测覆盖）============

/// 一条解析成功的终端执行命令
class TerminalCommand {
  final String lang; // py / js / php
  final String fileRel; // 工作区相对路径（原样 token；存在性/白名单校验在调用侧）
  final List<String> args;

  const TerminalCommand({
    required this.lang,
    required this.fileRel,
    required this.args,
  });
}

/// 终端输入解析：`<解释器别名> <工作区文件> [参数...]`；内建 help / clear /
/// cd。别名 python|py→py、node|js→js、php→php；文件后缀必须与解释器匹配。
/// **未知命令回落 shell**（方案 A 拍板）：解释器+文件的合法形态已全部拦截，
/// 走到「未知命令」的输入即 shell 意图（ls/cat x.py/…），整条交 sh -c。
({TerminalCommand? cmd, String? builtin, String? error, String? shell})
    parseTerminalCommand(String raw) {
  final tokens = splitQuotedTokens(raw);
  if (tokens.isEmpty) {
    return (cmd: null, builtin: null, error: null, shell: null);
  }
  switch (tokens.first.toLowerCase()) {
    case 'help':
      return (cmd: null, builtin: 'help', error: null, shell: null);
    case 'clear':
      return (cmd: null, builtin: 'clear', error: null, shell: null);
    case 'cd':
      return (cmd: null, builtin: 'cd', error: null, shell: null);
  }
  const aliases = {
    'python': 'py',
    'py': 'py',
    'node': 'js',
    'js': 'js',
    'php': 'php',
  };
  final lang = aliases[tokens.first.toLowerCase()];
  if (lang == null) {
    return (cmd: null, builtin: null, error: null, shell: raw);
  }
  if (tokens.length < 2) {
    return (
      cmd: null,
      builtin: null,
      error: '缺少文件：${tokens.first} 后接工作区文件，如 ${_terminalExampleOf(lang)}',
      shell: null,
    );
  }
  final file = tokens[1];
  if (WorkspaceService.langOf(file) != lang) {
    return (
      cmd: null,
      builtin: null,
      error: '「$file」后缀与解释器不符——${tokens.first} 跑 ${_terminalExampleOf(lang)}',
      shell: null,
    );
  }
  return (
    cmd: TerminalCommand(lang: lang, fileRel: file, args: tokens.sublist(2)),
    builtin: null,
    error: null,
    shell: null,
  );
}

/// cd 目标归一（纯函数）：[cwd] 为当前目录（''=工作区根），[arg] 为 cd 参数；
/// posix 语义拼接归一，允许 `..` 上跳但不得越出根（`cd ..` 在根 = null），
/// 绝对参数从根算。返回归一相对路径（''=根）。
String? resolveCdTarget(String cwd, String arg) {
  final a = arg.replaceAll('\\', '/').trim();
  final combined =
      a.startsWith('/') ? a : (cwd.isEmpty ? a : '${cwd.replaceAll('\\', '/')}/$a');
  final segs = <String>[];
  for (final s in combined.split('/')) {
    if (s.isEmpty || s == '.') continue;
    if (s == '..') {
      if (segs.isEmpty) return null; // 已在根，无处可上
      segs.removeLast();
      continue;
    }
    segs.add(s);
  }
  return segs.join('/');
}

String _terminalExampleOf(String lang) => switch (lang) {
      'py' => 'py/hello.py',
      'js' => 'js/hello.js',
      _ => 'php/hello.php',
    };

/// 引号感知切分：成对单/双引号内的空白不切分（剥引号），`""` 产出空参数；
/// 未闭合引号宽容处理（按普通字符收尾）。终端参数如 "hello world" 的
/// 正确性依赖此处（splitArgs 是纯空白切分，会把带引号参数拆碎）。
List<String> splitQuotedTokens(String s) {
  final out = <String>[];
  final cur = StringBuffer();
  var quoted = false; // 当前 token 由引号开启（允许产出空 token）
  String? quote;
  void flush() {
    if (quoted || cur.isNotEmpty) {
      out.add(cur.toString());
      cur.clear();
      quoted = false;
    }
  }

  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (quote != null) {
      if (c == quote) {
        quote = null;
      } else {
        cur.write(c);
      }
      continue;
    }
    if (c == '\'' || c == '"') {
      quote = c;
      quoted = true;
      continue;
    }
    if (c.trim().isEmpty) {
      flush();
      continue;
    }
    cur.write(c);
  }
  flush();
  return out;
}
