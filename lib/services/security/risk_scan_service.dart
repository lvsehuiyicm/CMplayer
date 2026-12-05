import 'dart:io' show Directory, File, FileSystemException;

import 'package:ds_player/models/t4/t4.dart' show T4Site;
import 'package:ds_player/services/py_plugin/py_source_store.dart'
    show PySourceStore;
import 'package:ds_player/services/security/risk_detector.dart';
import 'package:ds_player/services/security/risk_rule.dart';
import 'package:ds_player/services/security/risk_rule_store.dart';
import 'package:ds_player/services/site/site_service.dart' show SiteController;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart'
    show getApplicationSupportDirectory;

/// 风险检测扫描服务（docs/security/SOURCE-RISK-CHECK-DESIGN.md）：
/// 本地脚本源枚举 → 源码路径映射 → RiskDetector 静态审计。纯 CPU 文本
/// 扫描（不跑源引擎/不跑 AI），单源毫秒级。
class RiskScanService {
  RiskScanService._();

  /// 风险检测目标全集（含 php 裸文件——Dart 侧无源类型按目录约定扫）。
  ///
  /// **逐项容错（2026-10-18 iQOO12Pro 实锤「点开始没反应」根因之一）**：
  /// 每个源的路径反解都会碰平台调用与 `listSync`（`getApplicationSupportDirectory`
  /// 平台通道、sdcard 目录权限、`appSupportDirPath` 未初始化等），任一处抛异常
  /// 在旧实现会让整个 `collectTargets()` 失败 → `start()` 抛出 → 按钮侧无任何
  /// 反馈，表现就是「点了没反应」。现在单个源失败只跳过该源并记日志。
  static Future<List<RiskTarget>> collectTargets() async {
    final out = <RiskTarget>[];
    for (final s in SiteController.to.sites) {
      try {
        final t = await _targetOf(s);
        if (t != null) out.add(t);
      } catch (e) {
        debugPrint('[risk-scan] 目标反解失败（跳过）key=${s.key}: $e');
      }
    }
    try {
      out.addAll(await _phpTargets());
    } catch (e) {
      debugPrint('[risk-scan] php 目录扫描失败（跳过）: $e');
    }
    return out;
  }

  static Future<RiskTarget?> _targetOf(T4Site s) async {
    final st = s.sourceType;
    final api = s.api.trim();
    switch (st) {
      case 'py-local':
        // 路径反解（stem → .so>.pyc>.py 优先级；api 自 2.1.21 起也是文件
        // 路径，但反解仍走 localSourcePath——子目录源只认得到它）
        return RiskTarget._(site: s, path: PySourceStore.localSourcePath(s.key), lang: 'py');
      case 'py-online':
        // <appSupport>/py_cache/<sha256>.py（site box pyCacheIndex）
        final info = PySourceStore.cacheInfo(s.key);
        final sha = info?['sha256']?.toString();
        if (sha == null || sha.isEmpty) return null;
        final f = File('${(await PySourceStore.cacheDir()).path}/$sha.py');
        return RiskTarget._(site: s, path: f.existsSync() ? f.path : null, lang: 'py');
      case 'drpy3-local':
      case 'qjs-local':
        // api 即文件绝对路径
        return RiskTarget._(site: s, path: api, lang: 'js');
      case 'qjs-online':
        // dr2 本地源 = qjs-online + drpy2://bundled 哨兵 api + ext 本地路径
        if (api.startsWith('drpy2://')) {
          final ext = s.ext.trim();
          if (ext.startsWith('file://')) {
            return RiskTarget._(site: s, path: ext.substring(7), lang: 'js');
          }
          if (ext.isNotEmpty && !ext.startsWith('http')) {
            return RiskTarget._(site: s, path: ext, lang: 'js');
          }
          return null; // dr2 bundled 适配包（壳子资产，不在检测范围）
        }
        // js 在线：<appSupport>/js_cache/<safeKey>/ 落盘缓存
        final support = await getApplicationSupportDirectory();
        final safe = s.key.replaceAll(RegExp(r'[^\w.-]'), '_');
        final dir = Directory('${support.path}/js_cache/$safe');
        if (!dir.existsSync()) return null;
        final js = dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.js'))
            .map((e) => e.path)
            .firstOrNull;
        return RiskTarget._(site: s, path: js, lang: 'js');
      case 'web':
        // 本地 html：api 即文件/目录路径
        if (api.isNotEmpty && !api.startsWith('http')) {
          return RiskTarget._(site: s, path: api, lang: 'html');
        }
        // 注入型 web 源：本地可扫代码是 ext 的 .js（.web.json 伴生）
        final ext = s.ext.trim();
        if (ext.startsWith('file://')) {
          return RiskTarget._(site: s, path: ext.substring(7), lang: 'js');
        }
        return null; // 第三方站（无可扫本地代码）
      default:
        return null; // t4/cms/json/drpy3-online（无磁盘脚本缓存）等
    }
  }

  static Future<List<RiskTarget>> _phpTargets() async {
    // php：ImportGate 落盘约定 <spider 根>/php/（PySourceStore.localDirPath
    // 即 <spider>/hipy——去尾段即 spider 根，两端路径口径同源）
    final root =
        PySourceStore.localDirPath.replaceFirst(RegExp(r'[/\\]hipy$'), '');
    final dir = Directory('$root/php');
    // existsSync 在无权限时返回 false（不抛），但 listSync 会抛
    // FileSystemException——权限受限机型（Android 13+ 未授全盘）直接兜空
    if (!dir.existsSync()) return const [];
    final List<dynamic> entries;
    try {
      entries = dir.listSync();
    } on FileSystemException catch (e) {
      debugPrint('[risk-scan] php 目录不可读（权限？）: $e');
      return const [];
    }
    return [
      for (final f in entries.whereType<File>())
        if (f.path.toLowerCase().endsWith('.php'))
          RiskTarget._(site: null, path: f.path, lang: 'php'),
    ];
  }

  /// 扫描单目标：读文件 → 判二进制 → 引擎审计。
  /// skipped 场景（文件缺失/二进制/路径空）带 reason 返回
  static RiskScanOutcome scan(RiskTarget t, RiskRulePack pack) {
    final path = t.path;
    if (path == null || path.isEmpty) {
      return RiskScanOutcome.skipped(t, '无本地源码文件');
    }
    final f = File(path);
    if (!f.existsSync()) {
      return RiskScanOutcome.skipped(t, '源码文件不存在');
    }
    final String code;
    try {
      code = RiskRuleStore.readSourceText(path);
    } on FormatException {
      return RiskScanOutcome.skipped(t, '二进制源（pyc/so）不支持静态扫描');
    } catch (e) {
      return RiskScanOutcome.skipped(t, '读取失败：$e');
    }
    final result = RiskDetector.detect(code, t.lang, pack);
    debugPrint(
      '[risk-scan] ${t.label} → ${result.verdict.name} '
      '(${result.score}/100, ${result.findings.length} findings)',
    );
    return RiskScanOutcome(t, result);
  }
}

/// 检测目标：site 为 null = 无站点实体的裸文件（php 目录扫描）
class RiskTarget {
  RiskTarget._({required this.site, required this.path, required this.lang});
  final T4Site? site;
  final String? path;
  final String lang; // py/js/php/html

  String get label => site?.name ?? (path?.split(RegExp(r'[/\\]')).last ?? 'php');
  String get siteKey =>
      site?.key ?? 'php_${path?.hashCode.toRadixString(36) ?? '0'}';
}

class RiskScanOutcome {
  RiskScanOutcome(this.target, this.result) : skippedReason = null;
  RiskScanOutcome.skipped(this.target, this.skippedReason) : result = null;

  final RiskTarget target;
  final RiskResult? result; // null = skipped
  final String? skippedReason;
}
