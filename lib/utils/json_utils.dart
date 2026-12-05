import 'dart:convert' show JsonEncoder, jsonDecode, jsonEncode;

import 'package:flutter/foundation.dart' show compute;
import 'package:json5/json5.dart' as json5;

import 'package:ds_player/utils/utf16_sanitize.dart';

/// JSON 处理统一入口（壳子内全部 JSON 解析/序列化经此封装，勿直连
/// dart:convert）：
///
/// - [parse]/[parseMap]/[parseList]：容错解析，标准 JSON 优先、失败落
///   JSON5（单引号/无引号键/注释/尾逗号等 JS 对象字面量姿势）。源侧
///   数据（site 配置/ext/动作声明/电视/解析接口）大量是 JS 姿势，全部
///   走这里；自有存储（Hive 里 jsonEncode 写出的标准 JSON）可用
///   [parseStrict] 保持快路径。
/// - [encode]：序列化统一出口（标准 JSON）。
abstract final class JsonUtils {
  /// 容错解析任意 JSON 文本（标准 JSON 优先，失败落 JSON5）。
  /// 两级都失败返回 null——调用方按各自语义兜底，不再各自 try/catch。
  static dynamic parse(String raw) {
    try {
      // 坏字符清洗（2.1.22）：源站 JSON 的坏 \uXXXX 转义会被 jsonDecode
      // 原样保留成孤立代理，展示时那段字空白；这里递归洗掉全部字符串
      return sanitizeUtf16Deep(jsonDecode(raw));
    } catch (_) {}
    try {
      return sanitizeUtf16Deep(json5.json5Decode(raw));
    } catch (_) {}
    return null;
  }

  /// 容错解析并限定 Map（顶层非 Map 视为失败），失败返回 null
  static Map<String, dynamic>? parseMap(String raw) {
    final v = parse(raw);
    return v is Map ? Map<String, dynamic>.from(v) : null;
  }

  /// 容错解析并限定 List（顶层非 List 视为失败），失败返回 null
  static List<dynamic>? parseList(String raw) {
    final v = parse(raw);
    return v is List ? List<dynamic>.from(v) : null;
  }

  /// 严格标准 JSON 解析（不走 JSON5 兜底）：仅用于自有存储等可信标准
  /// JSON，失败由调用方 catch 或直接抛出
  static dynamic parseStrict(String raw) => jsonDecode(raw);

  /// 序列化（标准 JSON）
  static String encode(Object? value) => jsonEncode(value);

  /// 序列化（2 空格缩进美化——源配置查看等人读场景）
  static String encodePretty(Object? value) =>
      const JsonEncoder.withIndent('  ').convert(value);

  /// 大文本容错解析降载（PERF B1-2，模式源自 py T13 推广）：>256KB 走
  /// compute isolate——引擎大响应（home/分类/proxy 五元组）的解析不再占
  /// 主 isolate（10-100ms/次）；小文本同步（bench ~1ms 无碍）。失败语义
  /// 与 [parse] 一致返回 null。
  static Future<dynamic> parseLarge(String raw) {
    if (raw.isEmpty) return Future.value(null);
    if (raw.length <= 256 * 1024) return Future.value(parse(raw));
    return compute(_parseInIsolate, raw).catchError((_) => null);
  }
}

/// compute 入口必须是顶层/静态（json5 纯 Dart 可在 isolate 运行）
dynamic _parseInIsolate(String raw) => JsonUtils.parse(raw);
