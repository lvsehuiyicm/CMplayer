import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'dart:convert' show base64Decode, utf8;
import 'dart:io' show RawZLibFilter;
import 'dart:isolate' show Isolate;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:ds_player/utils/storage_pref.dart';

/// 弹幕条目（docs/player/DANMAKU-DESIGN.md §二）
class DanmakuItem {
  final double time; // 秒
  final String text;
  final int mode; // 1-3 滚动 / 4 底 / 5 顶 / 6+ 当滚动
  final int color; // RGB int
  final double fontSizeScale;

  const DanmakuItem({
    required this.time,
    required this.text,
    this.mode = 1,
    this.color = 0xFFFFFF,
    this.fontSizeScale = 1.0,
  });
}

/// 弹幕加载：T4 play 响应的 danmaku URL → 下载（>10MB 截断）→
/// 按内容嗅探格式（不猜扩展名）→ 解析 → 按 time 升序。
/// XML（B 站式）与 JSON（数组/{data:[]} 包裹）双格式；失败返回空列表不报错。
abstract final class DanmakuService {
  static const int maxBytes = 10 * 1024 * 1024;

  /// 下载 + 解析。异常静默返回空表（无弹幕不是错误），但留诊断日志
  /// （全部反馈走 logcat，「零日志静默」曾是 deflate 排障最大阻力）。
  static Future<List<DanmakuItem>> load(String url) async {
    if (url.isEmpty) return const [];
    try {
      // 解析链整体降载（PERF B1-2）：inflate/utf8 解码/正则全文/sort 全在
      // isolate——B 站 XML 数 MB 时主 isolate 曾停顿几百 ms，恰逢起播关键
      // 路径（DanmakuItem 纯值类可跨 isolate）
      final items = await Isolate.run(() async {
        final content = await _download(url);
        return parse(content);
      });
      if (items.isEmpty) {
        debugPrint('[Danmaku] loaded but parsed empty: $url');
      } else {
        debugPrint('[Danmaku] loaded ${items.length} items: $url');
      }
      return items;
    } catch (e) {
      debugPrint('[Danmaku] load failed: $e');
      return const [];
    }
  }

  static Future<String> _download(String url) async {
    final client = AppHttpClient.create();
    try {
      final auth = withBasicAuthUrl(url);
      final req = await client.getUrl(Uri.parse(auth.url));
      auth.headers?.forEach(req.headers.set);
      // 带 UA、不带 Referer（T4 通用约定）
      req.headers.set('user-agent', 'CMplayer/2.0');
      final resp = await req.close();
      // Dart HttpClient 只自动解 gzip（http_impl.dart 仅 == gzip 分支）；
      // B 站 list.so 返回 deflate，必须按 Content-Encoding 手工解压
      // （docs/player/DANMAKU-DEFLATE-FIX.md §3.1）
      final encoding = resp.headers.value('content-encoding')?.toLowerCase();
      final builder = BytesBuilder();
      await for (final chunk in resp) {
        builder.add(chunk);
        if (builder.length > maxBytes) {
          await resp.drain<void>().timeout(const Duration(seconds: 2));
          throw const _TooLarge();
        }
      }
      var bytes = builder.takeBytes();
      if (encoding == 'deflate') {
        // raw（B 站形态）失败回退 zlib 包装
        try {
          bytes = _inflate(bytes, raw: true);
        } catch (_) {
          bytes = _inflate(bytes, raw: false);
        }
      }
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      client.close();
    }
  }

  /// deflate 双形态兜底：B 站实测是 raw deflate（无 zlib 头），常规
  /// 服务器可能是 zlib 包装。dart:io 自带，零新依赖。注意 ZLibCodec
  /// 构造器不接受 raw 形态（windowBits 校验 8..15），必须用 RawZLibFilter。
  static List<int> _inflate(List<int> bytes, {required bool raw}) {
    final filter = RawZLibFilter.inflateFilter(raw: raw);
    // process/processed 交替调用无法合成 cascade 链，保留顺序语句
    // ignore: cascade_invocations
    filter.process(bytes, 0, bytes.length);
    final out = <int>[];
    var chunk = filter.processed(flush: true, end: true);
    while (chunk != null) {
      out.addAll(chunk);
      chunk = filter.processed(flush: true, end: true);
    }
    return out;
  }

  /// 解析弹幕文本（格式嗅探 + base64 预处理）。暴露为静态便于单测。
  static List<DanmakuItem> parse(String raw) {
    var content = raw.trim();
    if (content.isEmpty) return const [];
    if (!content.startsWith('<') && !content.startsWith('[') &&
        !content.startsWith('{')) {
      // 可能是 base64：decode 后再嗅探，失败静默
      try {
        content = utf8.decode(base64Decode(content), allowMalformed: true);
      } catch (_) {
        return const [];
      }
    }
    final items = content.trimLeft().startsWith('<')
        ? _parseXml(content)
        : _parseJson(content)
      ..sort((a, b) => a.time.compareTo(b.time));
    return items;
  }

  /// 应用 Pref.danmakuTimeOffset（秒）：正 = 弹幕延后出现。
  /// 负偏移可能把开头几条推到负时间，钳到 0（负时间不会被时间轴触发，
  /// 静默丢弃反而让用户以为丢弹幕）。偏移为 0 时原样返回（免重建列表）。
  ///
  /// **由调用方显式施加，不塞进 [parse]**：parse 是纯解析（单测直接调、
  /// 无 Hive 环境），读 Pref 会让纯函数依赖存储 —— 2026-09-21 首次接入
  /// 时正是这样，导致 danmaku_test 全线 LateInitializationError。
  /// 调用点：详情页挂载弹幕前（详见 DetailController 的挂载链）。
  static List<DanmakuItem> applyTimeOffset(List<DanmakuItem> items) {
    final off = Pref.danmakuTimeOffset;
    if (off == 0 || items.isEmpty) return items;
    return [
      for (final it in items)
        DanmakuItem(
          time: (it.time + off).clamp(0.0, double.infinity),
          text: it.text,
          mode: it.mode,
          color: it.color,
          fontSizeScale: it.fontSizeScale,
        ),
    ];
  }

  /// B 站式 XML：`<d p="time,mode,size,color,timestamp,pool,uid,dmid">文本</d>`
  /// mode 1-3 滚动 / 4 底 / 5 顶 / 6+ 当滚动 / 8 代码 / 9 BAS 丢弃
  static List<DanmakuItem> _parseXml(String xml) {
    final result = <DanmakuItem>[];
    final pattern = RegExp(
      r'<d[^>]*\bp="([^"]*)"[^>]*>(.*?)</d>',
      multiLine: true,
      dotAll: true,
    );
    for (final m in pattern.allMatches(xml)) {
      final parts = m.group(1)!.split(',');
      if (parts.isEmpty) continue;
      final time = double.tryParse(parts.first);
      if (time == null) continue;
      final mode = parts.length > 1 ? int.tryParse(parts[1]) ?? 1 : 1;
      if (mode == 8 || mode == 9) continue; // 代码/BAS 丢弃
      final color = parts.length > 3
          ? (int.tryParse(parts[3]) ?? 0xFFFFFF) & 0xFFFFFF
          : 0xFFFFFF;
      final size = parts.length > 2
          ? (double.tryParse(parts[2]) ?? 25) / 25
          : 1.0;
      final text = _unescape(m.group(2) ?? '').trim();
      if (text.isEmpty) continue;
      result.add(DanmakuItem(
        time: time,
        text: text,
        mode: mode,
        color: color,
        fontSizeScale: size.clamp(0.5, 2.0),
      ));
    }
    return result;
  }

  /// JSON：数组 [{text|content, time|t|progress}] 或 {data:[...]} 包裹；
  /// time 字段秒或 ms（>10000 视为 ms）。
  static List<DanmakuItem> _parseJson(String text) {
    dynamic json;
    try {
      json = JsonUtils.parse(text);
    } catch (_) {
      return const [];
    }
    if (json is Map) {
      final data = json['data'] ?? json['danmaku'] ?? json['comments'];
      if (data is! List) return const [];
      json = data;
    }
    if (json is! List) return const [];
    final result = <DanmakuItem>[];
    for (final raw in json) {
      if (raw is! Map) continue;
      final text = (raw['text'] ?? raw['content'] ?? raw['body'])?.toString() ?? '';
      if (text.trim().isEmpty) continue;
      var t = raw['time'] ?? raw['t'] ?? raw['progress'];
      if (t is String) t = double.tryParse(t);
      if (t is! num) continue;
      var seconds = t.toDouble();
      if (seconds > 10000) seconds /= 1000; // ms → s
      final mode = _modeOf(raw['mode']);
      final color = _colorOf(raw['color']);
      result.add(DanmakuItem(
        time: seconds,
        text: text.trim(),
        mode: mode,
        color: color,
      ));
    }
    return result;
  }

  static int _modeOf(dynamic v) {
    final m = v is int ? v : int.tryParse(v?.toString() ?? '');
    if (m == null) return 1;
    return m;
  }

  static int _colorOf(dynamic v) {
    if (v is int) return v & 0xFFFFFF;
    var s = v?.toString() ?? '';
    if (s.startsWith('#')) s = s.substring(1);
    return (int.tryParse(s, radix: 16) ?? 0xFFFFFF) & 0xFFFFFF;
  }

  static String _unescape(String s) => s
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
}

class _TooLarge implements Exception {
  const _TooLarge();
}

/// BytesBuilder 兜底（dart:io 的同名类，避免 import 纠缠）
class BytesBuilder {
  final List<List<int>> _chunks = [];
  int _length = 0;

  int get length => _length;

  void add(List<int> bytes) {
    _chunks.add(bytes);
    _length += bytes.length;
  }

  List<int> takeBytes() {
    final out = <int>[];
    for (final c in _chunks) {
      out.addAll(c);
    }
    _chunks.clear();
    _length = 0;
    return out;
  }
}
