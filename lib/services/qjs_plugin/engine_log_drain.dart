/// `:qjs` 引擎进程诊断日志捎带（2.2.35）——纯 Dart，无依赖。
///
/// 背景：2.2.34 在进程内 pool 接了 logPort，把 `[http]` 行发回主进程 LogBus；
/// 但 `Pref.qjsIpcEnabled` 默认是 true（2026-10-15 起 dr2/cat/dr3 全跑
/// `:qjs` 子进程），JS 源实际跑在引擎进程里——那边的 pool 同样建 logPort，
/// 行写进的却是引擎进程自己的 LogBus，没人读、也导不出来。引擎→主进程没有
/// 主动推送通道（MethodChannel 只连本进程 Kotlin，`log` 方法只进 logcat），
/// 所以用捎带：引擎侧把行攒进 [QjsLogDrain]，随下次 `call` 响应（`logs`
/// 字段）回主进程，主进程消费后写进悬浮日志。范式同 dr3 的 `_dr3Events`
///（主动消息随下次 dr3Call 响应捎带）。
///
/// 主进程的进程内 pool 路不受影响：`injectLogSink` 为 null 时行直接进主进程
/// LogBus（2.2.34 行为不变）。
class QjsLogDrain {
  /// 单次捎带上限（行）：防积压失控；超了丢最旧的（新行更能说明当前这次调用）。
  static const maxLines = 200;

  final _lines = <String>[];

  int get length => _lines.length;

  bool get isEmpty => _lines.isEmpty;

  void add(String line) {
    if (line.isEmpty) return;
    if (_lines.length >= maxLines) _lines.removeAt(0);
    _lines.add(line);
  }

  /// 取出全部攒下的行并清空（无行时返回空列表，不返回 null）。
  List<String> drain() {
    if (_lines.isEmpty) return const [];
    final out = List<String>.of(_lines);
    _lines.clear();
    return out;
  }
}

/// 把攒下的行挂到引擎响应 map 上（无行时原样返回，不加 `logs` 字段）。
Map<String, dynamic> attachQjsLogs(
  Map<String, dynamic> response,
  List<String> lines,
) {
  if (lines.isEmpty) return response;
  return {...response, 'logs': lines};
}

/// 从引擎响应里取 `logs` 行（只收非空 String，其余忽略；无此字段返回空列表）。
List<String> extractQjsLogs(Object? response) {
  if (response is! Map) return const [];
  final logs = response['logs'];
  if (logs is! List) return const [];
  return [for (final e in logs) if (e is String && e.isNotEmpty) e];
}
