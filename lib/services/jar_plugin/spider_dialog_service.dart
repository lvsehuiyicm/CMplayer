import 'dart:async' show unawaited;

import 'package:ds_player/services/jar_plugin/spider_dialog.dart';
import 'package:ds_player/services/jar_plugin/spider_dialog_view.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/t4/sniffer.dart' show SnifferService;
import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, PlatformException;
import 'package:material_ui/material_ui.dart';

/// 蜘蛛弹窗通道服务（2.2.23）：接原生 `Runtime.dialog` 发来的弹窗请求。
///
/// 原生桥（`JarSpiderBridge`）收到蜘蛛的 `dialog(options, callback?)`
/// 后经 `com.dsplayer/jar_spider` 通道调 `showSpiderDialog` 发过来；
/// 这里按 `SpiderDialog` 协议把框弹出来，用户点了按钮再把
/// `{"button": id, "values": {...}}` 经 `spiderDialogResult` 还给原生，
/// 原生回填 `CompletableFuture`、蜘蛛的 `dialog()` 调用返回。
/// 非关闭按钮的实时更新往返走 `spiderDialogEvent`（发事件、等蜘蛛回更新包）。
///
/// 弹窗不需要调用方传 `BuildContext`：用 `SnifferService.navigatorKey`
/// 的 `currentContext`（嗅探页/画中画服务同款全局导航 key，挂在
/// `GetMaterialApp.navigatorKey` 上）。没上下文时（启动早期/后台）
/// 直接回 `error`，蜘蛛侧抛错、桥接住回 `JAR_FAILED`，不杀进程。
abstract final class SpiderDialogService {
  static const _channel = MethodChannel('com.dsplayer/jar_spider');
  static bool _initialized = false;

  /// 应用启动时调一次（main.dart）：接原生发来的 showSpiderDialog。
  /// 幂等；`JarSpiderClient` 只发不接，不冲突。
  static void ensureInitialized() {
    if (_initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler(_onNativeCall);
  }

  static Future<dynamic> _onNativeCall(MethodCall call) async {
    if (call.method != 'showSpiderDialog') return null;
    final args = call.arguments;
    if (args is! Map) return null;
    final requestId = args['requestId']?.toString() ?? '';
    final options = args['options']?.toString() ?? '';
    final hasCallback = args['hasCallback'] == true;
    if (requestId.isEmpty) return null;
    // 崩溃标记（2.2.24）：点卡闪退定位——弹窗请求到没到、框弹没弹出来、
    // 结果回没回，都记进悬浮日志；以前这条路一条记录都没有。
    LogBus.instance.log(
      LogLevel.info,
      'jar',
      '蜘蛛弹窗请求到了：$requestId',
    );
    // 原生 invokeMethod 不等回复：这里立刻回 null，弹框走异步，
    // 完事再调 spiderDialogResult 回填（与 FongMi `SpiderDialog.show`
    // 「建 future 立刻返回」同款）。
    unawaited(_show(requestId, options, hasCallback));
    return null;
  }

  static Future<void> _show(
    String requestId,
    String options,
    bool hasCallback,
  ) async {
    String? result;
    String? error;
    try {
      final config = SpiderDialogConfig.fromJsonString(
        options,
        hasCallback: hasCallback,
      );
      final context = SnifferService.navigatorKey.currentContext;
      if (context == null) {
        throw const SpiderDialogException('没有可用的页面来显示弹窗');
      }
      LogBus.instance.log(
        LogLevel.info,
        'jar',
        '蜘蛛弹窗已打开：${config.title}（$requestId）',
      );
      result = await showDialog<String?>(
        context: context,
        barrierDismissible: config.cancelable,
        builder: (dialogContext) => PopScope(
          canPop: config.cancelable,
          child: SpiderDialogView(
            config: config,
            hasCallback: hasCallback,
            onEvent: (event) => _sendEvent(requestId, event),
          ),
        ),
      );
    } on SpiderDialogException catch (e) {
      error = e.message;
      LogBus.instance.log(LogLevel.error, 'jar', '蜘蛛弹窗失败：$error');
    } catch (e) {
      error = e.toString();
      LogBus.instance.log(LogLevel.error, 'jar', '蜘蛛弹窗失败：$error');
    }
    try {
      await _channel.invokeMethod('spiderDialogResult', {
        'requestId': requestId,
        'result': ?result,
        'error': ?error,
      });
      LogBus.instance.log(
        LogLevel.info,
        'jar',
        '蜘蛛弹窗已回结果：$requestId',
      );
    } catch (_) {
      // 原生已不在乎结果（引擎/进程已走），静默丢弃，只记日志
      debugPrint('[spider-dialog] 回原生结果失败：$requestId');
    }
  }

  static Future<String?> _sendEvent(String requestId, String event) async {
    try {
      return await _channel.invokeMethod<String>('spiderDialogEvent', {
        'requestId': requestId,
        'event': event,
      });
    } on PlatformException catch (e) {
      throw SpiderDialogException(e.message ?? '蜘蛛回调失败');
    }
  }
}
