/// T4 action 响应分发状态机（docs/t4/ACTION-DESIGN.md §2.4）。
/// 纯函数、可单测；UI 层按子类型执行（toast/链式/keep/专项/关闭）。
library;

import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/utf16_sanitize.dart';

import 'package:ds_player/models/t4/action_config.dart';

sealed class ActionResult {
  const ActionResult();
}

/// 纯文本（或 message/msg）→ toast 成功并关闭
class ToastResult extends ActionResult {
  final String text;
  const ToastResult(this.text);
}

/// 响应携带新 action 配置 → 渲染下一个 action 页（链式）
class NextActionResult extends ActionResult {
  final ActionConfig config;

  /// 伴随的 toast（可空）
  final String? toast;
  const NextActionResult(this.config, {this.toast});
}

/// `__keep__`：弹窗不关，可更新 msg / reset 清输入
class KeepResult extends ActionResult {
  final String? msg;
  final bool reset;
  final String? toast;
  const KeepResult({this.msg, this.reset = false, this.toast});
}

/// 其他 `__xxx__` 专项动作（__copy__/__detail__/__self_search__/__refresh_list__/…）
class SpecialResult extends ActionResult {
  final String actionId;
  final Map<String, dynamic> data;
  final String? toast;
  const SpecialResult(this.actionId, this.data, {this.toast});
}

/// 无有效内容 → 静默关闭
class CloseResult extends ActionResult {
  const CloseResult();
}

/// 源侧报错（.error 或 code 非 0/200）→ 错误提示，不关闭
class ErrorResult extends ActionResult {
  final String text;
  const ErrorResult(this.text);
}

dynamic _parseMaybeJson(dynamic v) {
  if (v is String) {
    // 解不出 JSON（toast 文案等纯文本）原样返回，不得吞成 null；
    // 但纯文本也要洗 UTF-16 坏字符（2.2.22）：蜘蛛 action 回纯文本时
    // 孤立代理原样进 toast 的 Text 排版，直接抛 string is not
    // well-formed UTF-16 闪退——配置中心六张卡全走这条路，全崩。
    // JSON 解出的已由 JsonUtils.parse 洗过，这里只补纯文本这条漏口。
    final parsed = JsonUtils.parse(v);
    return parsed ?? sanitizeUtf16(v);
  }
  return v;
}

/// action 响应分发（响应可能为 null/字符串/Map，字段值可能为 JSON 串）。
/// 全分支容错：任何未知形态回落 CloseResult（与 DrPlayer object-success 一致）。
ActionResult dispatchActionResult(dynamic response) {
  final resolved = _parseMaybeJson(response);

  // 1. 空 → 静默关闭
  if (resolved == null) return const CloseResult();

  // 2. 纯字符串 → toast + 关闭
  if (resolved is String) {
    return resolved.isEmpty
        ? const CloseResult()
        : ToastResult(resolved);
  }
  if (resolved is! Map) return const CloseResult();
  final map = Map<String, dynamic>.from(resolved);

  // 3. .error → 错误（不关闭）
  final error = map['error']?.toString();
  if (error != null && error.isNotEmpty) return ErrorResult(error);

  final toast = map['toast']?.toString() ??
      (map['message']?.toString().isNotEmpty == true
          ? map['message'].toString()
          : map['msg']?.toString());

  // 4. .action（对象或 JSON 串）→ 链式新 action；但 __ 包裹的专项动作
  //    （如 __self_search__/__refresh_list__）转专项分发（源内搜索实锤：
  //    {action:{actionId:'__self_search__',...}} 曾被误渲染成 raw JSON 页）
  if (map['action'] != null) {
    final cfg = ActionConfig.fromJson(_parseMaybeJson(map['action']));
    if (cfg.isSpecial) {
      final inner = _parseMaybeJson(map['action']) as Map;
      return SpecialResult(
        cfg.actionId,
        Map<String, dynamic>.from(inner),
        toast: (toast?.isEmpty ?? true) ? null : toast,
      );
    }
    if (cfg.actionId.isNotEmpty || cfg.type.isNotEmpty) {
      return NextActionResult(cfg, toast: (toast?.isEmpty ?? true) ? null : toast);
    }
  }

  // 5. .actionId → keep / 专项
  final actionId = map['actionId']?.toString();
  if (actionId != null && actionId.isNotEmpty) {
    if (actionId == '__keep__') {
      return KeepResult(
        msg: map['msg']?.toString(),
        reset: map['reset'] == true || map['reset'] == 1,
        toast: (toast?.isEmpty ?? true) ? null : toast,
      );
    }
    return SpecialResult(
      actionId,
      Map<String, dynamic>.from(map),
      toast: (toast?.isEmpty ?? true) ? null : toast,
    );
  }

  // 6. code 语义
  if (map['code'] != null) {
    final code = map['code'] is int
        ? map['code'] as int
        : int.tryParse(map['code'].toString()) ?? -1;
    if (code == 0 || code == 200) {
      final data = _parseMaybeJson(map['data']);
      if (data is Map) {
        final dm = Map<String, dynamic>.from(data);
        if (dm['action'] != null) {
          final cfg = ActionConfig.fromJson(_parseMaybeJson(dm['action']));
          if (cfg.actionId.isNotEmpty || cfg.type.isNotEmpty) {
            return NextActionResult(cfg,
                toast: (toast?.isEmpty ?? true) ? null : toast);
          }
        }
        if (dm['actionId'] != null) {
          return dispatchActionResult(dm);
        }
      }
      return ToastResult(toast ?? '操作成功');
    }
    return ErrorResult(
        toast ?? '操作失败，错误码: $code');
  }

  // 7. 仅 toast 的对象 → toast + 关闭
  if (toast != null && toast.isNotEmpty) return ToastResult(toast);

  // 8. 其他对象 → 成功关闭
  return const CloseResult();
}
