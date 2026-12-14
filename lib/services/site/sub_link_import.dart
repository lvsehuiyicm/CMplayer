import 'dart:async' show TimeoutException;
import 'dart:io' show File, HttpStatus, HttpHeaders;
import 'dart:typed_data'
    show BytesBuilder, Uint8List;

import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/infra/storage_permission.dart';

/// dsplayer://sub 订阅深链的解析与下载（lang=语言类型、name=文件名、url=直链）。
/// 壳子通用能力：识别链接 → 用户确认 → 下载 → 落盘 sdcard/cmplayer pro，
/// 与具体插件无关（py/ds/catvod… 等消费端各自扫描执行落盘文件）。
/// - lang 枚举：ds/dr2/dr3/js/hipy/catvod/php/json/jx/txt/html（docs/ui/IMPORT-AUTO-ROUTE-DESIGN.md §六；
///   与 ImportGateActivity.SUB_LANGS 两处同步改；py 为 hipy 别名）
/// - 目录映射：json → /sdcard/cmplayer pro/json、jx → /sdcard/cmplayer pro/jx、
///   ds → /sdcard/cmplayer pro/server/node/drpy-node/spider/js（drpyS 服务端源目录）、
///   其余 → /sdcard/cmplayer pro/spider/{lang}（目录不存在自动创建）
/// - 文件名：name 自带后缀照用，无后缀按 lang 智能补齐（.js/.json/.py/.php）
abstract final class SubLinkImport {
  static const supportedLangs = <String>{
    'ds', 'dr2', 'dr3', 'js', 'hipy', 'catvod', 'php', 'json', 'jx', 'txt',
    'html',
  };

  // 审计 A：函数体守卫覆盖三通道（UI 手势/UiActions/adb）防重复弹出/重复 fetch
  static bool _inFlight = false;

  /// 深链分发入口（外部 intent 接收端调用）：校验 → 权限 → 弹窗确认
  /// （展示下载地址与存储位置，同名覆盖有提示）→ 下载 → 落盘 → toast。
  static Future<void> confirmAndFetch(Map<String, dynamic> args) {
    if (_inFlight) return Future.value();
    _inFlight = true;
    // 守卫复位必须 whenComplete：覆盖整个确认框+fetch 流程，try/finally 不可用（async 体提前 return）
    return _confirmAndFetch(args).whenComplete(() => _inFlight = false);
  }

  static Future<void> _confirmAndFetch(Map<String, dynamic> args) async {
    final lang = args['lang']?.toString() ?? '';
    final name = args['name']?.toString() ?? '';
    final url = args['url']?.toString() ?? '';
    final r = resolve(lang, name, url);
    if (r.reason != null) {
      SmartDialog.showToast('订阅链接无效：${r.reason}');
      return;
    }
    if (!await StoragePermission.has()) {
      // 完整授权流程（含 SAF 文件夹授权兜底——幽灵态设备系统页无效）
      final err = await StoragePermission.ensureCompatible();
      if (err != null) {
        SmartDialog.showToast(err);
        return;
      }
    }
    final exists = File(r.target).existsSync();
    final ok = await SmartDialog.show<bool>(
      builder: (ctx) => AlertDialog(
        title: const Text('检测到订阅源',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        content: Text(
          '下载地址\n$url\n\n存储位置\n${r.target}'
          '${exists ? '\n\n⚠ 同名文件已存在，保存将覆盖。' : ''}',
          style: const TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () =>
                SmartDialog.dismiss(status: SmartStatus.dialog, result: false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                SmartDialog.dismiss(status: SmartStatus.dialog, result: true),
            child: const Text('下载'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final bytes = await fetch(url);
      final f = File(r.target);
      f.parent.createSync(recursive: true); // 目录不存在自动创建
      f.writeAsBytesSync(bytes);
      SmartDialog.showToast(
          '已保存：${r.dir}/${r.fileName}（${humanSize(bytes.length)}）');
    } catch (e) {
      SmartDialog.showToast('订阅源下载失败：$e');
    }
  }

  /// 字节数 human 化（toast 展示）
  static String humanSize(int bytes) {
    if (bytes < 1024) return '${bytes}B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)}KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)}MB';
  }

  /// lang → 存储目录（绝对路径）。py/hipy 走 PySourceStore.localDirPath
  /// 平台分叉（PC = `<appSupport>/sdcard/cmplayer pro/spider/hipy` 桌面模拟根
  /// 并被扫描消费；PC-PLUGIN-DESIGN §4.7 旧口径在 Windows 会把 /sdcard
  /// 解释为当前盘符根静默写错位置，PC-PY-EXEC-DESIGN §5.5-4）。其余 lang
  /// 的桌面化属 PC-PLUGIN-DESIGN §4.7 既定范围，本设计不扩散。
  static String dirOf(String lang) {
    switch (lang) {
      case 'py' || 'hipy':
        return PySourceStore.localDirPath;
      case 'json':
        return '/sdcard/cmplayer pro/json';
      case 'jx':
        return '/sdcard/cmplayer pro/jx';
      case 'ds':
        // drpyS（T4 node 服务）的源目录，由服务端扫描消费
        return '/sdcard/cmplayer pro/server/node/drpy-node/spider/js';
      case 'html':
        // Web 源本地目录（.html/.htm 单文件与 *.web.json 清单），
        // syncWebLocalSources 扫描入库（docs/web/WEB-SOURCE-DESIGN.md §3.2）
        return '/sdcard/cmplayer pro/spider/html';
      default:
        return '/sdcard/cmplayer pro/spider/$lang';
    }
  }

  /// lang → 无后缀时智能补的后缀（dr2/dr3/js 均为 js 引擎源）
  static String extOf(String lang) => switch (lang) {
        'json' || 'jx' => '.json',
        'hipy' => '.py',
        'php' => '.php',
        'txt' => '.txt',
        'html' => '.html',
        _ => '.js',
      };

  /// name 规整：剥路径成分、拒危险名、无后缀按 lang 补齐。非法返回 ''。
  static String fileNameOf(String rawName, String lang) {
    var n = rawName.replaceAll('\\', '/').trim();
    final slash = n.lastIndexOf('/');
    if (slash >= 0) n = n.substring(slash + 1).trim();
    if (n.isEmpty || n == '.' || n == '..') return '';
    final dot = n.lastIndexOf('.');
    // 已带后缀：点号后 1-4 个字符视为后缀（.js/.json/.php/.py/.txt 等；
    // v1.2.3beta 这类版本串点后超长不算后缀，照常补齐）
    final hasExt = dot > 0 && (n.length - dot) <= 5;
    return hasExt ? n : '$n${extOf(lang)}';
  }

  /// 直链下载。不走 T4Request.dio：全局 responseDecoder 会把响应 utf8
  /// 解码成 String，破坏原始字节（真机实锤，同 py 源脚本下载约定）——
  /// 裸 HttpClient 取原始字节。
  static Future<Uint8List> fetch(String url) async {
    final client = AppHttpClient.create();
    try {
      final auth = withBasicAuthUrl(url);
      final req = await client.getUrl(Uri.parse(auth.url));
      req.headers.set(HttpHeaders.userAgentHeader, 'CMplayer/2.0');
      auth.headers?.forEach(req.headers.set);
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode != HttpStatus.ok) {
        throw Exception('HTTP ${res.statusCode}');
      }
      final builder = BytesBuilder();
      await for (final chunk in res) {
        builder.add(chunk);
      }
      return builder.takeBytes();
    } on TimeoutException {
      throw Exception('下载超时（30s）');
    } finally {
      client.close();
    }
  }

  /// 校验 + 计算落盘目标。reason 非 null 表示链接参数非法（含原因文案）。
  static ({String? reason, String dir, String fileName, String target}) resolve(
    String lang,
    String name,
    String url,
  ) {
    var l = lang.trim().toLowerCase();
    // 存量链接兼容：py 已并入 hipy（spider/py 目录取消，docs §二）
    if (l == 'py') l = 'hipy';
    if (!supportedLangs.contains(l)) {
      return (
        reason: '不支持的 lang：$lang（支持 ${supportedLangs.join('/')}）',
        dir: '',
        fileName: '',
        target: '',
      );
    }
    final fileName = fileNameOf(name, l);
    if (fileName.isEmpty) {
      return (reason: '文件名不合法', dir: '', fileName: '', target: '');
    }
    final u = url.trim();
    if (u.isEmpty || !(u.startsWith('http://') || u.startsWith('https://'))) {
      return (reason: '下载地址不合法', dir: '', fileName: '', target: '');
    }
    final dir = dirOf(l);
    return (reason: null, dir: dir, fileName: fileName, target: '$dir/$fileName');
  }
}
