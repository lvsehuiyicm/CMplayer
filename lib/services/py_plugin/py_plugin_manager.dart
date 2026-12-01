import 'dart:convert' show utf8;
import 'dart:io' show File;

import 'package:crypto/crypto.dart' show sha1;
import 'package:ds_player/utils/json_utils.dart';
import 'dart:async' show TimeoutException, unawaited;

import 'package:flutter/foundation.dart' show compute, debugPrint;
import 'package:flutter/services.dart';

import 'package:ds_player/services/binary_plugin/py_runtime.dart';
import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:ds_player/services/py_plugin/py_worker_client.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

/// Python 爬虫插件管理（docs/plugin/PY-PLUGIN-DESIGN.md §6.1/§6.5/§6.6）。
///
/// 插件 APK（com.zhulong.plugin.python）经 Binder/AIDL 提供 Python 源执行引擎；
/// 本桥负责：包探测/存储权限/懒绑定（单飞）/loadSource/call 转发。
/// AIDL 同步调用由 Kotlin 侧切后台线程，Dart 侧仅 await MethodChannel。
abstract final class PyPluginManager {
  static const pluginPackage = PythonPluginDescriptor.pkg;
  static const MethodChannel _channel = MethodChannel('com.dsplayer/py_plugin');

  static String? _version;
  static String? _pluginVersion;
  static String? _componentVersion;
  static bool _bound = false;
  static Future<String?>? _binding;

  // 引擎忙冷却表（docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T11）：某源方法超时说明
  // 引擎整体过载（busyKey = 源 key），冷却期内同源新请求先等冷却再落引擎，
  // 防止调用方把队列越塞越长雪崩。AIDL 同步 Binder 无法取消已发调用，
  // 只能在 Dart 侧挡新请求。
  //
  // 2026-10-17 切源体验修（用户实锤「切到新源报引擎繁忙、要等提示过了才敢
  // 重试」）：①冷却 5s→2s（单解释器下旧源慢任务本就拖慢引擎，冷却再久
  // 只是白挡用户）；②改为「等待冷却结束后继续」而非直接拒绝——不必让
  // 用户手动等提示；③切源路径（VodController._initFromSite）主动
  // clearBusy()：换源是明确的放弃旧源的意图，旧源的过载标记不该拦新源。
  static final Map<String, DateTime> _engineBusyUntil = {};
  static const _busyCooldown = Duration(seconds: 2);

  /// 标记引擎忙：call 超时后调用，busyKey = site.key（源级）
  static void markEngineBusy(String busyKey) =>
      _engineBusyUntil[busyKey] = DateTime.now().add(_busyCooldown);

  static bool isEngineBusy(String busyKey) =>
      _engineBusyUntil[busyKey]?.isAfter(DateTime.now()) ?? false;

  /// 等待繁忙冷却结束（≤ 冷却时长）并清标记；未繁忙立即返回。
  /// 调用方随后直接发请求——用户切源/重试不必手等提示消失。
  static Future<void> waitWhileBusy(String busyKey) async {
    final until = _engineBusyUntil[busyKey];
    if (until == null) return;
    final wait = until.difference(DateTime.now());
    if (wait <= Duration.zero) {
      _engineBusyUntil.remove(busyKey);
      return;
    }
    await Future<void>.delayed(wait);
    _engineBusyUntil.remove(busyKey);
  }

  /// 清空全部繁忙标记（切源/换源时调用：换源 = 放弃旧源，旧源过载
  /// 不应阻塞新源的可用性与测速）
  static void clearBusy() => _engineBusyUntil.clear();

  // 会话内「引擎被系统清理」计数（NOT_BOUND 进入重绑路径即 +1，自愈成功不清零
  // ——激进程 ROM（澎湃OS/MIUI/荣耀冻结）一次杀进程计一次，供插件页 py 卡片
  // 状态行展示与智能引导判断）
  static int _notBoundStrikes = 0;
  static int get notBoundStrikes => _notBoundStrikes;

  // 智能引导一次性标记：被清理多次仍没开抗杀保活时 toast 提醒一次（会话级；
  // 用户常不知道开关存在——澎湃OS 用户反馈实锤）
  static bool _keepAliveHintShown = false;

  static String? get version => _version;

  /// 插件包自身迭代版本（元数据 pluginVersion，缺省回退 APK versionName）
  static String? get pluginVersion {
    final v = _pluginVersion;
    return (v == null || v.isEmpty) ? _version : v;
  }

  /// 底层组件版本（Python 3.12.12，来自插件元数据）
  static String? get componentVersion => _componentVersion;
  static bool get isBound => _bound;

  /// 插件是否已安装（包可见性 + 版本双概念，一次查询带回）。
  /// Windows：python-win 在装即「引擎已安装」（PyRuntime.locate 双形态互认，
  /// PC-PY-EXEC-DESIGN §5.3-3）；版本信息用 worker /ping 的 python/engine
  /// 字段填充（_componentVersion = CPython 版本、_pluginVersion = engine
  /// 版本，对齐 Android 侧 queryPyPlugin 字段语义；worker 未跑则留空）。
  static Future<bool> isInstalled() async {
    if (PlatformUtils.isWindows) {
      final rt = await PyRuntime.locate();
      if (rt == null) return false;
      final info = PyWorkerClient.isRunning ? await PyWorkerClient.ping() : null;
      _componentVersion = info?['python']?.toString();
      _pluginVersion = info?['engine']?.toString();
      _version = _pluginVersion;
      return true;
    }
    if (!PlatformUtils.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<Map>('queryPyPlugin');
      _version = res?['versionName']?.toString();
      _pluginVersion = res?['pluginVersion']?.toString();
      _componentVersion = res?['componentVersion']?.toString();
      return res?['installed'] == true;
    } catch (e) {
      debugPrint('[py_plugin] query failed: $e');
      return false;
    }
  }

  /// 跳系统卸载确认页移除插件 APK（用户点一次系统确认）
  static Future<String?> requestUninstallApk() async {
    if (!PlatformUtils.isAndroid) return '仅 Android 支持';
    try {
      await _channel.invokeMethod<Object>(
          'uninstallPluginApk', {'package': pluginPackage});
      return null;
    } catch (e) {
      return '跳转卸载失败：$e';
    }
  }

  /// 存储权限（Android = WRITE_EXTERNAL_STORAGE，targetSdk 28 legacy 视图；
  /// PC 无存储权限概念恒 true 放行——分叉落在 PyPluginManager 内维持收敛，
  /// PC-PY-EXEC-DESIGN §5.3-4）。返回 null=已授权；否则为失败原因文案。
  static Future<String?> ensureStoragePermission() async {
    if (PlatformUtils.isWindows) return null;
    try {
      final granted = await _channel.invokeMethod<bool>('requestStoragePermission');
      if (granted == true) return null;
      return '未授予文件访问权限，无法使用 py 源功能';
    } catch (e) {
      return '权限请求失败：$e';
    }
  }

  static Future<bool> hasStoragePermission() async {
    if (PlatformUtils.isWindows) return true;
    try {
      return await _channel.invokeMethod<bool>('checkStoragePermission') == true;
    } catch (_) {
      return false;
    }
  }

  /// 「所有文件访问」开关已开但实际不可写（厂商 ROM 幽灵态，荣耀 Android 16
  /// 实锤：appops allow 但 FUSE 拒绝）——跳系统页无意义，应走 SAF 文件夹授权
  static Future<bool> needsFolderAccess() async {
    try {
      return await _channel.invokeMethod<bool>('needsFolderAccess') == true;
    } catch (_) {
      return false;
    }
  }

  /// 通用文件/目录选择通道已于 2026-10-03 归位 PathPickerBridge（独立
  /// method channel 'com.dsplayer/path_picker'），Dart 入口在
  /// lib/services/infra/path_picker.dart 的 PathPicker；此处仅保留存储权限/appops
  /// 相关通道（hasStoragePermission/ensure/openAppDetailsSettings 等）。

  /// 跳系统「py 插件应用详情」页（含 MIUI/HyperOS 的「自启动」开关）。
  /// 厂商私有自启动页组件随版本漂移，应用详情页是全机型稳定入口。
  /// 拉起插件「所有文件访问」授权页（py 1.1.3+ 声明 MANAGE_EXTERNAL_STORAGE
  /// 后开关才可点；文件浏览器式本地源列目录必需，2026-09-29）
  static Future<void> openPluginAllFilesAccess() async {
    try {
      await _channel.invokeMethod('openPluginAllFilesAccess');
    } catch (_) {}
  }

  static Future<void> openAppDetailsSettings() async {
    try {
      await _channel.invokeMethod('openAppDetailsSettings');
    } catch (_) {}
  }

  /// 懒绑定/懒启动（单飞）：首次使用 py 源才 bindService（Android）/启动
  /// 常驻 HTTP worker（Windows，PC-PY-EXEC-DESIGN §5.3-2）。
  /// 成功返回 null，失败返回用户可读原因。
  static Future<String?> ensureBound() async {
    // 开关检查必须在 _bound 之前：停用后已绑定的连接也要拒绝后续调用
    if (!Pref.pyPluginEnabled) return 'Python 引擎已在插件页停用';
    if (PlatformUtils.isWindows) {
      // PC：开关检查已过（python-win 插件卡开关在 PyWorkerClient 门内），
      // 启动/收养常驻 worker；_bound 由 worker 状态映射
      final err = await PyWorkerClient.ensureStarted();
      _bound = err == null;
      return err;
    }
    if (_bound) return null;
    return _binding ??= _doBind().whenComplete(() => _binding = null);
  }

  static Future<String?> _doBind() async {
    final first = await _bindAttempt();
    if (first == null) return null;
    // 绕行（§6.10）：bindService false（新装/清数据后 stopped state）或 MIUI
    // 自启动异步拦截（等待超时）→ 前台 startActivity 拉起插件 WakeActivity
    // （同进程 startForegroundService 让服务就位），进程活了重试一次
    try {
      await _channel.invokeMethod('wake');
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    return _bindAttempt();
  }

  static Future<String?> _bindAttempt() async {
    try {
      // keepAlive 随绑定点传入：Kotlin 据此选绑定 flags（NOT_FOREGROUND 压权
      // / IMPORTANT 抗杀保活，见 Pref.pyKeepAlive 注释），切换开关须重绑生效
      await _channel.invokeMethod<bool>('bind', {'keepAlive': Pref.pyKeepAlive})
          .timeout(const Duration(seconds: 10));
      _bound = true;
      // 绑定即同步写入权限开关（插件进程重启后 onCreate 恒回落 hard，
      // 宿主开关状态必须在每次绑定时重推；失败静默——插件旧版本无此方法）
      applyFsGuardMode();
      return null;
    } on TimeoutException {
      return '引擎绑定超时：MIUI/HyperOS 请在安全中心给「DsPlayer Python 引擎」开启自启动';
    } on PlatformException catch (e) {
      return 'Python 引擎绑定失败：${e.message ?? e.code}';
    } catch (e) {
      return 'Python 引擎绑定失败：$e';
    }
  }

  /// 把写入开关（Pref.pyWriteGrant）同步到插件 fs_guard（批次 #4 语义）：
  /// 开=off（全放行不记日志）/ 关=audit（写删只记日志放行，插件默认档）。
  /// 未绑定/插件旧版本时静默失败——每次绑定成功都会重推兜底。
  static Future<void> applyFsGuardMode() async {
    try {
      await _callRaw(
          'setFsGuardMode', {'mode': Pref.pyWriteGrant ? 'off' : 'audit'});
    } catch (_) {}
  }

  /// 引擎健康检查 → {"success":true,"python":"3.12.12","engine":"1.0.0"}
  static Future<Map<String, dynamic>?> ping() async => _parseJson(await _callRaw('ping', {}));

  /// 宿主进程重要性（pystate 诊断）：BIND_IMPORTANT 时插件档位=宿主档位。
  /// 返回 ActivityManager importance 原始值（100=前台/125=前台服务/200=可见
  /// /300=服务/400+=缓存），失败 -1。
  static Future<int> hostImportance() async {
    try {
      return await _channel.invokeMethod<int>('hostImportance') ?? -1;
    } catch (_) {
      return -1;
    }
  }

  /// loadSource：本体侧文件路径 → PFD → 插件运行时缓存（幂等）。
  /// 返回 sha256 key（失败抛 [PyPluginException]）。
  static Future<String> loadSource(String path) async {
    final json = await _parseJson(await _callRaw('loadSource', {'path': path}));
    if (json?['success'] != true || json?['key'] == null) {
      throw PyPluginException(json?['error']?.toString() ?? 'loadSource 失败');
    }
    return json!['key'].toString();
  }

  /// call 源方法（NOT_BOUND 自动重绑重试一次——插件被杀后本体重绑即恢复）。
  /// 同 key+method+args 并发只打一次引擎（方法级合并等待，docs/
  /// IMAGE-PY-PERF-DEV-PLAN.md T12，指纹公式 D5：sha1('key|method|args')，
  /// key 已含源内容 sha256 → 源更新指纹自然变化）。
  /// 返回解析后的 {"success","result"|"error"|"traceback"}。
  static Future<Map<String, dynamic>?> call(
    String key,
    String method,
    String env,
    List<dynamic> args,
  ) {
    final fp = sha1
        .convert(utf8.encode('$key|$method|${JsonUtils.encode(args)}'))
        .toString();
    return _methodInflight.putIfAbsent(fp, () {
      final fut = _doCall(key, method, env, args);
      // 块体丢弃 remove 返回值：箭头函数会把 remove 出的 future（即 fut
      // 本身）当回调返回值，whenComplete 语义下 wrapper 等待它 → 自等待死锁
      return fut.whenComplete(() {
        _methodInflight.remove(fp);
      });
    });
  }

  static final Map<String, Future<Map<String, dynamic>?>> _methodInflight = {};

  static Future<Map<String, dynamic>?> _doCall(
    String key,
    String method,
    String env,
    List<dynamic> args,
  ) async {
    final raw = await _callRaw('call', {
      'key': key,
      'method': method,
      'env': env,
      'args': JsonUtils.encode(args),
    });
    final envelope = await _parseJson(raw);
    // 大响应二通道（Kotlin callSmart 兜底触发）：回包落宿主缓存临时文件，
    // envelope 只带路径——读文件内容即真正的 envelope，读完即删
    final bigPath = envelope?['bigFile']?.toString();
    if (bigPath == null || bigPath.isEmpty) return envelope;
    try {
      return await _parseJson(await File(bigPath).readAsString());
    } finally {
      try {
        await File(bigPath).delete();
      } catch (_) {}
    }
  }

  /// 抗杀保活开关切换后重绑（绑定 flags 变更必须解绑重绑才生效）。
  /// 未绑定时不动作——下次 ensureBound 自然按新开关绑。
  static Future<void> applyKeepAlive() async {
    if (!_bound) return;
    _bound = false;
    try {
      await _channel.invokeMethod('unbind');
    } catch (_) {}
    await ensureBound();
  }

  static Future<String> unloadSource(String key) =>
      _callRaw('unloadSource', {'key': key});

  // ============ 编程调试通道（docs/plugin/PLAYGROUND-DESIGN.md §十二.6）============

  /// 执行任意 Python 代码片段（插件 engine>=1.1.4；旧插件插件侧无此事务，
  /// 回包空 → 报「版本过旧」）。结果 envelope 全量走 fd 大响应通道，
  /// stdout/stderr 完整文本返回（拆行上屏由调用方承担）。
  ///
  /// 超时保护：整体 60s，onTimeout 时 unbind → 延迟 rebind（插件
  /// onDestroy killProcess 已有，重启插件进程是当前唯一可靠的 py 中断
  /// 手段；代价是期间其它 py 源调用短暂不可用）→ 抛 TimeoutException。
  static Future<PyExecResult> execCode({
    required String fileName,
    required String code,
    required String workDir,
  }) async {
    Future<String> onTimeout() async {
      _bound = false;
      try {
        await _channel.invokeMethod('unbind');
      } catch (_) {}
      unawaited(Future<void>.delayed(const Duration(milliseconds: 500), () {
        // 主动重绑加速恢复；失败静默（下次 py 调用 ensureBound 自动再试）
        unawaited(ensureBound().catchError((_) => null));
      }));
      throw TimeoutException('执行超时（60s），已重启 Python 插件进程');
    }

    final raw = await _callRaw('execCode', {
      'fileName': fileName,
      'code': code,
      'workDir': workDir,
    }).timeout(const Duration(seconds: 60), onTimeout: onTimeout);    final envelope = await _parseJson(raw);
    if (envelope == null) {
      throw PyPluginException(
          '插件无响应：版本过旧，不支持编程调试（请升级 Python 引擎插件 ≥1.1.4）');
    }
    // 大响应二通道（Kotlin execCode 恒走 fd）：envelope 只带路径——读文件
    // 内容即真正的 envelope，读完即删
    final bigPath = envelope['bigFile']?.toString();
    if (bigPath == null || bigPath.isEmpty) {
      // 无 bigFile = 错误 envelope 原样回（插件 execCode failed / fd 写失败）
      return PyExecResult(
        success: envelope['success'] == true,
        error: envelope['error']?.toString(),
        traceback: envelope['traceback']?.toString(),
      );
    }
    try {
      final body = await _parseJson(await File(bigPath).readAsString());
      if (body == null) {
        throw PyPluginException('执行结果读取失败（envelope 解析为空）');
      }
      return PyExecResult(
        success: body['success'] == true,
        result: body['result']?.toString(),
        error: body['error']?.toString(),
        traceback: body['traceback']?.toString(),
        stdout: body['stdout']?.toString() ?? '',
        stderr: body['stderr']?.toString() ?? '',
      );
    } finally {
      try {
        await File(bigPath).delete();
      } catch (_) {}
    }
  }

  /// 主动中断在途 execCode（编程调试「停止」用）：unbind → 延迟 rebind
  /// 重启插件进程（死循环唯一可靠中断手段，与超时路径同款）。在途调用的
  /// future 由其 60s 超时兜底返回，UI 侧不必等它。
  static void stopExec() {
    _bound = false;
    unawaited(() async {
      try {
        await _channel.invokeMethod('unbind');
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 500));
      unawaited(ensureBound().catchError((_) => null));
    }());
  }

  // ============ 内部 ============

  static Future<String> _callRaw(String method, Map<String, dynamic> args) async {
    final err = await ensureBound();
    if (err != null) throw PyPluginException(err);
    // PC 分叉（PC-PY-EXEC-DESIGN §5.3-1）：HTTP worker 通道，连接失败的
    // 重启重试内置在 client（对齐下方 NOT_BOUND 语义）。返回值仍是 envelope
    // JSON 字符串 → _parseJson/bigFile 分支零改动（HTTP 路径无 bigFile 键）
    if (PlatformUtils.isWindows) {
      return PyWorkerClient.callRaw(method, args);
    }
    try {
      return await _channel.invokeMethod<String>(method, args) ?? '';
    } on PlatformException catch (e) {
      if (e.code != 'NOT_BOUND') rethrow;
      // 插件进程被杀（含 DeadObjectException，Kotlin 侧同映射为 NOT_BOUND）：
      // BIND_AUTO_CREATE 下系统会自动重启服务并重连，这里退避三次覆盖
      // 「进程已重启未连上/重启被 ROM 拦」的窗口；ensureBound 内部自带
      // wake 绕行（§6.10），三次全挂才把失败交给调用方
      _bound = false;
      _notBoundStrikes++;
      var lastErr = '';
      for (final waitMs in const [0, 300, 1000]) {
        if (waitMs > 0) await Future<void>.delayed(Duration(milliseconds: waitMs));
        final bindErr = await ensureBound();
        if (bindErr != null) {
          lastErr = bindErr;
          continue;
        }
        try {
          return await _channel.invokeMethod<String>(method, args) ?? '';
        } on PlatformException catch (e2) {
          if (e2.code != 'NOT_BOUND') rethrow;
          _bound = false;
          lastErr = e2.message ?? 'NOT_BOUND';
        }
      }
      // 智能引导：会话内多次被清理且未开抗杀保活 → 提醒一次
      if (_notBoundStrikes >= 3 && !Pref.pyKeepAlive && !_keepAliveHintShown) {
        _keepAliveHintShown = true;
        SmartDialog.showToast('Python 引擎已被系统多次清理，建议在插件页 Python 卡片开启「抗杀保活」');
      }
      throw PyPluginException(lastErr.isEmpty ? 'Python 引擎重绑失败' : lastErr);
    }
  }

  static Future<Map<String, dynamic>?> _parseJson(String raw) async {
    if (raw.isEmpty) return null;
    // 大响应解析降载（docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T13）：>256KB 走
    // isolate，避免 UI 线程长任务；小响应同步（bench ~0.7ms 无碍）
    if (raw.length > 256 * 1024) {
      try {
        return await compute(decodeEnvelope, raw);
      } catch (_) {
        return null;
      }
    }
    return decodeEnvelope(raw);
  }
}

class PyPluginException implements Exception {
  final String message;
  PyPluginException(this.message);
  @override
  String toString() => message;
}

/// execCode 执行结果 envelope（stdout/stderr 为完整文本，拆行上屏由
/// 调用方承担；成功/异常均含 stdout/stderr——manager.exec_code 全 catch 构造）
class PyExecResult {
  final bool success;
  final String? result, error, traceback;
  final String stdout, stderr;

  const PyExecResult({
    required this.success,
    this.result,
    this.error,
    this.traceback,
    this.stdout = '',
    this.stderr = '',
  });
}

/// envelope 解析（顶层纯函数，供 compute isolate 调用，T13）
Map<String, dynamic>? decodeEnvelope(String raw) {
  try {
    final v = JsonUtils.parse(raw);
    return v is Map ? Map<String, dynamic>.from(v) : null;
  } catch (_) {
    return null;
  }
}

/// 内层 result 解析（manager 的 json2str 再解一层；顶层纯函数，T13）
Map<String, dynamic>? decodeResult(String s) {
  final v = JsonUtils.parse(s);
  return v is Map<String, dynamic> ? v : null;
}
