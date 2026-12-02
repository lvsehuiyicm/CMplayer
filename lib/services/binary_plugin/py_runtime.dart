import 'dart:io';

import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/one_shot_runner.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// Python 运行时（binary-runtime 插件 name=="python"，musl 独立进程形态，
/// plugins/python-runtime/build_zip.py 构建）服务模块：定位插件布局 +
/// 「依赖管理」pip 装卸。布局由包内 plugin.json 的 pyRuntime 段声明：
/// pythonBin / siteDir / env（PYTHONHOME、LD_LIBRARY_PATH，值内
/// `__plugin:python__` 占位符由本模块展开——服务页启动走
/// ServiceModel.expandPlaceholders 同款语义）。
///
/// 依赖装进随包 site-packages（与 shim sitecustomize.py 同目录，服务与
/// 脚本免 PYTHONPATH 直接 import）；卸载按 dist-info/RECORD 逐文件删，
/// 零进程开销。pip/setuptools 为随包内置件，标记不可卸。
abstract final class PyRuntime {
  static const pluginName = 'python';

  /// py 爬虫必备清单（对齐 Chaquopy py 插件构建期 pip 依赖，
  /// plugin_python/app/build.gradle.kts（现 `ext/plugin_python/`）install 段同款——源生态里
  /// drpy2/hipy py 源的常规 import 面）。全清单已真机验证 musl pip
  /// 可装可 import（C 扩展包 lxml/pycryptodome 走 musllinux wheel，
  /// 2026-10-04）。
  static const crawlerEssentials = <String>[
    'requests',
    'lxml',
    'pycryptodome',
    'pyquery',
    'beautifulsoup4',
    'jsonpath',
    'json5',
    'jinja2',
    'cachetools',
  ];

  /// 镜像源（依赖管理弹层选项；清华默认——真机实测直连 200）
  static const mirrors = <String, String>{
    '清华': 'https://pypi.tuna.tsinghua.edu.cn/simple',
    '阿里': 'https://mirrors.aliyun.com/pypi/simple/',
    '官方': 'https://pypi.org/simple',
  };

  /// 定位已安装的 Python 运行时；未安装返回 null（调用方提示）。
  /// 主动 scan 而非读缓存：依赖管理等通道可能在运行时刚装完（缓存为
  /// 空/陈旧）时调用。
  /// win32 包（python-win，PC-PLUGIN-DESIGN §4.4）：binaries.win32 =
  /// bin/python.exe 本体（无 loader 段），site-packages 布局 Lib/site-packages。
  static Future<PyRuntimeInfo?> locate() async {
    final infos = await BinaryPluginManager.scan();
    // 实体名双形态互认（Android python / PC win 包 python-win）；
    // 目录按实体名解析
    final info = infos
        .where((i) => i.isRuntime &&
            BinaryPluginInfo.matchesRuntimeRole(i.name, pluginName))
        .firstOrNull;
    if (info == null) return null;
    final dir = await BinaryPluginManager.pluginDir(info.name);
    final metaFile = File('${dir.path}/plugin.json');
    if (!metaFile.existsSync()) return null;
    final meta = JsonUtils.parseMap(metaFile.readAsStringSync());
    final py = meta?['pyRuntime'];
    if (py is! Map) return null;
    final isWin = BinaryPluginInfo.platformKey() == 'win32';
    final winBinRel = info.resolveBinary('win32');
    final rt = PyRuntimeInfo._(
      dir: dir,
      version: info.version,
      isWindowsLayout: isWin,
      // 相对声明转绝对（File/Process 消费都是绝对路径语义）；win32 用
      // binaries.win32 声明（归一后 bin/ 相对名，如 python.exe），musl 包
      // 用 pyRuntime.pythonBin
      pythonBin: isWin
          ? '${dir.path}/bin/${_rel(winBinRel, 'python.exe')}'
          : '${dir.path}/${_rel(py['pythonBin'], 'bin/python3.12')}',
      siteRel: _rel(py['siteDir'],
          isWin ? 'Lib/site-packages' : 'lib/python3.12/site-packages'),
      loaderRel: isWin
          ? ''
          : info.resolveBinary(
                  BinaryPluginInfo.platformKey() ?? 'android') ??
              'ld-musl-aarch64.so.1',
      env: {
        if (py['env'] is Map)
          for (final e in (py['env'] as Map).entries)
            e.key.toString(): e.value.toString(),
      },
    );
    if (!File(rt.pythonBin).existsSync()) return null;
    // loader 仅 musl 形态校验（win32 无 loader 段）
    if (!isWin && !File(rt.loaderPath).existsSync()) return null;
    return rt;
  }

  static String _rel(dynamic v, String fallback) {
    final s = v?.toString() ?? '';
    return s.isEmpty ? fallback : s;
  }
}

class PyRuntimeInfo {
  final Directory dir;
  final String version;

  /// win32 包布局（PC-PLUGIN-DESIGN §4.4）：python.exe 直跑、env 精简
  final bool isWindowsLayout;
  final String pythonBin;
  final String siteRel;
  final String loaderRel;
  final Map<String, String> _envTemplate;

  PyRuntimeInfo._({
    required this.dir,
    required this.version,
    required this.isWindowsLayout,
    required this.pythonBin,
    required this.siteRel,
    required this.loaderRel,
    required Map<String, String> env,
  }) : _envTemplate = env;

  /// 测试构造（PyWorkerClient 离线单测的 locate 桩用）
  @visibleForTesting
  PyRuntimeInfo.test({
    required this.dir,
    this.version = '0.0.0',
    this.isWindowsLayout = true,
    required this.pythonBin,
    this.siteRel = 'Lib/site-packages',
    this.loaderRel = '',
    Map<String, String> env = const {},
  }) : _envTemplate = env;

  String get loaderPath => '${dir.path}/bin/$loaderRel';

  /// spawn 形态：musl = [loader, python3.12, ...]（loader 显式调用的第一个
  /// 参数必须是 ELF——.py 脚本直接传 loader 会 "Not a valid dynamic
  /// program"，2026-10-04 真机实锤）；win32 = [python.exe] 直跑（无 loader 段）
  List<String> get pythonCmd => isWindowsLayout
      ? [pythonBin]
      : [loaderPath, pythonBin];

  /// 运行 env。musl：PYTHONHOME / LD_LIBRARY_PATH / TMPDIR / HOME——占位符
  /// 展开为插件根；TMPDIR/HOME 双保险（宿主侧显式注入）：Android 无 /tmp，
  /// 部分 ROM（鸿蒙 4.2 实锤）app 进程 env 无 HOME 且 cwd 不可写 → pip 的
  /// tempfile 候选全灭直接 FileNotFoundError；指向插件内可写 cache 目录。
  /// win32：仅 PYTHONPATH（site 目录）——LD_LIBRARY_PATH 是 ELF 语义、
  /// PYTHONHOME 会干扰 embeddable 自带定位，系统 TEMP/HOME 天然可用。
  /// env 模板占位符双形态展开（win 包 plugin.json 声明的是 python-win）
  String _expand(String raw) => raw
      .replaceAll('__plugin:python__', dir.path)
      .replaceAll('__plugin:python-win__', dir.path);

  Map<String, String> get env => isWindowsLayout
      ? {
          'PYTHONPATH': siteDir.path,
          for (final e in _envTemplate.entries)
            if (e.key == 'PYTHONPATH') e.key: _expand(e.value),
        }
      : {
          'PYTHONHOME': dir.path,
          'LD_LIBRARY_PATH': '${dir.path}/lib',
          'TMPDIR': '${dir.path}/cache',
          'HOME': '${dir.path}/cache',
          for (final e in _envTemplate.entries) e.key: _expand(e.value),
        };

  Directory get siteDir => Directory('${dir.path}/$siteRel');

  /// 已装第三方包：扫 site-packages/*.dist-info/METADATA（零进程开销，
  /// 比 spawn pip list 快且不依赖运行时可用）。pip/setuptools 随包内置。
  List<PyPackage> installedPackages() {
    final out = <PyPackage>[];
    final site = siteDir;
    if (!site.existsSync()) return out;
    for (final e in site.listSync()) {
      final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!name.endsWith('.dist-info') || e is! Directory) continue;
      final distName = name.substring(0, name.length - '.dist-info'.length);
      final verIdx = distName.lastIndexOf('-');
      final pkg = verIdx > 0 ? distName.substring(0, verIdx) : distName;
      final ver = verIdx > 0 ? distName.substring(verIdx + 1) : '';
      // 归一化：包目录用下划线、dist-info 用连字符（PEP 503 两者等价）
      final norm = pkg.replaceAll('_', '-').toLowerCase();
      out.add(PyPackage(
        name: pkg,
        version: ver,
        distInfoDir: e,
        builtin: norm == 'pip' || norm == 'setuptools' || norm == 'wheel',
      ));
    }
    out.sort((a, b) =>
        a.builtin == b.builtin ? a.name.compareTo(b.name) : (a.builtin ? 1 : -1));
    return out;
  }

  /// 已装包归一化名集合（PEP 503：下划线/连字符等价），清单比对用
  Set<String> installedNormalized() => installedPackages()
      .map((p) => p.name.replaceAll('_', '-').toLowerCase())
      .toSet();

  /// pip 安装（spec 允许 `包名`/`包名==版本`/`包名[extras]`；不走 shell，
  /// 参数数组直传，无注入面；spec 仍做字符白名单防误输）
  Future<OneShotResult> pipInstall(
    String spec,
    String mirror, {
    required void Function(String line, bool isStderr) onLine,
    Duration timeout = const Duration(minutes: 5),
  }) {
    final s = spec.trim();
    if (s.isEmpty || !RegExp(r"^[A-Za-z0-9._\-[\]=<>!,~ ]+$").hasMatch(s)) {
      throw const FormatException('包名或版本约束含非法字符');
    }
    // TMPDIR/HOME 目标目录必须真实存在（tempfile 对不存在的 TMPDIR 一票
    // 否决；musl 插件随包无 cache 目录，首次 pip 前由宿主兜底创建；
    // win32 走系统 TEMP 无需建）
    if (!isWindowsLayout) {
      try {
        Directory('${dir.path}/cache').createSync(recursive: true);
      } catch (_) {}
    }
    final cmd = pythonCmd;
    return OneShotRunner.run(
      executable: cmd.first,
      args: [
        ...cmd.sublist(1),
        '-m', 'pip', 'install',
        '--no-cache-dir', // 设备 /.cache 不可写（真机实锤 WARNING）
        '--index-url', mirror,
        '--timeout', '30',
        s,
      ],
      environment: env,
      onLine: onLine,
      timeout: timeout,
    );
  }

  /// 卸载：按 dist-info/RECORD 逐文件删 + 删 dist-info 目录自身（零进程
  /// 开销）。RECORD 每行 `路径,,hash`；路径含 `..` 段一律跳过防穿越。
  void uninstall(PyPackage pkg) => removeByRecord(siteDir, pkg.distInfoDir);

  /// 按 dist-info/RECORD 删除包文件（静态可测：site 目录与 dist-info 目录取参）
  static void removeByRecord(Directory siteDir, Directory distInfoDir) {
    final record = File('${distInfoDir.path}/RECORD');
    if (record.existsSync()) {
      for (final line in record.readAsLinesSync()) {
        var rel = line.split(',').first.trim();
        if (rel.isEmpty) continue;
        rel = rel.replaceAll('\\', '/');
        if (rel.split('/').any((seg) => seg == '..')) continue;
        final f = File('${siteDir.path}/$rel');
        if (f.existsSync()) f.deleteSync();
      }
    }
    if (distInfoDir.existsSync()) {
      distInfoDir.deleteSync(recursive: true);
    }
  }
}

class PyPackage {
  final String name;
  final String version;
  final Directory distInfoDir;
  final bool builtin; // pip/setuptools：随包内置不可卸

  const PyPackage({
    required this.name,
    required this.version,
    required this.distInfoDir,
    this.builtin = false,
  });
}
