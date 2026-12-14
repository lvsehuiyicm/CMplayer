import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:ds_player/services/infra/asset_pack.dart';
import 'package:ds_player/http/browser_ua.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/local_path.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

/// QJS 引擎管理器（Stage 5b 起内置：quickjs_bridge.so 随主程序打包，
/// 不再走独立插件 APK）：解析 so 路径 / 提供源缓存目录与网关代理基址
///（docs/plugin/QJS-PLUGIN-DESIGN.md §5.2）。
///
/// so 加载本身发生在 worker isolate（QjsBridge.open 绝对路径），UI isolate
/// 只负责把路径解析出来，不加载。
///
/// lib 解析决策链（Stage 5b 内置后）：
/// ① files 目录显式换 so（plugins/qjs，调试通道，内容一致时优先）；
/// ② 桌面内置 dll / 市场插件 qjs-win（Windows 专属）；
/// ③ 主程序自己的 nativeLibraryDir（Android 内置 so，经 queryNativeLibDir
///     查本包——本包证书即 PINNED 证书，通道信任校验直接通过）。
class QjsPluginManager {
  QjsPluginManager._();
  static final QjsPluginManager instance = QjsPluginManager._();

  /// 内置 so 名（主程序 jniLibs/arm64-v8a/libquickjs_bridge.so）
  static const libName = 'libquickjs_bridge.so';

  /// 内置 dll 文件名（PC 形态，docs/plugin/PC-PLUGIN-DESIGN.md §4.1）：
  /// 随安装包分发在 exe 同目录，FFI 默认链可直接命中
  static const bundledDllName = 'quickjs_bridge.dll';

  /// 市场插件 qjs-win 目录名（native-lib 形态，PC 拆包 §5.1；
  /// plugin.json name 与市场条目 id 同名，probeLocal 按 scan name 对账）
  static const marketDir = 'qjs-win';

  static const _channel = MethodChannel('com.dsplayer/kernel_plugin');

  /// 主程序自己的包名（release com.cmplayer.tv；debug 带 .debug 后缀）——
  /// 内置形态下 so 探测改查本包（PackageInfo 读实际包名，debug 亦可用）；
  /// 本包证书即 PINNED 证书，queryNativeLibDir 的信任校验直接通过。
  static String? _hostPackage;
  static Future<String> _hostPackageName() async {
    final cached = _hostPackage;
    if (cached != null) return cached;
    final info = await PackageInfo.fromPlatform();
    return _hostPackage = info.packageName;
  }

  /// 探测结果缓存（invalidate 重新探测）。
  Map<String, dynamic>? _info;
  String? _filesLibPath;

  /// 内置 dll（exe 同目录，随安装包分发；仅桌面探测）。探测优先级在
  /// files 导入之后——files 是「显式换 dll」通道，覆盖内置
  String? _bundledLibPath;

  /// 市场插件 dll（plugins/qjs-win/bin/，Windows 专属；优先级最高——
  /// release 本体剔除内置 dll 后它是正式分发形态，files 退居调试通道）
  String? _marketLibPath;

  /// 市场插件包内 plugin.json 版本（pluginVersion/version；未装 null），
  /// 此处轻量直读 plugin.json，不走集中式元数据读取
  String? _marketVersion;
  bool _probed = false;

  /// 是否可用（APK 已装或 files 目录导入或内置 dll 或市场插件）。
  Future<bool> isAvailable() async => await resolveLibPath() != null;

  /// files 目录（`plugins/qjs`，插件标准 PLUGIN-DESIGN §八）是否已有固化/导入的 so/dll。
  /// 卡片来源展示（内置 / 应用内目录）用；内置态不置此位。
  Future<bool> isFilesInstalled() async {
    await _probe();
    return _filesLibPath != null;
  }

  /// 内置 dll 是否命中（桌面专属形态；[probe] 之后同步读取）。
  bool get isBundledInstalled => _bundledLibPath != null;

  /// 内置 dll 绝对路径（未命中 null）。
  String? get bundledLibPath => _bundledLibPath;

  /// 市场插件 qjs-win 是否命中（[probe] 之后同步读取）。
  bool get isMarketInstalled => _marketLibPath != null;

  /// 市场插件版本（卡片/更新判定用；未装 null）。
  String? get marketVersion => _marketVersion;

  /// files 目录导入是否命中（不含内置；[probe] 之后同步读取）——
  /// 卡片「应用内目录」来源判定（filesInstalled 聚合语义已并入内置态）
  bool get isFilesLibInstalled => _filesLibPath != null;

  /// 解析 so 绝对路径；不可用返回 null。
  /// 探测序（Stage 5b 内置后）：市场插件（Windows）→ files 目录导入 →
  /// exe 同目录内置 dll（桌面）→ 主程序 nativeLibraryDir（Android 内置）。
  /// 桌面（Windows）：市场插件 qjs-win 是正式分发形态（优先）；
  /// files 放 quickjs_bridge.dll 为显式换 dll 调试通道；内置 dll 兜底
  /// （debug 开发态，release 出包不含）。
  Future<String?> resolveLibPath() async {
    await _probe();
    if (_marketLibPath != null) return _marketLibPath;
    if (_filesLibPath != null) {
      // 并存仲裁（2026-10-01 荣耀实锤）：APK 升级后 files 旧 so 恒优先 →
      // 新本体 lookup 新符号炸（dr3 全红）。内置形态下仲裁对象改为内置 so：
      // files 与内置 so 内容一致时维持 files 优先（零变化）；不一致时优先
      // 内置（其 so 与本体版本恒匹配——升本体即用新版）并打日志提示重新固化。
      final builtinSo = _builtinSoPath();
      if (builtinSo == null) return _filesLibPath; // 无内置 so：files 唯一来源
      if (_soContentSame(_filesLibPath!, builtinSo)) return _filesLibPath;
      debugPrint('[qjs] files so 与内置 so 不一致，已优先内置版本'
          '（$builtinSo）；如需自定义 so 请重新导入/固化');
      return builtinSo;
    }
    // 内置 dll（桌面）：files 导入不存在时兜底（files 优先=显式换 dll 通道）
    if (_bundledLibPath != null) return _bundledLibPath;
    return _builtinSoPath();
  }

  /// 主程序 nativeLibraryDir 内的 so 路径（Android 内置形态；不存在时 null）。
  String? _builtinSoPath() {
    final libDir = _info?['libDir'] as String?;
    if (libDir == null || libDir.isEmpty) return null;
    final p = '$libDir/$libName';
    return File(p).existsSync() ? p : null;
  }

  /// 内容指纹比对：size 相同 + 首 1MB md5 相同（so 差异基本集中在头部段，
  /// 前缀抽样足够分辨版本；全量 hash 每次调用太贵）。
  bool _soContentSame(String a, String b) {
    try {
      final fa = File(a), fb = File(b);
      if (!fa.existsSync() || !fb.existsSync()) return false;
      final sa = fa.statSync(), sb = fb.statSync();
      if (sa.size != sb.size) return false;
      const sample = 1024 * 1024;
      final raf = fa.openSync(), rbf = fb.openSync();
      try {
        final n = sample < sa.size ? sample : sa.size;
        raf.setPositionSync(0);
        rbf.setPositionSync(0);
        final ba = raf.readSync(n);
        final bb = rbf.readSync(n);
        return crypto.md5.convert(ba).toString() ==
            crypto.md5.convert(bb).toString();
      } finally {
        raf.closeSync();
        rbf.closeSync();
      }
    } catch (_) {
      return false; // 比对失败按不一致处理（优先 APK，恒与版本匹配）
    }
  }

  /// 在途探测（并发合流）：此前入口即置 `_probed=true`，并发调用方（启动
  /// 时 drpy3_local 扫描后 11 路 evict 齐发）在探测完成前直接返回 →
  /// resolveLibPath 拿到 null → 误报「未安装 QJS 引擎插件」（2026-10-15
  /// 真机实锤）。改为共享同一个 Future，探测完成前所有调用方等它。
  Future<void>? _probing;

  Future<void> _probe() {
    if (_probed) return Future.value();
    return _probing ??= _probeInner().whenComplete(() {
      _probed = true;
      _probing = null;
    });
  }

  Future<void> _probeInner() async {
    // 1) 市场插件 qjs-win（Windows 专属，PC 拆包 §5.2——最高优先）：
    // plugins/qjs-win/bin/quickjs_bridge.dll + plugin.json 版本。
    // 顺带清理两段式卸载的残留目录（uninstallWin 的第二段——此时若
    // dll 未加载删除必成；仍加载中则留着下次再试，幂等无害）
    if (Platform.isWindows) {
      try {
        final support = await getApplicationSupportDirectory();
        _sweepUninstalledDirs(support.path);
        final dir = Directory('${support.path}/plugins/$marketDir');
        final dll = File('${dir.path}/bin/$bundledDllName');
        if (dll.existsSync()) {
          _marketLibPath = dll.path;
          final meta = File('${dir.path}/plugin.json');
          if (meta.existsSync()) {
            final v = JsonUtils.parseMap(meta.readAsStringSync());
            final ver = (v?['pluginVersion'] ?? v?['version'])?.toString() ?? '';
            _marketVersion = ver.isEmpty ? null : ver;
          }
        }
      } catch (_) {}
    }
    // 2) files 目录导入形态（免 APK，桌面同路径哲学）
    try {
      final support = await getApplicationSupportDirectory();
      final dir = Directory(
          '${support.path}/plugins/qjs');
      if (dir.existsSync()) {
        for (final name in [libName, bundledDllName]) {
          final f = File('${dir.path}/$name');
          if (f.existsSync()) {
            _filesLibPath = f.path;
            break;
          }
        }
      }
    } catch (_) {}
    // 3) 内置 dll（桌面专属，PC-PLUGIN-DESIGN §4.1-2）：exe 同目录
    // quickjs_bridge.dll（CMake install 随安装包分发，debug 开发态）。
    // files 未命中才探测
    if (!Platform.isAndroid && !Platform.isIOS && _filesLibPath == null) {
      try {
        final f = File(
          '${path.dirname(Platform.resolvedExecutable)}/$bundledDllName',
        );
        if (f.existsSync()) _bundledLibPath = f.path;
      } catch (_) {}
    }
    // 4) 内置 so（Android）：查主程序自己的 nativeLibraryDir——无论
    // files 是否命中都查询（files 与内置并存时仲裁依赖 _info 恒有值）。
    // so 路径解析仍 files 优先（resolveLibPath），此处只补齐内置元数据。
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      final res = await _channel.invokeMethod<Map>('queryNativeLibDir', {
        'package': await _hostPackageName(),
        'lib': libName,
      });
      _info = res?.cast<String, dynamic>();
    } catch (_) {
      _info = null;
    }
  }

  /// 内置 so 元数据（主程序 nativeLibraryDir + 包版本；Stage 5b 起查本包，
  /// pluginVersion 为空——内置 so 无独立版本元数据，见 libVersionForCache）。
  Future<Map<String, dynamic>?> pluginInfo() async {
    await _probe();
    return _info;
  }

  /// so 版本指纹（bytecode 缓存键成分，docs/plugin/DR2-OPT-DESIGN.md W7）：
  /// quickjs bytecode 无跨版本兼容保证，插件升级/so 更换后旧 .bb 必须失效。
  /// 市场插件用包内 pluginVersion；files 导入、内置 dll 与内置 so 无版本
  /// 元数据 → 统一 size+mtime（so 升级=安装包覆盖 mtime 变，旧缓存自动
  /// 失效——恒值分支会让 dr2/dr3 源拿到错乱字节码，
  /// PC-PLUGIN-DESIGN §4.1-3 已废除）；探测失败兜底 'unknown'。
  Future<String> libVersionForCache() async {
    try {
      final info = await pluginInfo();
      final v = info?['pluginVersion']?.toString() ?? '';
      if (v.isNotEmpty) return 'v$v';
      final mv = _marketVersion;
      if (mv != null && mv.isNotEmpty) return 'v$mv';
      final libPath = _marketLibPath ??
          _filesLibPath ??
          _bundledLibPath ??
          await resolveLibPath();
      if (libPath != null) {
        final f = File(libPath);
        if (f.existsSync()) {
          final st = f.statSync();
          return 'files_${st.size}_${st.modified.millisecondsSinceEpoch}';
        }
      }
    } catch (_) {}
    return 'unknown';
  }

  /// 卸载市场插件 qjs-win（Windows 专属）。**dll 已被本进程加载时直接
  /// 删除必被拒（WinError 5，2026-10-10 实锤）**——两段式：直接删除失败
  /// 时改名为 `qjs-win.uninstalled-<ts>` 挪出探测路径（NTFS 允许 rename
  /// 加载中的 PE，Windows 自更新同款机制），立即视为已卸载；残留目录由
  /// [_probe] 下次探测时清理（彼时未加载删除必成）。返回 null=成功。
  Future<String?> uninstallWin() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/plugins/$marketDir');
    if (!dir.existsSync()) return null;
    try {
      dir.deleteSync(recursive: true);
      return null;
    } catch (_) {
      // dll 加载态：走两段式
    }
    final trash = Directory(
        '${support.path}/plugins/$marketDir.uninstalled-${DateTime.now().millisecondsSinceEpoch}');
    try {
      dir.renameSync(trash.path);
      return null;
    } catch (e) {
      return '卸载失败：$e（引擎占用中，请重启应用后再试）';
    }
  }

  /// 清理两段式卸载残留（uninstalled-* 目录；幂等，删除失败留待下次）
  void _sweepUninstalledDirs(String supportPath) {
    try {
      final plugins = Directory('$supportPath/plugins');
      if (!plugins.existsSync()) return;
      for (final e in plugins.listSync()) {
        if (e is! Directory) continue;
        final n = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (n.startsWith('$marketDir.uninstalled-')) {
          try {
            e.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<void> invalidateInfo() async {
    _info = null;
    _filesLibPath = null;
    _bundledLibPath = null;
    _marketLibPath = null;
    _marketVersion = null;
    _probed = false;
    _probing = null;
  }

  /// 源缓存目录：`<appSupport>/js_cache/<siteKey>/`。
  Future<String> cacheDirFor(String siteKey) async {
    final support = await getApplicationSupportDirectory();
    final safe = siteKey.replaceAll(RegExp(r'[^\w.-]'), '_');
    final dir = Directory('${support.path}/js_cache/$safe');
    try {
      dir.createSync(recursive: true);
    } catch (_) {}
    return dir.path;
  }

  /// 缓存根目录 `<appSupport>`（进程隔离 Phase C：引擎进程的 proxy 槽文件落
  /// `<root>/qjs_proxy/`；引擎进程不调 path_provider，由宿主解析后经 IPC 注入）
  Future<String> cacheRootPath() async {
    final support = await getApplicationSupportDirectory();
    return support.path;
  }

  /// 内置 drpy2 适配包（quickjs 本地版，含 htmlParser/jinja/模板 等
  /// 依赖闭包）解压到本地；在线 dr2 源的 api 含 `drpy2` 时由
  /// QjsRunnerPool 拦截改走本地（在线引擎未做 quickjs 宿主适配，
  /// 缺 pdfh/pdfa 等全局，真机实锤）。返回本地 drpy2.min.js 路径。
  ///
  /// marker 内容 = 全部 asset 文件的 size+md5 联合指纹：assets 随版本
  /// 更新后指纹变化自动触发重解压（旧实现恒写 "1"，适配包升级后老设备
  /// 永远用旧解压缓存）。
  Future<String> ensureBundledDrpy2() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/qjs_bundled/drpy2');
    final marker = File('${dir.path}/.bundled');
    // asset 文件名 → 落盘名（assets 避免中文文件名，落盘保留原名以
    // 满足相对 import 路径）。与 packages/test/lib 开发源同序同集，
    // 一致性由 test/dr2_assets_sync_test.dart 守卫。
    const files = {
      'drpy2.min.js': 'drpy2.min.js',
      'jinja.js': 'jinja.js',
      'template.js': '模板.js',
      'htmlParser.js': 'htmlParser.js',
      'crypto-d2.min.js': 'crypto-d2.min.js',
      'jsencrypt-d2.min.js': 'jsencrypt-d2.min.js',
      'jsonpathplus.min.js': 'jsonpathplus.min.js',
      'url_join.js': 'url_join.js',
      'json5.umd.js': 'json5.umd.js',
    };
    // 先算联合指纹（size+md5 逐文件拼接后再整体 sha1）。
    final fingerprintParts = <int>[];
    final loaded = <String, Uint8List>{};
    for (final name in files.keys) {
      // 加密资产包（2026-10-21 第二批）：dr2 适配包是规则引擎本体，
      // 破解版丢了它就跑不了 dr2 源。解密失败 → 抛错（fail closed）。
      final text = await AssetPack.read('assets/qjs/drpy2/$name');
      if (text == null) {
        throw StateError('drpy2 asset unavailable: $name');
      }
      final bytes = Uint8List.fromList(utf8.encode(text));
      loaded[name] = bytes;
      fingerprintParts
        ..addAll(utf8.encode(name))
        ..addAll(utf8.encode('${bytes.length}:'))
        ..addAll(crypto.md5.convert(bytes).bytes);
    }
    final fingerprint = crypto.sha1.convert(fingerprintParts).toString();
    if (marker.existsSync() && marker.readAsStringSync().trim() == fingerprint) {
      return '${dir.path}/drpy2.min.js';
    }
    await dir.create(recursive: true);
    for (final entry in files.entries) {
      await File('${dir.path}/${entry.value}')
          .writeAsBytes(loaded[entry.key]!, flush: true);
    }
    marker.writeAsStringSync(fingerprint, flush: true);
    return '${dir.path}/drpy2.min.js';
  }

  /// 内置 cat 生态库（OK影视 / 蜜果盒子同款 `assets/js/lib/`）解压到本地。
  ///
  /// cat 格式 js 源靠 `assets://js/lib/<库>` import 公共库（cat.js、
  /// cheerio、crypto-js、gbk、http、spider、similarity、jquery、pako、
  /// node-rsa、net.js、utils.js、模板.js，以及蜜果盒子 lib/ 同款的
  /// drpy2.min.js、jinja.js、jsencrypt.js、json5.js、template.js）；此前引擎只在用户另装的 sdcard catLib 库包里找，没装就
  /// 返回空模块，源打不开。本方法把随包的这套库解压到应用私有目录，作
  /// [assetLibDirs] 的回落候选——用户装了 catLib 库包仍优先用他的。
  ///
  /// marker 与 drpy2 同款：全部 asset 文件的 size+md5 联合指纹（sha1），
  /// assets 随版本更新后自动重解压。
  ///
  /// 失败策略与 drpy2 不同：drpy2 资产缺失抛错（只影响 drpy2 源）；
  /// 这里返回 ''（[assetLibDirs] 会滤掉），避免一次资产缺失拖垮全部
  /// QJS 源——assetLibDirs 在每次 QJS spawn 都被调用。
  Future<String> ensureBundledCatLib() async {
    const files = <String>[
      'cat.js',
      'cheerio.min.js',
      'crypto-js.js',
      'gbk.js',
      'http.js',
      'similarity.js',
      'spider.js',
      'jquery.min.js',
      'pako.min.js',
      'node-rsa.js',
      'net.js',
      'utils.js',
      '模板.js',
      'drpy2.min.js',
      'jinja.js',
      'jsencrypt.js',
      'json5.js',
      'template.js',
    ];
    try {
      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}/qjs_bundled/catlib');
      final marker = File('${dir.path}/.bundled');
      final fingerprintParts = <int>[];
      final loaded = <String, Uint8List>{};
      for (final name in files) {
        final text = await AssetPack.read('assets/qjs/catlib/$name');
        if (text == null) {
          debugPrint('[qjs] catlib asset unavailable: $name');
          return '';
        }
        final bytes = Uint8List.fromList(utf8.encode(text));
        loaded[name] = bytes;
        fingerprintParts
          ..addAll(utf8.encode(name))
          ..addAll(utf8.encode('${bytes.length}:'))
          ..addAll(crypto.md5.convert(bytes).bytes);
      }
      final fingerprint = crypto.sha1.convert(fingerprintParts).toString();
      if (marker.existsSync() && marker.readAsStringSync().trim() == fingerprint) {
        return dir.path;
      }
      await dir.create(recursive: true);
      for (final entry in loaded.entries) {
        await File('${dir.path}/${entry.key}')
            .writeAsBytes(entry.value, flush: true);
      }
      marker.writeAsStringSync(fingerprint, flush: true);
      return dir.path;
    } catch (e) {
      debugPrint('[qjs] ensureBundledCatLib failed: $e');
      return '';
    }
  }

  /// 源的代理基址（统一事实源见 [LocalGatewayPort.proxyBase]）。
  /// 网关未启动返回空串（host_api 回退默认，源内 js2Proxy 功能降级）。
  Future<String> proxyBaseFor(String siteKey) async =>
      LocalGatewayPort.proxyBase(siteKey) ?? '';

  /// 源请求附加头（UA 兜底）。
  Future<Map<String, String>> workerHeaders() async =>
      {'user-agent': BrowserUa.android13};

  /// `assets://` 库目录候选（cat 源生态库导入，resolveAssetModule 文档）。
  /// catLib 库包（市场 type=source，target=dsplayer）安装落点
  /// `<sdcard根>/cmplayer pro/catLib/`；桌面 sdcard 模拟根 = appSupport/sdcard
  ///（2026-10-10 扁平化，与移动端逐段对应）。worker isolate 读不到
  /// path_provider，须在 spawn 前于宿主解析注入。
  ///
  /// 第二候选是随包内置的 cat 生态库（[ensureBundledCatLib] 解压到
  /// `<appSupport>/qjs_bundled/catlib/`）：用户没装 catLib 库包时回落
  /// 到它，cat 格式 js 源开箱即用；用户装了仍优先用他的（探测顺序）。
  /// 内置资产缺失时 [ensureBundledCatLib] 返回 ''，此处滤掉，只剩
  /// 用户库包，等同旧行为。
  Future<List<String>> assetLibDirs() async {
    final support = await getApplicationSupportDirectory();
    final sdcard = Platform.isAndroid ? '/storage/emulated/0/' : '${support.path}/sdcard/';
    final bundled = await ensureBundledCatLib();
    final dirs = ['${sdcard}cmplayer pro/catLib'];
    if (bundled.isNotEmpty) dirs.add(bundled);
    return dirs;
  }
}

/// 本地网关实际端口（LocalGateway 启动后写入；qjs worker 注入 proxyBase 用）。
/// 独立存放避免 qjs 依赖循环（gateway → pool → worker，worker 需要 port）。
///
/// 同时是三引擎网关地址注入的**单一事实源**（docs/
/// PY-QJS-DR3-PROXY-INJECTION-AUDIT.md §一统一约定）：py/qjs/drpy3 及网关
/// 自身的地址组装一律走本类工厂方法，端口唯一取 [value]（实际绑定值，含
/// 9978→9998 顺延）；网关未启动（value==null）返回 null，调用方回落空串
/// 降级，**禁止任何一侧写死端口编造地址**。
class LocalGatewayPort {
  static int? value;

  /// 网关**页面能力令牌**（2026-10-21 网关跨源防护配套）。
  ///
  /// 背景：网关加了「拒绝跨源网页请求」的防护，但 Web 源页面里的 JS 会在
  /// 页面上下文直接请求 `http://127.0.0.1:<port>/webResource`——那会带
  /// 源站 Origin，被防护误判成攻击而 403，**Web 源播放全挂**。
  ///
  /// 解法：给「应用内 WebView 里的页面」发一个短期令牌，请求时带在
  /// `_gwTok` query 参数上，网关见到合法令牌即放行。外部浏览器/局域网
  /// 设备拿不到令牌，跨源请求照旧被拒。
  ///
  /// 令牌只注入到自家 WebView 的 `window.ds.env`（`dsBridge.baseEnv()`），
  /// 不放 URL 里持久化、不写日志。轮换周期：每次网关启动重新生成
  /// （旧令牌随进程失效即可，无需持久化）。
  static String? gatewayToken;

  /// 该请求是否携带合法网关令牌（网关侧调用）。
  static bool isTrustedToken(String? tok) {
    final t = gatewayToken;
    return t != null && t.isNotEmpty && tok == t;
  }

  /// 生成新令牌（网关 start 时调用）。16 字节随机，够用且短。
  static void rotateGatewayToken() {
    final rnd = Random.secure();
    gatewayToken = List.generate(16, (_) => rnd.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  /// 端口变更回调（网关启动/停止时触发）。isolate 化的消费者（drpy3
  /// worker 的 getProxy 端口事实源）由此感知漂移——它们读不到本静态。
  static void Function(int? port)? onPortChanged;

  /// 源代理基址（含 siteKey 路径段——getProxy() 产出 URL 不带 siteKey，
  /// 路由信息只能由 base 携带，docs/infra/LOCAL-PROXY-MCP-DESIGN.md §4.1 演进注记：
  /// 路由前缀 /proxy/ 已改 /api/，旧形态删除不兼容）。网关未启动返回 null。
  static String? proxyBase(String siteKey) => value == null
      ? null
      : 'http://127.0.0.1:$value/api/${Uri.encodeComponent(siteKey)}/';

  /// 本机 requestHost。网关未启动返回 null。
  static String? requestHost() =>
      value == null ? null : 'http://127.0.0.1:$value';

  /// 网关 LAN 地址（网关绑 anyIPv4，局域网设备可直达——复制给别的设备/
  /// 电脑才有意义）；无 LAN IP 回落 127.0.0.1；网关未启动返回 null。
  /// 通知栏展示/复制用（2026-10-13，BackgroundPlay 与 ServiceHost 通知共用）
  static Future<String?> lanUrl() async {
    final port = value;
    if (port == null) return null;
    var host = '127.0.0.1';
    try {
      final nics = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final nic in nics) {
        if (nic.addresses.isEmpty) continue;
        host = nic.addresses.first.address;
        break;
      }
    } catch (_) {}
    return 'http://$host:$port';
  }

  /// mediaProxy 流式代理基址（本机形态，env 注入用；网关 /proxy 转发时
  /// 回流地址另按请求 Host 头拼——局域网设备必须能直达，见网关
  /// `_mediaProxyUrlFor`）。网关未启动返回 null。
  static String? mediaProxyUrl() =>
      value == null ? null : 'http://127.0.0.1:$value/mediaProxy';

  /// file:// → 网关 /file 代理 URL（docs/infra/FILE-PROXY-DESIGN.md §C4）。
  /// 非 file:// 或网关未启动**原样返回**（消费方按既有路径报错，与
  /// proxyBase 的 null 语义不同——本函数是「转换或透传」定式，消费点
  /// 一行接入）。**消费时现拼，永不持久化**：端口随启动在 9978..9998
  /// 漂移，落盘的代理地址必失效。路径逐段编码（保留 /），路由按路径段
  /// 还原——中文/空格文件名天然往返。
  static String gatewayUrlOf(String url) {
    // 裸本地路径自适应：非标准源直给的 sdcard 绝对路径先补 file:// 头
    final u = ensureFileScheme(url);
    if (!u.startsWith('file://')) return u;
    final v = value;
    if (v == null) return u;
    try {
      // 两斜杠盘符形态归一为三斜杠（2026-10-10 评审实锤）：`file://C:\…`
      // 会被 Uri.parse 把盘符段吞进 host，pathSegments 丢 C: → 网关 URL
      // 无盘符段恒 403（dr2-local 的 ext 是该形态的主要来源）。Android
      // 路径无盘符，正则不命中零变化
      final norm = u.replaceFirstMapped(
        RegExp(r'^file://([A-Za-z]):[/\\]'),
        (m) => 'file:///${m[1]}:/',
      );
      // pathSegments 已解码（Uri.path 返回的是编码态，再 encodeComponent
      // 会双重编码）——解码后逐段重编码，与 serveFile 的 pathSegments 还原
      // 恰好往返闭合；Windows 主机上 toFilePath 退化反斜杠，此路径中立
      final segs = Uri.parse(norm).pathSegments;
      return 'http://127.0.0.1:$v/file'
          '/${segs.map(Uri.encodeComponent).join('/')}';
    } catch (_) {
      return u;
    }
  }
}
