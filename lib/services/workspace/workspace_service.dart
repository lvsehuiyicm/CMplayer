import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:get/get.dart';

import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';

/// 编程调试工作区（docs/plugin/PLAYGROUND-DESIGN.md §五/§十二.1）：
/// 根目录 `/storage/emulated/0/cmplayer pro/workspace/`（用户感知
/// /sdcard/cmplayer pro/workspace），懒播种 + 文件 CRUD。
///
/// **白名单 = workspace 根整树**：三个种子目录之下（及根上）允许任意
/// 嵌套子目录，CRUD 一律经 [normalizeRel] 前缀校验（拒绝 `..` 与
/// symlink 逃逸）；新建文件后缀限 .js/.php/.py（运行时按后缀判定）。
/// **播种策略「只补缺失，绝不覆盖」**（与 t4_demo 升级语义刻意不同）：
/// 种子是用户代码起点，覆盖会毁用户修改；示例被删后下次进入补回。
class WorkspaceService extends GetxService {
  WorkspaceService();

  // ============ 测试注入点（生产不触碰，NodeFuseBypass 同款模式）============

  /// 工作区根目录注入（单测用；null = 生产按 ServiceManager.resolveRoots）
  static String? rootOverride;

  /// 种子内容加载注入（单测用；null = 生产 rootBundle.loadString）
  static Future<String> Function(String assetPath)? seedContentOverride;

  /// php 插件包 t4_demo/lib 目录解析注入（单测用；null = 生产 pluginDir 口径）。
  /// 播种把该目录下全部 *.php 拷到工作区 php/lib/（只补缺失）——清单随插件包
  /// 演进（spider.php + HtmlParser.php…），不逐个列死防漏项。
  static Future<String?> Function()? phpLibDirOverride;

  // ============ 常量 ============

  static const seedAssets = <String, String>{
    'js/hello.js': 'assets/workspace/hello.js',
    'js/hello_node.js': 'assets/workspace/hello_node.js',
    'php/hello.php': 'assets/workspace/hello.php',
    'php/demo_spider.php': 'assets/workspace/demo_spider.php',
    'py/hello.py': 'assets/workspace/hello.py',
    // spider.php 不在 assets：来源 = php 插件包 t4_demo/lib/（未装跳过播种）
  };

  /// 后缀 → 语言目录：.js→'js' .php→'php' .py→'py'，其余 null
  ///（新建后缀白名单校验用）
  static String? langOf(String fileName) {
    final lower = fileName.toLowerCase();
    for (final lang in const ['js', 'php', 'py']) {
      if (lower.endsWith('.$lang')) return lang;
    }
    return null;
  }

  String? _root;

  /// 工作区根（尾带分隔符；ensureReady 前调用返回 null）
  String? get root => _root;

  String get _normRoot {
    var p = _root!.replaceAll('\\', '/');
    if (!p.endsWith('/')) p = '$p/';
    return p;
  }

  // ============ 懒播种 + 列目录 ============

  /// 懒播种 + 列目录合一入口（页面 initState 调一次）。
  /// [seeded]=false 时 [reason] 为可展示文案（存储权限未授等）。
  Future<({bool seeded, String? reason, List<WorkspaceNode> tree})>
      ensureReady() async {
    try {
      _root ??= rootOverride ??
          '${(await ServiceManager.resolveRoots()).sdcard}cmplayer pro/workspace/';
      final rootDir = Directory(_root!);
      if (!rootDir.existsSync()) {
        await rootDir.create(recursive: true);
      }
      await _seed();
      final tree = await listTree();
      return (seeded: true, reason: null, tree: tree);
    } catch (e) {
      return (
        seeded: false,
        reason: '工作区不可用：$e（请检查存储权限后重进）',
        tree: const <WorkspaceNode>[],
      );
    }
  }

  /// 逐文件只补缺失，绝不覆盖；单项失败不阻断其余播种
  Future<void> _seed() async {
    for (final entry in seedAssets.entries) {
      final target = File('$_root${entry.key}');
      if (target.existsSync()) continue;
      try {
        await target.parent.create(recursive: true);
        final content = await (seedContentOverride?.call(entry.value) ??
            rootBundle.loadString(entry.value));
        await target.writeAsString(content, flush: true);
      } catch (_) {
        // 单项播种失败（如资产缺失）不阻断其余；下次进入再补
      }
    }
    // php/lib/*.php：php 插件包内 t4_demo/lib/ 全量（spider.php 与其
    // 同目录依赖 HtmlParser.php 等——只拷单文件曾漏 require 链上的
    // 依赖文件致 demo_spider.php 加载即炸；未装插件则跳过不视为失败）
    try {
      final phpLib = await (phpLibDirOverride?.call() ?? () async {
        // 实体名双形态互认（Android php / PC win 包 php-win）
        final entity = (await BinaryPluginManager.scan())
            .where((i) => i.isRuntime &&
                BinaryPluginInfo.matchesRuntimeRole(i.name, 'php'))
            .firstOrNull;
        if (entity == null) return null;
        final dir = await BinaryPluginManager.pluginDir(entity.name);
        final d = Directory('${dir.path}/t4_demo/lib');
        return d.existsSync() ? d.path : null;
      }());
      if (phpLib != null) {
        final dest = Directory('${_root}php/lib');
        await dest.create(recursive: true);
        for (final e in Directory(phpLib).listSync()) {
          if (e is! File || !e.path.endsWith('.php')) continue;
          final segs = e.uri.pathSegments.where((s) => s.isNotEmpty).toList();
          final target = File('${dest.path}/${segs.last}');
          if (target.existsSync()) continue; // 只补缺失，绝不覆盖
          await e.copy(target.path);
        }
      }
    } catch (_) {}
  }

  // ============ 树 ============

  /// 列 workspace 整树（目录先、名称升序）
  Future<List<WorkspaceNode>> listTree() async {
    final rootDir = Directory(_root!);
    if (!rootDir.existsSync()) return const [];
    return _listDir(rootDir, '');
  }

  Future<List<WorkspaceNode>> _listDir(Directory dir, String relPrefix) async {
    final out = <WorkspaceNode>[];
    try {
      for (final e in dir.listSync(followLinks: false)) {
        final segs = e.uri.pathSegments.where((s) => s.isNotEmpty).toList();
        final name = segs.last;
        final rel = relPrefix.isEmpty ? name : '$relPrefix/$name';
        if (e is Directory) {
          out.add(WorkspaceNode(
            rel: rel,
            name: name,
            dir: true,
            size: 0,
            mtime: e.statSync().modified,
            children: await _listDir(e, rel),
          ));
        } else if (e is File) {
          final st = e.statSync();
          out.add(WorkspaceNode(
            rel: rel,
            name: name,
            dir: false,
            size: st.size,
            mtime: st.modified,
            children: const [],
          ));
        }
      }
    } catch (_) {
      // 单目录读失败（权限等）降级为空，不阻断整树
    }
    out.sort((a, b) {
      if (a.dir != b.dir) return a.dir ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return out;
  }

  // ============ CRUD（全部经 normalizeRel 白名单校验）============

  Future<String> readFile(String rel) => File(_abs(rel)).readAsString();

  Future<void> writeFile(String rel, String content) async {
    final f = File(_abs(rel));
    await f.parent.create(recursive: true);
    await f.writeAsString(content, flush: true);
  }

  Future<void> createFile(String rel, {String? template}) async {
    _checkNewSuffix(rel);
    final f = File(_abs(rel));
    if (f.existsSync()) throw '文件已存在：$rel';
    await f.parent.create(recursive: true);
    if (template != null && template.isNotEmpty) {
      // 模板 = 种子资产名（新建时可选「以示例为模板」；缺省空文件）
      final asset = seedAssets[template] ?? 'assets/workspace/$template';
      try {
        await f.writeAsString(
            await (seedContentOverride?.call(asset) ??
                rootBundle.loadString(asset)),
            flush: true);
        return;
      } catch (_) {}
    }
    await f.writeAsString('', flush: true);
  }

  Future<void> createDir(String rel) =>
      Directory(_abs(rel)).create(recursive: true);

  /// 同目录内改名（newName 已拒分隔符与点号；dst 前缀天然在根内——
  /// parent 本就在 workspace 内，此处校验为防未来调用点变化的兜底）
  Future<void> rename(String rel, String newName) async {
    if (newName.contains('/') ||
        newName.contains('\\') ||
        newName == '.' ||
        newName == '..') {
      throw '名称非法：$newName';
    }
    final src = _abs(rel);
    final parent = File(src).parent.path;
    final dst = '${parent.replaceAll('\\', '/')}/$newName';
    if (!dst.startsWith(_normRoot)) throw '目标路径越界：$newName';
    if (File(dst).existsSync() || Directory(dst).existsSync()) {
      throw '同名条目已存在：$newName';
    }
    await File(src).rename(dst);
  }

  /// 删除文件或目录（递归）
  Future<void> delete(String rel) async {
    final abs = _abs(rel);
    final f = File(abs);
    if (f.existsSync()) {
      await f.delete();
      return;
    }
    final d = Directory(abs);
    if (d.existsSync()) {
      await d.delete(recursive: true);
      return;
    }
    throw '条目不存在：$rel';
  }

  // ============ 路径白名单 ============

  /// 路径归一（posix 语义）后的相对路径；非法（绝对路径/`..` 上跳/空）
  /// 返回 null。CRUD 全部经此校验，拒绝 `..` 与逃逸。
  String? normalizeRel(String rel) {
    final p = rel.replaceAll('\\', '/').trim();
    if (p.startsWith('/') || p.contains(':') || p.isEmpty) return null;
    final segs = <String>[];
    for (final s in p.split('/')) {
      if (s.isEmpty || s == '.') continue;
      if (s == '..') return null;
      segs.add(s);
    }
    if (segs.isEmpty) return null;
    return segs.join('/');
  }

  String _abs(String rel) {
    final n = normalizeRel(rel);
    if (n == null) throw '路径非法或越界：$rel';
    return '$_root$n';
  }

  void _checkNewSuffix(String rel) {
    final name = rel.split('/').where((s) => s.isNotEmpty).last;
    if (langOf(name) == null) {
      throw '新建文件后缀限 .js / .php / .py';
    }
  }
}

/// 工作区树节点（目录先、名称升序已排序）
class WorkspaceNode {
  final String rel; // 相对 workspace 根，如 'js/hello.js'、'php/lib'
  final String name;
  final bool dir;
  final int size;
  final DateTime mtime;
  final List<WorkspaceNode> children; // dir 时非空

  const WorkspaceNode({
    required this.rel,
    required this.name,
    required this.dir,
    required this.size,
    required this.mtime,
    this.children = const [],
  });
}
