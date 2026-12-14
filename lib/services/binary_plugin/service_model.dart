import 'dart:convert' show jsonDecode;
import 'dart:math' show Random;

import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart'
    show BinaryPluginInfo, splitArgs;

/// 用户自定义进程服务（docs/plugin/SERVICES-DESIGN.md §三）：纯模型层。
/// ServiceConfig 持久化 / 占位符四件套展开 / 启动计划（占位符展开+参数拆分+
/// 端口解析+依赖插件检查的纯函数部分）/ 导入导出格式与冲突决策。
/// 不含 IO 与进程管理（与 binary_plugin_model 同口径，离线可单测）。

/// 一条服务 = 一条进程启动配置（§3.1）。
/// params/env/autoStart/desc 与 BinaryConfig 同语义；executable/workDir/
/// pidFile/keepAlive/health* 为服务显式配置（binary 插件这几项由包内
/// plugin.json + 安装目录推导）。
class ServiceConfig {
  final String id; // UUID，导入冲突/复制时重新生成
  final String name; // 显示名，唯一约束（重名导入见 §六）
  final String executable; // 可执行文件路径，支持占位符四件套
  final String params; // 启动参数，空白切分直传 Process.start（防注入同现状）
  final String workDir; // 工作目录，支持占位符
  final Map<String, String> env; // 环境变量（VALUE 支持占位符）
  final String pidFile; // PID 文件路径，支持占位符；空 = 不记录
  final bool autoStart; // app 冷启动自动拉起
  final bool keepAlive; // true=常驻前台服务承载，app 退后台仍存活
  final String? healthType; // http / tcp / null(仅进程存活检测)
  final String healthPath; // http 探活路径
  final int? healthPort; // 探活端口；空 = 从 params 里 portField 解析
  final String portField; // 端口参数名（如 --port），用于解析实际端口
  final String desc; // 备注

  const ServiceConfig({
    required this.id,
    required this.name,
    required this.executable,
    this.params = '',
    this.workDir = '',
    this.env = const {},
    this.pidFile = '',
    this.autoStart = false,
    this.keepAlive = false,
    this.healthType,
    this.healthPath = '/',
    this.healthPort,
    this.portField = '',
    this.desc = '',
  });

  bool get hasHealthCheck => healthType == 'http' || healthType == 'tcp';

  /// 全字段扫描引用的插件 id 集合（卡片「引用插件 x」展示 + 依赖检查共用）
  Set<String> get pluginRefs => {
        ...pluginRefsIn(executable),
        ...pluginRefsIn(params),
        ...pluginRefsIn(workDir),
        ...pluginRefsIn(pidFile),
        for (final v in env.values) ...pluginRefsIn(v),
      };

  /// 解析实际探活/展示端口：healthPort 优先，portField 从 params 解析兜底
  int? resolvePort() {
    if (healthPort != null && healthPort! > 0) return healthPort;
    return resolvePortField(params, portField);
  }

  /// 复制并按需重生成 id / 改名（导入冲突、卡片「复制」用）
  ServiceConfig withNewIdentity({String? newName}) => ServiceConfig(
        id: _genId(),
        name: newName ?? name,
        executable: executable,
        params: params,
        workDir: workDir,
        env: Map.of(env),
        pidFile: pidFile,
        autoStart: autoStart,
        keepAlive: keepAlive,
        healthType: healthType,
        healthPath: healthPath,
        healthPort: healthPort,
        portField: portField,
        desc: desc,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'executable': executable,
        'params': params,
        'workDir': workDir,
        'env': env,
        'pidFile': pidFile,
        'autoStart': autoStart,
        'keepAlive': keepAlive,
        'healthType': healthType,
        'healthPath': healthPath,
        'healthPort': healthPort,
        'portField': portField,
        'desc': desc,
      };

  /// 解析单条服务；name/executable 缺失视为坏条目返回 null
  static ServiceConfig? fromJson(Map<dynamic, dynamic> v) {
    final name = v['name']?.toString() ?? '';
    final executable = v['executable']?.toString() ?? '';
    if (name.isEmpty || executable.isEmpty) return null;
    final healthType = v['healthType']?.toString();
    return ServiceConfig(
      id: v['id']?.toString().isEmpty ?? true ? _genId() : v['id'].toString(),
      name: name,
      executable: executable,
      params: v['params']?.toString() ?? '',
      workDir: v['workDir']?.toString() ?? '',
      env: stringStringMap(v['env']),
      pidFile: v['pidFile']?.toString() ?? '',
      autoStart: v['autoStart'] == true,
      keepAlive: v['keepAlive'] == true,
      healthType: healthType == 'http' || healthType == 'tcp' ? healthType : null,
      healthPath: v['healthPath']?.toString() ?? '/',
      healthPort: int.tryParse(v['healthPort']?.toString() ?? ''),
      portField: v['portField']?.toString() ?? '',
      desc: v['desc']?.toString() ?? '',
    );
  }

  /// 复制整库（深拷贝，防编辑中改到原对象）
  ServiceConfig copy() => ServiceConfig.fromJson(toJson())!;
}

/// 占位符展开基准路径（§3.2）。解析时机 = 启动前（安装目录/包名运行时可变）。
class PlaceholderRoots {
  final String sdcard; // 外部存储根（Android = /storage/emulated/0）
  final String filesDir; // app files 根（= getApplicationSupportDirectory）
  final String pluginsRoot; // binary 插件安装根（<appSupport>/plugins）
  final String pkg; // 当前包名（debug/release 各自展开）

  const PlaceholderRoots({
    required this.sdcard,
    required this.filesDir,
    required this.pluginsRoot,
    required this.pkg,
  });

  /// 从包名推导（PlaceholderRoots.derive）：filesDir 形如
  /// /data/user/0/<包名>/files（Android）；桌面端 parent 非包名时回退空串。
  static String pkgFromFilesDir(String filesDir) {
    final segs = filesDir.replaceAll('\\', '/').split('/')..removeLast();
    if (segs.isEmpty) return '';
    final candidate = segs.last;
    return candidate.contains('.') ? candidate : '';
  }
}

/// 占位符前缀替换（§3.2：startsWith 判定后拼接，不做通用模板渲染，
/// 避免注入面扩大）。`__plugin:id__` 按已安装插件目录实时查表。
String expandPlaceholders(String raw, PlaceholderRoots r) {
  if (raw.isEmpty) return raw;
  if (raw.startsWith('__sdcard__')) {
    var rest = raw.substring('__sdcard__'.length);
    // Pro 默认目录改名（2026-12-14）：存量配置里的旧目录段
    // cmplayer/ 改写到 cmplayer pro/，服务文件随新目录走
    if (rest == 'cmplayer' || rest.startsWith('cmplayer/')) {
      rest = 'cmplayer pro${rest.substring('cmplayer'.length)}';
    }
    return r.sdcard + rest;
  }
  if (raw.startsWith('__filesDir__')) {
    return r.filesDir + raw.substring('__filesDir__'.length);
  }
  final pluginMatch =
      RegExp(r'^__plugin:([A-Za-z0-9.-]+?)__').firstMatch(raw);
  if (pluginMatch != null) {
    return '${r.pluginsRoot}/${pluginMatch.group(1)}'
        '${raw.substring(pluginMatch.end)}';
  }
  if (raw.startsWith('__pkg__')) {
    return r.pkg + raw.substring('__pkg__'.length);
  }
  return raw;
}

/// 提取字段串引用的全部插件 id（卡片「引用插件 nodejs」/ 依赖检查用）
List<String> pluginRefsIn(String raw) =>
    RegExp(r'__plugin:([A-Za-z0-9.-]+?)__')
        .allMatches(raw)
        .map((m) => m.group(1)!)
        .toList();

/// 物理路径 → `__sdcard__` 占位符归一（表单插入用，§3.3：与 demo/预置配置
/// 风格一致、可移植；该占位符展开自带尾分隔符，故余段不再加 /）。
/// 非 sdcard 前缀的路径原样返回。物理路径来自 PathPicker（SAF 解码已随
/// 通道收敛搬至 services/infra/path_picker.dart）。
String toSdcardPlaceholder(String path) {
  for (final p in const ['/storage/emulated/0/', '/sdcard/']) {
    if (path.startsWith(p)) return '__sdcard__${path.substring(p.length)}';
  }
  if (path == '/storage/emulated/0' || path == '/sdcard') return '__sdcard__';
  return path;
}

/// 启动计划：占位符展开 + 参数拆分 + 端口解析 + 依赖检查的纯函数部分。
/// ServiceManager.start 的前置编排全在此（§3.3），IO 之外皆可单测。
class ServiceLaunchPlan {
  final String exec;
  final List<String> args;
  final String workDir;
  final Map<String, String> env;
  final String? pidFile; // 空 pidFile = null
  final int? port;

  const ServiceLaunchPlan({
    required this.exec,
    required this.args,
    required this.workDir,
    required this.env,
    required this.pidFile,
    required this.port,
  });

  /// 构造启动计划；配置不合法抛 FormatException（文案用户可读）。
  /// [installedPlugins] = 已安装插件名集合（`__plugin:<id>__` 依赖检查）。
  factory ServiceLaunchPlan.build(
    ServiceConfig c,
    PlaceholderRoots r, {
    required Set<String> installedPlugins,
  }) {
    if (c.executable.trim().isEmpty) {
      throw const FormatException('可执行文件不能为空');
    }
    // 硬依赖检查只覆盖服务主体（可执行/参数/工作目录/PID——缺了 spawn 必败
    // 且报错难懂）。env 值里的 `__plugin:` 引用**不阻断**（2026-10-04 用户
    // 拍板）：PHP_PATH/PYTHON_PATH 这类是可选运行时指针，插件未装时展开出
    // 的不存在路径由服务内部软检测降级（drpy-node 的 phpEnv.js /
    // isPythonAvailable 检测不到只是对应类型源不可用，服务与 ds 源照常）。
    for (final id in {
      ...pluginRefsIn(c.executable),
      ...pluginRefsIn(c.params),
      ...pluginRefsIn(c.workDir),
      ...pluginRefsIn(c.pidFile),
    }) {
      if (!installedPlugins.contains(id)) {
        throw FormatException('依赖插件 $id 未安装，请先在插件页导入');
      }
    }
    final exec = expandPlaceholders(c.executable.trim(), r);
    final workDirRaw = expandPlaceholders(c.workDir.trim(), r);
    final env = <String, String>{
      for (final e in c.env.entries) e.key: expandPlaceholders(e.value, r),
    };
    return ServiceLaunchPlan(
      exec: exec,
      // params 先按空白切 token 再逐 token 前缀替换——占位符可在任意参数位
      //（§5.1 示例 `--max-old-space-size=… __sdcard__cmplayer/.../index.js`），
      // 仍是 startsWith 前缀语义，不做通用模板渲染
      args: [for (final t in splitArgs(c.params)) expandPlaceholders(t, r)],
      workDir: workDirRaw.isEmpty ? '' : workDirRaw,
      env: env,
      pidFile: c.pidFile.trim().isEmpty
          ? null
          : expandPlaceholders(c.pidFile.trim(), r),
      port: c.resolvePort(),
    );
  }
}

/// 端口参数名解析：portField 后的整数 token（BinaryPluginInfo.resolvePort
/// 的服务侧独立版——binary 版耦合 healthPort 兜底字段，此处显式传参）
int? resolvePortField(String params, String portField) {
  final field = portField.trim();
  if (field.isEmpty) return null;
  final args = splitArgs(params);
  for (var i = 0; i < args.length - 1; i++) {
    if (args[i] == field) {
      final p = int.tryParse(args[i + 1]);
      if (p != null && p > 0 && p < 65536) return p;
    }
  }
  return null;
}

// ============ 导入 / 导出（§六）============

const servicesFormatId = 'dsplayer-services';
const servicesFormatVersion = 1;

/// 导出信封（整库与单条同格式，单条 services 数组仅 1 条，导入端不区分）
Map<String, dynamic> servicesExportEnvelope(List<ServiceConfig> list) => {
      'format': servicesFormatId,
      'version': servicesFormatVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'services': [for (final s in list) s.toJson()],
    };

/// 解析导入文件原始文本；format/version/字段完整性任一不过返回 null
///（坏文件报错不入库，调用方 toast）。非标准 JSON 直接拒绝（导出方为我方）。
List<ServiceConfig>? parseServicesImport(String raw) {
  if (raw.isEmpty) return null;
  dynamic v;
  try {
    v = jsonDecode(raw);
  } catch (_) {
    return null;
  }
  if (v is! Map) return null;
  if (v['format']?.toString() != servicesFormatId) return null;
  if (v['version']?.toString() != servicesFormatVersion.toString()) {
    return null;
  }
  final list = v['services'];
  if (list is! List) return null;
  final out = <ServiceConfig>[];
  for (final e in list) {
    if (e is! Map) return null;
    final c = ServiceConfig.fromJson(e);
    if (c == null) return null; // 字段完整性：一条坏 = 整文件拒收
    out.add(c);
  }
  return out;
}

/// 导入选择决策（§6.2 预览清单复选 + 重名逐条跳过/覆盖）的纯函数部分。
/// [checked] = 预览勾选的服务名集合（默认全选）；[overwrite] = 重名项中
/// 用户选「覆盖」的名集合（缺省跳过）。返回 (新增, 覆盖) 两组。
({List<ServiceConfig> toAdd, List<ServiceConfig> toOverwrite})
    resolveImportSelection({
  required List<ServiceConfig> imported,
  required Set<String> existingNames,
  required Set<String> checked,
  required Set<String> overwrite,
}) {
  final toAdd = <ServiceConfig>[];
  final toOverwrite = <ServiceConfig>[];
  for (final c in imported) {
    if (!checked.contains(c.name)) continue;
    if (existingNames.contains(c.name)) {
      if (overwrite.contains(c.name)) toOverwrite.add(c);
    } else {
      toAdd.add(c);
    }
  }
  return (toAdd: toAdd, toOverwrite: toOverwrite);
}

/// 复制改名（卡片「复制」）：`名字` → `名字-副本`，撞名追加序号
String dedupeCopyName(String name, Set<String> existing) {
  var candidate = '$name-副本';
  var i = 2;
  while (existing.contains(candidate)) {
    candidate = '$name-副本${i++}';
  }
  return candidate;
}

/// 重名追加数字序号（demo 创建用：`node-demo` → `node-demo-2`）
String dedupeNumberedName(String name, Set<String> existing) {
  if (!existing.contains(name)) return name;
  var i = 2;
  while (existing.contains('$name-$i')) {
    i++;
  }
  return '$name-$i';
}

/// 一键创建演示服务（docs/plugin/SERVICE-DEMO-DESIGN.md §二）：
/// 探针服务配置的纯构造 + sdcard 目录约定。IO（资产落盘）在调用侧。
abstract final class ServiceDemo {
  /// 服务脚本目录约定：`sdcard/cmplayer pro/server/<运行时>/<用途>/`
  static const nodeDir = 'server/node/demo';
  static const phpDir = 'server/php/demo';
  static const nodeAsset = 'assets/services_demo/node_probe.js';
  static const phpAsset = 'assets/services_demo/php_probe.php';

  /// [rt] = 'node' | 'php'；[otherInstalled] = 对方运行时插件是否已装
  ///（node demo 探 PHP、php demo 探 Node，未装则不注入 env → 探针页降级）。
  /// [nodeBinRel] = nodejs 插件包当前平台 binaries 值（Android 如
  /// node24-arm64、win32 如 node.exe——调用侧经 resolveBinaryForCurrentPlatform
  /// 解析，PC-PLUGIN-DESIGN §4.6-1）。
  static ServiceConfig buildConfig({
    required String rt,
    required int port,
    required String nodeBinRel,
    required bool otherInstalled,
  }) {
    final isNode = rt == 'node';
    final dir = isNode ? nodeDir : phpDir;
    // win32 布局差异（PC-PLUGIN-DESIGN §4.4/§4.6）：php 可执行名 php.exe、
    // LD_LIBRARY_PATH 是 ELF 动态库约定不注入；win 包市场实体名带 -win
    // 后缀（占位符必须指实体真实目录名，2026-10-09 真机实锤）
    final isWin = BinaryPluginInfo.platformKey() == 'win32';
    final nodePlugin = isWin ? 'nodejs-win' : 'nodejs';
    final phpPlugin = isWin ? 'php-win' : 'php';
    final phpRel = isWin ? 'php.exe' : 'php';
    return ServiceConfig(
      id: 'svc-new',
      name: isNode ? 'node-demo' : 'php-demo',
      // 两个运行时统一 bin/ 布局（批次 #6）：__plugin:<id>__/bin/<二进制>
      executable: isNode
          ? '__plugin:${nodePlugin}__/bin/$nodeBinRel'
          : '__plugin:${phpPlugin}__/bin/$phpRel',
      params: isNode
          ? '__sdcard__cmplayer/$dir/index.js --port $port'
          // php -S 把端口内嵌在 -S addr:port 单 token，portField 不适用
          //（探活端口由 healthPort 手填，改端口需同步两处）
          : '-S 0.0.0.0:$port -t __sdcard__cmplayer/$dir',
      workDir: '__sdcard__cmplayer/$dir',
      // php 环境变量名统一 PHP_PATH（drpy-node 的 phpEnv.js 只认它；
      // 批次 #11：原 PHP_BIN 与之脱节致 drpys 侧 checkPhpAvailable
      // 拿不到）。php7 单文件静态链接，LD_LIBRARY_PATH 不再必需、
      // 保留约定指向 libs（目录不存在时无害；win32 PE 无此语义不注入）
      env: isNode
          ? (otherInstalled
              ? {
                  'PHP_PATH': '__plugin:${phpPlugin}__/bin/$phpRel',
                  if (!isWin) 'LD_LIBRARY_PATH': '__plugin:php__/libs',
                }
              : const {})
          : {
              if (!isWin) 'LD_LIBRARY_PATH': '__plugin:php__/libs',
              if (otherInstalled)
                // node 静态链接，无需 LD_LIBRARY_PATH
                'NODE_BIN': '__plugin:${nodePlugin}__/bin/$nodeBinRel',
            },
      // PID 由创建侧按最终名（含重名序号）生成——demo 创建不经表单，
      // 复验机制统一走 pid 文件
      pidFile: '',
      autoStart: false,
      keepAlive: false,
      healthType: isNode ? 'tcp' : 'http',
      healthPath: '/',
      healthPort: isNode ? null : port,
      portField: isNode ? '--port' : '',
      desc: '内置演示：环境探针页',
    );
  }

  /// Python T4 演示服务预设（服务页「示例」与 debug_automation
  /// demo:python 共用）。Android = musl loader 形态：loader 显式调用的
  /// 第一个参数必须是 ELF，python 脚本一律经 python3.12 中转（2026-10-04
  /// 真机实锤）。win32 = python.exe 直跑（无 loader 段与
  /// PYTHONHOME/LD_LIBRARY_PATH，PC-PLUGIN-DESIGN §4.4）。
  static ServiceConfig pyT4Preset({int port = 5758}) {
    if (BinaryPluginInfo.platformKey() == 'win32') {
      return ServiceConfig(
        id: 'svc-preset-py-t4',
        name: 'PyT4-demo',
        // win 包市场实体名 python-win（占位符指实体真实目录名）
        executable: '__plugin:python-win__/bin/python.exe',
        params: '__plugin:python-win__/examples/t4_demo.py --port $port',
        env: const {},
        pidFile: '__filesDir__/services/py-t4.pid',
        autoStart: false,
        keepAlive: false,
        healthType: 'http',
        healthPort: port,
        desc: 'Python T4 演示服务（Windows 独立进程）：'
            'http://127.0.0.1:$port 可直接挂进源配置；改插件 examples/t4_demo.py '
            '或复制一份换路径自建 Python 源，pip 依赖见插件卡「依赖管理」',
      );
    }
    return ServiceConfig(
      id: 'svc-preset-py-t4',
      name: 'PyT4-demo',
      executable: '__plugin:python__/bin/ld-musl-aarch64.so.1',
      params:
          '__plugin:python__/bin/python3.12 __plugin:python__/examples/t4_demo.py --port $port',
      env: {
        'PYTHONHOME': '__plugin:python__',
        'LD_LIBRARY_PATH': '__plugin:python__/lib',
      },
      pidFile: '__filesDir__/services/py-t4.pid',
      autoStart: false,
      keepAlive: false,
      healthType: 'http',
      healthPort: port,
      desc: 'Python T4 演示服务（musl 3.12 独立进程）：'
          'http://127.0.0.1:$port 可直接挂进源配置；改插件 examples/t4_demo.py '
          '或复制一份换路径自建 Python 源，pip 依赖见插件卡「依赖管理」',
    );
  }

  /// 央视电视代理（ysp-live）预设（服务页「示例」；2026-10-17 用户拍板，
  /// 复刻其个人机上「央视电视」服务形态）。脚本不随包分发（作者声明仅
  /// 官方渠道发布）——desc 写明需自行放置脚本到约定路径后启动。
  /// 端口 8768：与沙盒版（PRoot rootfs 里跑的同脚本，占 8767）错峰并存。
  /// 无 node 引擎时脚本自动走设备协议/1080p 回退（沙盒实测秒播），
  /// musl 直跑依赖 shim DNS（python 插件 1.0.3 起毫秒级，见 CLAUDE.md
  /// 「Android DNS 铁律」）。
  static ServiceConfig pyLivePreset({int port = 8768}) {
    if (BinaryPluginInfo.platformKey() == 'win32') {
      return ServiceConfig(
        id: 'svc-preset-py-live',
        name: 'PyLive-demo',
        executable: '__plugin:python-win__/bin/python.exe',
        params: '__sdcard__cmplayer/server/python/ysp-live-v9.4.py $port',
        env: const {},
        pidFile: '__filesDir__/services/py-live.pid',
        autoStart: false,
        keepAlive: false,
        healthType: 'tcp',
        healthPort: port,
        desc: '央视电视代理（Windows 独立进程）：需自备 ysp-live 脚本至 '
            'cmplayer pro/server/python/；启动后 http://127.0.0.1:$port/all.m3u '
            '可直接挂进电视源',
      );
    }
    return ServiceConfig(
      id: 'svc-preset-py-live',
      name: 'PyLive-demo',
      executable: '__plugin:python__/bin/ld-musl-aarch64.so.1',
      params: '__plugin:python__/bin/python3.12 '
          '__sdcard__cmplayer/server/python/ysp-live-v9.4.py $port',
      env: const {},
      pidFile: '__filesDir__/services/py-live.pid',
      autoStart: false,
      keepAlive: false,
      healthType: 'tcp',
      healthPort: port,
      desc: '央视电视代理（musl 3.12 独立进程，8768 与沙盒版 8767 错峰）：'
          '需自备 ysp-live 脚本至 cmplayer pro/server/python/；启动后 '
          'http://127.0.0.1:$port/all.m3u 可直接挂进电视源，逐频道秒播 '
          '（DNS shim 需 python 插件 ≥1.0.3）',
    );
  }
}

// —— 内部工具 ——

Map<String, String> stringStringMap(dynamic v) {
  if (v is Map) {
    return v.map((k, val) => MapEntry(k.toString(), val?.toString() ?? ''));
  }
  return const {};
}

final Random _rnd = Random();

String _genId() {
  final ts = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
  final rand =
      List.generate(8, (_) => _rnd.nextInt(36).toRadixString(36)).join();
  return 'svc-$ts-$rand';
}
