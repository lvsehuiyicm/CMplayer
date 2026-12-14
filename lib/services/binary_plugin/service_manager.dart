import 'dart:async';
import 'dart:collection';
import 'dart:convert'
    show jsonDecode, JsonEncoder, LineSplitter, Utf8Decoder, utf8;
import 'dart:io';

import 'package:collection/collection.dart' show MapEquality;

import 'package:ds_player/services/infra/asset_pack.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/node_fuse_bypass.dart';
import 'package:ds_player/services/infra/port_reaper.dart'
    show PortReaper;
import 'package:ds_player/services/log/log_record.dart';
import 'package:ds_player/services/binary_plugin/service_model.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:path_provider/path_provider.dart';

/// 用户自定义进程服务运行时（docs/plugin/SERVICES-DESIGN.md §3.3）：
/// 单例静态管理器，复用 binary 插件的进程底座口径（Process.start 不经
/// shell / PID / 探活 / 日志环形缓冲），配置来源从包内 plugin.json 换成
/// 用户服务仓库（Hive setting box，显示顺序即数组顺序）。
///
/// 生命周期策略（§四）：
/// · autoStart：网关启动钩子逐个拉起，失败不阻塞（列表标红）；
/// · keepAlive：常驻前台服务承载，app 划掉后台进程存活，下次打开经
///   PID 复验（adoptOrphans）显示运行中；非 keepAlive 服务孤儿进程在
///   加载时清杀（「跟 app 共存」边界）。
abstract final class ServiceManager {
  static const _repoKey = 'servicesRepo';

  /// 服务仓库（显示顺序 = 列表顺序）；改动后 [save] 落盘
  static final List<ServiceConfig> _repo = [];
  static bool _loaded = false;

  static final _handles = <String, _ServiceHandle>{};
  static final _events = StreamController<BinaryPluginEvent>.broadcast();

  /// 全部事件广播（UI 订阅刷新卡片；事件类型复用 binary 的）
  static Stream<BinaryPluginEvent> get stream => _events.stream;

  static List<ServiceConfig> get all => List.unmodifiable(_repo);
  static ServiceConfig? byId(String id) =>
      _repo.where((c) => c.id == id).firstOrNull;
  static ServiceConfig? byName(String name) =>
      _repo.where((c) => c.name == name).firstOrNull;
  static bool get isLoaded => _loaded;

  static Set<String> get _names => {for (final c in _repo) c.name};

  // ============ 仓库 CRUD ============

  /// 加载仓库 + 孤儿进程处置（幂等；网关启动与服务页进入都会调）
  static Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = GStorage.setting.get(_repoKey)?.toString();
      if (raw != null && raw.isNotEmpty) {
        final v = _jsonList(raw);
        if (v != null) {
          _repo
            ..clear()
            ..addAll(v);
        }
      }
    } catch (e) {
      debugPrint('[services] repo load failed: $e');
    }
    _migrateDrpysPythonPath();
    await _migrateWinRuntimePlaceholders();
    await adoptOrphans();
  }

  /// 还原备份后重载仓库（BACKUP-AUDIT-2026-10-15 链 A 根修）：一次性守卫
  /// `_loaded` 会把还原写入 box 的新配置挡在内存外，而后续 save 用旧内存
  /// 覆盖 box = 数据真丢。复位守卫 → 清内存仓库与陈旧句柄（还原前置已
  /// stopAll，句柄 proc 均空）→ 重跑 ensureLoaded（迁移 + 孤儿 PID 复验）
  static Future<void> reloadFromBox() async {
    _loaded = false;
    _repo.clear();
    _handles.clear();
    await ensureLoaded();
  }

  /// 存量 drpys 服务补 PYTHON_PATH（2026-10-04 迁移，幂等）：预设当年只
  /// 注入了 PHP_PATH，drpy-node 的 getPythonPath 找不到变量落回默认
  /// python3（Android 无此命令）→ hipy 守护进程恒「当前环境不支持Python」。
  /// 指向 py.sh wrapper（musl python 不可被 node 直连 exec，见 python 运行时
  /// 插件）；py.sh 不存在时由 python 插件安装时写入（installFromEntries）。
  static void _migrateDrpysPythonPath() {
    var changed = false;
    for (var i = 0; i < _repo.length; i++) {
      final c = _repo[i];
      if (c.name.toLowerCase() != 'drpys' ||
          // executable 前缀双形态（Android nodejs / PC win 包 nodejs-win）
          !(c.executable.startsWith('__plugin:nodejs__/') ||
              c.executable.startsWith('__plugin:nodejs-win__/')) ||
          c.env.containsKey('PYTHON_PATH')) {
        continue;
      }
      _repo[i] = ServiceConfig(
        id: c.id,
        name: c.name,
        executable: c.executable,
        params: c.params,
        workDir: c.workDir,
        // hipy 守护进程解释器（daemonManager.getPythonPath 只认
        // PYTHON_PATH）：Android 指 py.sh wrapper（musl ELF 不可被 node
        // 直连 exec）；win32 指 python-win 包 python.exe 本体直跑
        //（PC-PLUGIN-DESIGN §4.6-1 同款分叉）
        env: {
          ...c.env,
          'PYTHON_PATH': BinaryPluginInfo.platformKey() == 'win32'
              ? '__plugin:python-win__/bin/python.exe'
              : '__plugin:python__/bin/py.sh',
        },
        pidFile: c.pidFile,
        autoStart: c.autoStart,
        keepAlive: c.keepAlive,
        healthType: c.healthType,
        healthPath: c.healthPath,
        healthPort: c.healthPort,
        portField: c.portField,
        desc: c.desc,
      );
      changed = true;
      debugPrint('[services] migrated drpys: +PYTHON_PATH=py.sh');
    }
    if (changed) save();
  }

  static void save() {
    try {
      GStorage.setting.put(
        _repoKey,
        const JsonEncoder().convert([for (final c in _repo) c.toJson()]),
      );
    } catch (e) {
      debugPrint('[services] repo save failed: $e');
    }
  }

  /// 存量桌面预设占位符包名迁移（2026-10-10 实锤，幂等）：早期 PC 构建的
  /// 预设/表单引用用 Android 包名（`__plugin:nodejs__`/`php__`/`python__`），
  /// 而 win 市场包实体名带 -win 后缀——占位符展开到不存在的插件目录，
  /// 服务必报「可执行文件不存在」。win32 平台 + 旧形态引用 + 该运行时
  /// 未装无后缀实体（装了 -win 包）时，把可执行/参数/工作目录/env 里的
  /// 三种旧前缀替换为 -win 形态
  static Future<void> _migrateWinRuntimePlaceholders() async {
    if (BinaryPluginInfo.platformKey() != 'win32') return;
    final names = (await BinaryPluginManager.scan())
        .map((i) => i.name)
        .toSet();
    // 无后缀实体真实存在（Android 形态包）则不动——保守只迁「无后缀缺失、
    // -win 在装」的场景
    const legacy = ['nodejs', 'php', 'python'];
    final toMigrate = <String, String>{
      for (final role in legacy)
        if (!names.contains(role) && names.contains('$role-win'))
          '__plugin:${role}__/': '__plugin:$role-win__/',
    };
    if (toMigrate.isEmpty) return;
    String migrate(String raw) {
      var s = raw;
      for (final e in toMigrate.entries) {
        s = s.replaceAll(e.key, e.value);
      }
      return s;
    }

    var changed = false;
    for (var i = 0; i < _repo.length; i++) {
      final c = _repo[i];
      final migrated = ServiceConfig(
        id: c.id,
        name: c.name,
        executable: migrate(c.executable),
        params: migrate(c.params),
        workDir: migrate(c.workDir),
        env: {
          for (final e in c.env.entries) e.key: migrate(e.value),
        },
        pidFile: c.pidFile,
        autoStart: c.autoStart,
        keepAlive: c.keepAlive,
        healthType: c.healthType,
        healthPath: c.healthPath,
        healthPort: c.healthPort,
        portField: c.portField,
        desc: c.desc,
      );
      if (migrated.executable != c.executable ||
          migrated.params != c.params ||
          migrated.workDir != c.workDir ||
          !const MapEquality().equals(migrated.env, c.env)) {
        _repo[i] = migrated;
        changed = true;
        debugPrint('[services] migrated win placeholders: ${c.name}');
      }
    }
    if (changed) save();
  }

  /// 服务数上限（2026-10-13 用户拍板 8→20：通知聚合与内存按现设备余量
  /// 放宽；横幅「共 N/max」同源引用）
  static const int maxServices = 20;

  /// 新增；重名抛错（表单先校验，此处兜底）。上限见 [maxServices]
  static void add(ServiceConfig c) {
    if (_repo.length >= maxServices) {
      throw '服务已达上限（$maxServices 个），请先删除不需要的服务';
    }
    if (_names.contains(c.name)) throw '服务「${c.name}」已存在';
    _repo.add(c);
    save();
    _emit(c, 'status', '已添加');
  }

  static void update(ServiceConfig c) {
    final i = _repo.indexWhere((x) => x.id == c.id);
    if (i < 0) throw '服务不存在';
    if (_names.contains(c.name) && byId(c.id)!.name != c.name) {
      throw '服务「${c.name}」已存在';
    }
    _repo[i] = c;
    save();
    _emit(c, 'status', '已更新');
  }

  /// 删除（运行中先由调用方 stop）；pid 文件一并清理
  static Future<void> remove(String id) async {
    final c = byId(id);
    _repo.removeWhere((x) => x.id == id);
    save();
    final h = _handles.remove(id);
    var pf = h?.pidFile;
    pf ??= c == null ? null : await _expandFirst(c.pidFile);
    if (pf != null) {
      try {
        final f = File(pf);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {
        // 清理性删除失败可静默：残留 pid 文件会被下次 start 的补杀自愈消化
      }
    }
    if (c != null) _emit(c, 'status', '已删除');
  }

  /// 复制（重名自动 -副本 序号）
  static ServiceConfig duplicate(String id) {
    final c = byId(id)!;
    final copy = c.withNewIdentity(
        newName: dedupeCopyName(c.name, _names..remove(c.name)));
    add(copy);
    return copy;
  }

  /// 长按拖动排序持久化（ReorderableListView.onReorderItem 口径：newIndex
  /// 已扣除被拖项）
  static void reorder(int oldIndex, int newIndex) {
    final c = _repo.removeAt(oldIndex);
    _repo.insert(newIndex.clamp(0, _repo.length), c);
    save();
  }

  // ============ 状态查询 ============

  static _ServiceHandle _handleOf(String id) =>
      _handles.putIfAbsent(id, () => _ServiceHandle(id));

  static BinaryPluginStatus statusOf(String id) =>
      _handles[id]?.status ?? BinaryPluginStatus.stopped;

  /// 服务卡 loading 判定：本次 starting 是否用户主动触发（autoStart 冷
  /// 启动拉起不渲染 loading）
  static bool userInitiatedOf(String id) =>
      _handles[id]?.userInitiated ?? false;

  static int? pidOf(String id) => _handles[id]?.pid;

  static int? portOf(String id) => _handles[id]?.port;

  static String? lastErrorOf(String id) => _handles[id]?.lastError;

  static int get runningCount => _handles.values
      .where((h) =>
          h.status == BinaryPluginStatus.running ||
          h.status == BinaryPluginStatus.unhealthy)
      .length;

  /// 配置端口清单（PortReaper 对账/快捷清理用，2026-09-27）：非 stopped
  /// 的排除——自己管理中（运行中/收养中/starting）的端口占用是合法态，
  /// 绝不可当异常清杀（keepAlive 收养语义依赖此过滤）。
  /// [includeRunning] = true 供「强杀全部」取全集（含运行中端口，2026-10-13）
  static List<({String kind, String name, int port})>
      configuredPorts({bool includeRunning = false}) {
    final out = <({String kind, String name, int port})>[];
    for (final c in _repo) {
      if (!includeRunning && statusOf(c.id) != BinaryPluginStatus.stopped) {
        continue;
      }
      final port = c.resolvePort();
      if (port != null) out.add((kind: 'service', name: c.name, port: port));
    }
    return out;
  }

  /// 内存环形日志快照（≤500 行，带时间戳前缀）
  static List<String> logsOf(String id) =>
      List.unmodifiable(_handleOf(id).logs);

  static void clearLogs(String id) => _handleOf(id).logs.clear();

  // ============ 启动编排（§3.3）============

  /// 启动：展开占位符 → 依赖/文件/端口检查 → Process.start（env merge
  /// 系统环境之上）→ PID 落文件 → 探活。失败抛异常（文案用户可读）。
  static Future<void> start(String id, {bool userInitiated = false}) async {
    final c = byId(id);
    if (c == null) throw '服务不存在';
    final h = _handleOf(id);
    if (h.status == BinaryPluginStatus.starting ||
        h.status == BinaryPluginStatus.running) {
      throw '服务已在运行';
    }
    // 仅主动启动场景服务卡渲染 loading；autoStartAll 冷启动链路默认 false
    h.userInitiated = userInitiated;
    final roots = await resolveRoots();
    final plan = ServiceLaunchPlan.build(
      c,
      roots,
      installedPlugins: await installedPluginNames(),
    );
    await _rewriteNodeFuseEntry(plan, roots);
    if (!File(plan.exec).existsSync()) {
      throw '可执行文件不存在：${plan.exec}';
    }
    if (plan.workDir.isNotEmpty && !Directory(plan.workDir).existsSync()) {
      throw '工作目录不存在：${plan.workDir}';
    }
    final port = plan.port;
    if (port != null && await BinaryPluginManager.portBusy(port)) {
      // <1024 为特权端口：非 root 的 Android 进程 bind 必 EACCES，
      // portBusy 无法区分「真占用」与「特权拒绝」，这里按端口值细分提示
      if (port < 1024) {
        throw '端口 $port 低于 1024，Android 非特权进程无法绑定，请改用 1024 以上的端口';
      }
      // 自愈：上次 stop 超时未确认死亡的残留进程先补杀再复验（2026-09-19）
      await _killStaleBeforeStart(h);
      if (await BinaryPluginManager.portBusy(port)) {
        // 二次自愈（2026-10-13 沙盒实锤）：外部孤儿占端口——proot 服务
        // 的 tracee 在宿主被杀后孤儿化继续 LISTEN（无 pid 文件对应，
        // _killStaleBeforeStart 兜不到）。reaper 单端口清杀（属主校验
        // 同 uid）后复验，清掉即继续起
        final r = await PortReaper.reap([
          (kind: 'service', name: c.name, port: port),
        ]);
        debugPrint('[services] start 自愈 reap: $r');
        if (await BinaryPluginManager.portBusy(port)) {
          throw '端口 $port 已被占用，请修改探活端口或释放端口后重试';
        }
      }
    }
    await BinaryPluginManager.ensureExecutable(plan.exec);

    final workDir = plan.workDir.isEmpty ? null : plan.workDir;
    h
      ..status = BinaryPluginStatus.starting
      ..lastError = null
      ..port = port
      ..pidFile = plan.pidFile
      ..manualStop = false;
    Process proc;
    try {
      _log(h, '[start] spawn ${plan.exec} ${c.params}'.trim());
      _emit(c, 'start', 'spawn ${plan.exec}');
      proc = await Process.start(
        plan.exec,
        plan.args,
        workingDirectory: workDir,
        environment: plan.env,
        // merge 到系统 env 之上（不清空 PATH，动态库加载器等系统工具可用，§3.3）
        includeParentEnvironment: true,
      );
    } catch (e) {
      // 置 starting 之后任何一步抛异常都必须回滚，否则服务永久卡
      // starting、后续 start 恒报「服务已在运行」（svc id 短于 8 位时
      // 日志镜像 substring 越界实锤踩过）
      h
        ..status = BinaryPluginStatus.stopped
        ..lastError = '$e';
      _log(h, '[error] spawn failed: $e');
      _emit(c, 'error', '$e');
      rethrow;
    }
    h
      ..proc = proc
      ..pid = proc.pid;
    _log(h, '[proc] pid=${proc.pid}');
    await _writePidFile(h, proc.pid);

    proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) => _log(h, line));
    proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) => _log(h, line));

    unawaited(proc.exitCode.then((code) {
      h
        ..proc = null
        ..pid = null;
      final next = (h.manualStop || code == 0)
          ? BinaryPluginStatus.stopped
          : BinaryPluginStatus.crashed;
      if (next == BinaryPluginStatus.crashed) h.lastError = '退出码 $code';
      h.status = next;
      _log(h, '[proc] exited ($code)');
      _emit(c, 'exit', '进程退出（$code）');
      _deletePidFile(h);
      _syncForegroundService();
    }));

    // 探活：http/tcp 最多 6 轮（0.5s + 5×3s ≈ 15.5s）；未配置 → 1s 存活
    // 即 running。探活超时不杀进程（unhealthy 语义，§3.3）
    if (c.hasHealthCheck) {
      var healthy = false;
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(
            Duration(milliseconds: i == 0 ? 500 : 3000));
        if (h.manualStop || h.pid == null) break;
        healthy = await BinaryPluginManager.probeHealth(
          type: c.healthType!,
          path: c.healthPath,
          port: port ?? 0,
        );
        _log(h,
            '[health] ${c.healthType} 127.0.0.1:${port ?? '-'}${c.healthPath} → ${healthy ? 'OK' : 'no'}');
        if (healthy) break;
      }
      if (h.pid == null) return; // 探活期间已退出（exit 回调已定状态）
      h.status = healthy
          ? BinaryPluginStatus.running
          : BinaryPluginStatus.unhealthy;
    } else {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (h.pid == null) return;
      h.status = BinaryPluginStatus.running;
    }
    _log(h, '[state] ${h.status.name}${port != null ? ' · port $port' : ''}');
    _emit(c, 'status', binaryStatusText(h.status));
    _syncForegroundService();
  }

  /// 停止：内存句柄 SIGTERM 3s 宽限 → SIGKILL；外部收养（PID 复验）走
  /// PID 文件杀。keepAlive 服务停止后同步降级前台服务通知。
  static Future<void> stop(String id) async {
    final c = byId(id);
    final h = _handles[id];
    if (h == null || (h.proc == null && h.pid == null)) {
      if (h != null && h.status != BinaryPluginStatus.stopped) {
        h.status = BinaryPluginStatus.stopped;
        if (c != null) _emit(c, 'status', binaryStatusText(h.status));
      }
      return;
    }
    h.manualStop = true;
    final proc = h.proc;
    int? pid = h.pid;
    var confirmed = false;
    if (proc != null) {
      // 先快照子孙（父死后 ppid 挂 init 扫不到）：proot 沙盒服务的 tracee、
      // node worker——SIGKILL 父进程时内核 detach/孤儿化子孙继续占端口
      //（proot --kill-on-exit 是用户态逻辑，被 SIGKILL 时没机会跑，实锤）
      final kids = PortReaper.descendantPids(proc.pid);
      proc.kill();
      try {
        await proc.exitCode.timeout(const Duration(seconds: 3));
        confirmed = true;
      } on TimeoutException {
        proc.kill(ProcessSignal.sigkill);
        try {
          await proc.exitCode.timeout(const Duration(seconds: 2));
          confirmed = true;
        } catch (_) {
          // SIGKILL 后等待 exitCode 超时/失败：按 kill 已发乐观放行，
          // 死亡复验由 pid 复验与 start 侧补杀兜底
        }
      } catch (_) {
        // 等待 exitCode 抛非超时异常（进程已死句柄失效）：视为已停止
        confirmed = true;
      }
      await PortReaper.killDescendants(kids);
    } else if (pid != null) {
      // 外部收养进程：无 exitCode 可等，轮询判死（桌面 tasklist 兜底，
      // PC-PLUGIN-DESIGN §4.6-3）
      Process.killPid(pid, ProcessSignal.sigterm);
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!await _pidAliveAsync(pid)) break;
      }
      if (await _pidAliveAsync(pid)) Process.killPid(pid, ProcessSignal.sigkill);
      // SIGKILL 后必须等死亡确认（2026-09-19：此前发完即置 stopped，
      // 进程卡 D 状态时端口仍被占，下次 start 撞「端口已被占用」）
      for (var i = 0;
          i < 6 && await _pidAliveAsync(pid);
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      confirmed = !await _pidAliveAsync(pid);
    }
    if (!confirmed) {
      // 进程未确认死亡：保留 proc/pid 与 pid 文件、状态不动（可重试 stop；
      // start 侧 _killStaleBeforeStart 有补杀自愈），绝不假报已停
      _log(h, '[proc] stop 超时：进程未退出，保留句柄待重试');
      if (c != null) _emit(c, 'error', '停止超时：进程未退出，请稍后重试');
      return;
    }
    h
      ..proc = null
      ..pid = null
      ..status = BinaryPluginStatus.stopped;
    _log(h, '[proc] stopped');
    _deletePidFile(h);
    if (c != null) _emit(c, 'status', binaryStatusText(h.status));
    _syncForegroundService();
  }

  /// start 前残留自愈：上次 stop 超时未确认死亡的进程，内存句柄仍在则对
  /// proc 补 SIGKILL；仅剩 pid 文件（收养场景）则校验进程属主后补杀
  static Future<void> _killStaleBeforeStart(_ServiceHandle h) async {
    final proc = h.proc;
    if (proc != null) {
      final kids = PortReaper.descendantPids(proc.pid);
      proc.kill(ProcessSignal.sigkill);
      try {
        await proc.exitCode.timeout(const Duration(seconds: 2));
      } catch (_) {
        // 残留进程补杀后等待 exitCode 超时：SIGKILL 已发，死亡确认交给
        // pid 复验，无需在此阻塞
      }
      await PortReaper.killDescendants(kids);
      h
        ..proc = null
        ..pid = null;
      _deletePidFile(h);
      _log(h, '[start] 残留进程已补杀（上次 stop 未确认死亡）');
      return;
    }
    try {
      if (h.pidFile == null || h.pidFile!.trim().isEmpty) return;
      final pf = await _expandFirst(h.pidFile!);
      if (pf == null || !File(pf).existsSync()) return;
      final pid = int.tryParse(File(pf).readAsStringSync().trim());
      // cmdline 进程名校验防 pid 复用误杀（与 _sweepOrphanPidFiles 同口径）
      if (pid == null ||
          pid <= 0 ||
          !await _pidAliveAsync(pid) ||
          !_isOurBinary(pid)) {
        return;
      }
      Process.killPid(pid, ProcessSignal.sigkill);
      for (var i = 0; i < 6 && await _pidAliveAsync(pid); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      File(pf).deleteSync();
      _log(h, '[start] 残留进程 $pid 已补杀（上次 stop 未确认死亡）');
    } catch (e) {
      // 残留自愈失败不能阻塞本次 start（后续 start 还会再试），但留痕排障
      debugPrint('[services] ${h.id} 残留进程补杀自愈失败: $e');
    }
  }

  static Future<void> restart(String id) async {
    await stop(id);
    await start(id);
  }

  /// 全部停止；[includeKeepAlive] = false 时跳过常驻服务（app 优雅退出
  /// 钩子用：常驻服务按设计存活，下次打开 PID 复验）
  static Future<void> stopAll({bool includeKeepAlive = true}) async {
    for (final c in List.of(_repo)) {
      if (!includeKeepAlive && c.keepAlive) continue;
      try {
        await stop(c.id);
      } catch (e) {
        // 批量退出钩子：单个 stop 失败不能中断其余服务停止，留痕排障
        debugPrint('[services] ${c.name} stopAll 停止失败: $e');
      }
    }
  }

  /// 一键创建演示服务（docs/plugin/SERVICE-DEMO-DESIGN.md §二/§3.1）：
  /// 探针资产覆盖写公共目录 + 构造配置入库（重名 -2 序号，pidFile 按最终名
  /// 生成）。抛异常 = 创建失败（调用侧 toast）。落盘经 resolveRoots 桌面
  /// 同构（Android sdcard / 桌面 appSupport/cmplayer pro，PC-PLUGIN-DESIGN
  /// §4.6-2——不落盘则 demo 服务建了配置没文件必失败）。
  static Future<void> createDemo({required String rt, required int port}) async {
    final isNode = rt == 'node';
    // 运行时安装态自行扫描（弹层与 automation 双入口共用，单一事实源）；
    // 实体名双形态互认（win 包 nodejs-win，matchesRuntimeRole）
    final nodeInfo = (await BinaryPluginManager.scan())
        .where((i) => i.isRuntime &&
            BinaryPluginInfo.matchesRuntimeRole(i.name, 'nodejs'))
        .firstOrNull;
    // 当前平台键解析（PC-PLUGIN-DESIGN §4.6-1，原 resolveBinary('android')
    // 硬编码收敛；fallback 常量由 ServiceDemo.buildConfig 平台分叉兜底）
    final nodeBinRel = nodeInfo?.resolveBinaryForCurrentPlatform() ?? '';
    final otherInstalled = isNode
        ? (await BinaryPluginManager.scan()).any((i) =>
            i.isRuntime && BinaryPluginInfo.matchesRuntimeRole(i.name, 'php'))
        : nodeInfo != null;
    var c = ServiceDemo.buildConfig(
      rt: rt,
      port: port,
      nodeBinRel: nodeBinRel,
      otherInstalled: otherInstalled,
    );
    final finalName =
        dedupeNumberedName(c.name, {for (final x in _repo) x.name});
    c = ServiceConfig(
      id: c.id,
      name: finalName,
      executable: c.executable,
      params: c.params,
      workDir: c.workDir,
      env: c.env,
      pidFile: '__filesDir__/services/$finalName.pid',
      autoStart: c.autoStart,
      keepAlive: c.keepAlive,
      healthType: c.healthType,
      healthPath: c.healthPath,
      healthPort: c.healthPort,
      portField: c.portField,
      desc: c.desc,
    );
    final roots = await resolveRoots();
    final asset = isNode ? ServiceDemo.nodeAsset : ServiceDemo.phpAsset;
    // 加密资产包（2026-10-21）：明文探针已移出 APK
    final text = await AssetPack.read(asset);
    final data = text == null ? null : Uint8List.fromList(utf8.encode(text));
    final target = File(
        '${roots.sdcard}/cmplayer pro/'
        '${isNode ? ServiceDemo.nodeDir : ServiceDemo.phpDir}'
        '/${isNode ? 'index.js' : 'index.php'}');
    if (data == null) {
      throw StateError('demo asset unavailable');
    }
    await target.parent.create(recursive: true);
    await target.writeAsBytes(data, flush: true);
    add(c.withNewIdentity());
  }

  /// 自启动钩子（网关启动时随 binary autoStartAll 一并调，§四）：逐个
  /// 拉起 autoStart 服务，失败 toast + 标红，不阻塞。引用的运行时插件
  /// 被停用（插件卡开关关）时跳过——开关的实义收束于此。
  static Future<void> autoStartAll() async {
    await ensureLoaded();
    for (final c in List.of(_repo)) {
      if (!c.autoStart) continue;
      if (c.pluginRefs.isNotEmpty &&
          c.pluginRefs.every((r) => !Pref.binaryPluginEnabled(r))) {
        continue;
      }
      if (statusOf(c.id) != BinaryPluginStatus.stopped) continue;
      try {
        await start(c.id);
      } catch (e) {
        _handleOf(c.id).lastError = '$e';
        _emit(c, 'error', '$e');
        try {
          SmartDialog.showToast('服务 ${c.name} 自启失败：$e');
        } catch (_) {
          // SmartDialog 未就绪（网关早于 runApp）时的静默兜底：徽标/卡片
          // 已有 lastError 失败态可看
        }
      }
    }
  }

  // ============ PID 复验 / 孤儿处置（§四）============

  /// 打开 app / 加载仓库时逐服务复验 PID 文件：
  /// · keepAlive：进程存活 → 收养为运行中（无句柄，停止走 PID 杀）；
  ///   已死 → 清理 pid 文件回落 stopped；
  /// · 非 keepAlive：「跟 app 共存」边界——上轮遗留的孤儿进程清杀。
  static Future<void> adoptOrphans() async {
    for (final c in List.of(_repo)) {
      if (c.pidFile.trim().isEmpty) continue;
      try {
        final pf = await _expandFirst(c.pidFile);
        if (pf == null || !File(pf).existsSync()) continue;
      final pid = int.tryParse(File(pf).readAsStringSync().trim());
      if (pid == null || pid <= 0) {
        File(pf).deleteSync();
        continue;
      }
      if (await _pidAliveAsync(pid)) {
        if (c.keepAlive) {
          final h = _handleOf(c.id)
            ..pid = pid
            ..pidFile = pf
            ..port = c.resolvePort()
            ..status = BinaryPluginStatus.running;
          _log(h, '[adopt] pid=$pid 孤儿收养（PID 复验存活）');
          _emit(c, 'status', '已收养运行中进程（PID $pid）');
        } else {
          Process.killPid(pid, ProcessSignal.sigkill);
          File(pf).deleteSync();
          debugPrint('[services] ${c.name} 遗留孤儿进程 $pid 已清杀');
        }
      } else {
        File(pf).deleteSync();
      }
      } catch (e) {
        debugPrint('[services] ${c.name} pid 复验失败: $e');
      }
    }
    await _sweepOrphanPidFiles();
  }

  /// 兜底扫目录清孤儿：配置丢失（重装清 Hive 等）后 pid 文件成无主，
  /// 上面的配置遍历覆盖不到——直接扫 services/*.pid，凡不属于 keepAlive
  /// 收养保留的（进程名校验防 pid 复用误杀）一律清杀 + 删文件
  static Future<void> _sweepOrphanPidFiles() async {
    try {
      final svcDir = Directory(
          '${(await getApplicationSupportDirectory()).path}/services');
      if (!svcDir.existsSync()) return;
      final kept = <String>{};
      for (final c in _repo) {
        if (!c.keepAlive || c.pidFile.trim().isEmpty) continue;
        final pf = await _expandFirst(c.pidFile);
        if (pf != null && File(pf).existsSync()) kept.add(pf);
      }
      for (final f in svcDir.listSync()) {
        if (f is! File || !f.path.endsWith('.pid')) continue;
        if (kept.contains(f.path)) continue;
        final pid = int.tryParse(f.readAsStringSync().trim());
        // cmdline 进程名校验（node24/php/mediaProxy）：防 pid 复用后误杀
        // 他进程；本 app spawn 的二进制路径必含自身包名段
        if (pid != null &&
            pid > 0 &&
            await _pidAliveAsync(pid) &&
            _isOurBinary(pid)) {
          Process.killPid(pid, ProcessSignal.sigkill);
          debugPrint('[services] 无主孤儿进程 $pid（${f.path}）已清杀');
        }
        f.deleteSync();
      }
    } catch (e) {
      debugPrint('[services] 孤儿 pid 目录扫描失败: $e');
    }
  }

  /// `/proc/<pid>/cmdline` 进程名判定：是否本 app spawn 的服务二进制
  ///（`node24`/`php`/`mediaProxy`；路径含自身包名，双保险）
  static bool _isOurBinary(int pid) {
    try {
      final cmd = File('/proc/$pid/cmdline')
          .readAsStringSync()
          .trim()
          .split('\u0000')
          .first;
      final base = cmd.split('/').last;
      return (base.startsWith('node24') ||
              base == 'php' ||
              base.startsWith('mediaProxy')) &&
          cmd.contains('com.dsplayer');
    } catch (_) {
      return false;
    }
  }

  /// 进程存活探测：Android/Linux 走 /proc；Windows 走 tasklist 兜底
  ///（PC-PLUGIN-DESIGN §4.6-3：`/proc` 不存在，旧口径乐观恒真会让
  /// 「停止 → 死亡确认」恒失败报超时）；其余平台乐观视为存活。
  /// ponytail: tasklist 每次 spawn ~百 ms，仅死亡确认链调用（stop /
  /// 收养复验 / 残留清杀），常态状态刷新维持 tcp/http 探活主导，不做缓存
  static Future<bool> _pidAliveAsync(int pid) async {
    if (Platform.isAndroid || Platform.isLinux) return _pidAlive(pid);
    if (!Platform.isWindows) return true;
    try {
      final r = await Process.run('tasklist', [
        '/FI', 'PID eq $pid', '/FO', 'CSV', '/NH',
      ]);
      // 命中输出 CSV 行（`"name","pid",...`）；无匹配输出 INFO: 文案
      return r.stdout.toString().contains('"$pid"');
    } catch (_) {
      return true; // 探测失败乐观视为存活（探测通道不能误杀活进程）
    }
  }

  /// 进程存活探测（同步版）：Android/Linux 走 /proc；其余平台乐观视为
  /// 存活（ponytail: 桌面低成本同步探测不存在，死亡确认一律走
  /// [_pidAliveAsync]；本函数仅用于「肯定要杀」前的廉价前置）
  static bool _pidAlive(int pid) {
    if (Platform.isAndroid || Platform.isLinux) {
      return Directory('/proc/$pid').existsSync();
    }
    return true;
  }

  // ============ 前台服务承载（keepAlive，仅 Android）============

  static const _fgChannel = MethodChannel('com.dsplayer/service_host');

  /// 通知栏随 keepAlive 运行数联动（2026-10-13 升级：标题带占端口统计 +
  /// 网关在跑时正文显网关地址+复制按钮）；桌面端 keepAlive 自动降级为跟
  /// app 共存（通道不存在静默跳过，§九.3）。
  /// **统计口径（用户拍板）**：插件 N / 服务 M = 运行中且声明端口
  ///（[ServiceConfig.resolvePort] 非空）的服务数与它们引用的插件数
  ///（pluginRefs 并集去重）——「已装插件数」口径已弃用。gw/统计随服务状态变化快照刷新，网关起停本身不触发本函数
  static void _syncForegroundService() {
    if (!Platform.isAndroid) return;
    final running = [
      for (final c in _repo)
        if (_handles[c.id]?.status == BinaryPluginStatus.running ||
            _handles[c.id]?.status == BinaryPluginStatus.unhealthy) c,
    ];
    final keepAliveItems = [
      for (final c in running)
        if (c.keepAlive) (c, _handles[c.id]),
    ];
    final ported = [
      for (final c in running)
        if (c.resolvePort() != null) c,
    ];
    final portedPlugins = <String>{
      for (final c in ported) ...c.pluginRefs,
    }.length;
    unawaited(() async {
      try {
        if (keepAliveItems.isEmpty) {
          await _fgChannel.invokeMethod('stop');
        } else {
          await _fgChannel.invokeMethod('start', {
            'count': keepAliveItems.length,
            'pids': [for (final (_, h) in keepAliveItems) h!.pid],
            'services': ported.length,
            'plugins': portedPlugins,
            'gw': await LocalGatewayPort.lanUrl(),
          });
        }
      } catch (e) {
        debugPrint('[services] fg service sync failed: $e');
      }
    }());
  }

  // ============ 占位符 / 导入导出 ============

  /// 占位符基准路径：sdcard = /storage/emulated/0/（Android，与 drpy3/py
  /// 本地源同根口径；**带尾分隔符**——`__sdcard__cmplayer/...` 直接粘连展开，
  /// §3.2 示例口径）；filesDir = getApplicationSupportDirectory（即
  /// /data/user/0/<包名>/files）；plugins = binary 插件安装根。
  /// 桌面 sdcard 模拟根 = `<appSupport>/sdcard/`（2026-10-10 扁平化改型：
  /// 与移动端 /storage/emulated/0/ 逐段对应，`__sdcard__cmplayer/...`
  /// → `<support>/sdcard/cmplayer pro/...`，docs 见 pc_flat_support.dart）
  static Future<PlaceholderRoots> resolveRoots() async {
    final support = (await getApplicationSupportDirectory()).path;
    return PlaceholderRoots(
      sdcard: Platform.isAndroid ? '/storage/emulated/0/' : '$support/sdcard/',
      filesDir: support,
      pluginsRoot: '$support/plugins',
      pkg: PlaceholderRoots.pkgFromFilesDir(support),
    );
  }

  static Future<Set<String>> installedPluginNames() async =>
      {for (final i in await BinaryPluginManager.scan()) i.name};

  /// 展开首个占位符字段（remove 等少量场景用）；失败返回 null
  static Future<String?> _expandFirst(String raw) async {
    if (raw.trim().isEmpty) return null;
    return expandPlaceholders(raw.trim(), await resolveRoots());
  }

  static Future<void> _writePidFile(_ServiceHandle h, int pid) async {
    final pf = h.pidFile;
    if (pf == null) return;
    try {
      await File(pf).parent.create(recursive: true);
      await File(pf).writeAsString('$pid', flush: true);
      _log(h, '[pid] $pid → $pf');
    } catch (e) {
      _log(h, '[pid] 写入失败：$e');
    }
  }

  static void _deletePidFile(_ServiceHandle h) {
    final pf = h.pidFile;
    if (pf == null) return;
    try {
      final f = File(pf);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {
      // pid 文件清理失败可静默：残留文件由下次 start 的属主校验/补杀消化
    }
  }

  /// node 主入口 FUSE 绕行：实现已提取至共享层 NodeFuseBypass
  ///（常驻服务与编程调试 OneShotRunner 共用，行为零变化），此处保留
  /// 原调用点签名的一行委托。
  static Future<void> _rewriteNodeFuseEntry(
      ServiceLaunchPlan plan, PlaceholderRoots roots) =>
      NodeFuseBypass.rewritePlan(plan, roots);

  static void _log(_ServiceHandle h, String line) {
    final clean = line.trimRight();
    if (clean.isEmpty) return;
    // 镜像到 logcat（真机排查服务进程 stdout/stderr 的取证口；id 取前 8 位可读）
    debugPrint(
        '[SVC:${h.id.substring(0, h.id.length < 8 ? h.id.length : 8)}] $clean');
    final ts = LogRecord.formatTime(DateTime.now());
    h.logs.addFirst('$ts $clean');
    while (h.logs.length > 500) {
      h.logs.removeLast();
    }
    _appendFileLog(h, '$ts $clean');
  }

  /// 文件日志落盘（`<appSupport>/services/<id>.log`，256KB 滚动；失败静默）
  static void _appendFileLog(_ServiceHandle h, String line) {
    unawaited(() async {
      try {
        final base = await getApplicationSupportDirectory();
        final f = File('${base.path}/services/${h.id}.log');
        await f.parent.create(recursive: true);
        if (f.existsSync() && f.lengthSync() > 256 * 1024) {
          await f.writeAsString('');
        }
        await f.writeAsString('$line\n', mode: FileMode.append);
      } catch (_) {
        // 日志落盘失败静默：日志通道不能反噬服务主流程
      }
    }());
  }

  static void _emit(ServiceConfig c, String kind, String message) {
    if (!_events.isClosed) {
      _events.add(BinaryPluginEvent(c.id, kind, message, DateTime.now()));
    }
  }
}

class _ServiceHandle {
  _ServiceHandle(this.id);

  final String id;
  BinaryPluginStatus status = BinaryPluginStatus.stopped;
  Process? proc;
  int? pid;
  int? port;
  String? pidFile;
  String? lastError;
  bool manualStop = false;

  /// 本次 starting 是否用户主动触发（UI 按钮/自动化）：仅此场景服务卡
  /// 渲染旋转 loading；autoStart 冷启动拉起为 false，前端不加 loading
  bool userInitiated = false;
  final ListQueue<String> logs = ListQueue();
}

List<ServiceConfig>? _jsonList(String raw) {
  try {
    final v = jsonDecode(raw);
    if (v is! List) return null;
    final out = <ServiceConfig>[];
    for (final e in v) {
      if (e is Map) {
        final c = ServiceConfig.fromJson(e);
        if (c != null) out.add(c);
      }
    }
    return out;
  } catch (_) {
    return null;
  }
}
