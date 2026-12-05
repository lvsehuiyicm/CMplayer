import 'package:flutter/widgets.dart';

import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/utf16_sanitize.dart';

/// T4 源剧名常被插入 `<em>关键词</em>` 等高亮 HTML（搜索结果最常见，
/// 部分源在推荐/分类里也带）。两个口径：
/// - [stripNameHtml]：剥标签 + 实体解码 → 纯文本（跑马灯滚动、详情页
///   大标题、播放器顶栏等非富文本位）
/// - [buildNameSpans]：拆 `<em>` 段为主题色高亮 TextSpan（静态卡片标题）
final RegExp _tagRe = RegExp(r'<[^>]*>');
final RegExp _emRe = RegExp(r'<em>(.*?)</em>', caseSensitive: false);
final RegExp _entityRe = RegExp(r'&(amp|lt|gt|quot|apos|nbsp|#\d+);');

String _decodeEntities(String s) {
  return s.replaceAllMapped(_entityRe, (m) {
    final e = m.group(1)!;
    return switch (e) {
      'amp' => '&',
      'lt' => '<',
      'gt' => '>',
      'quot' => '"',
      'apos' => "'",
      'nbsp' => ' ',
      _ => _charFromEntityCode(int.tryParse(e.substring(1))),
    };
  });
}

/// `&#N;` 实体码点 → 字符：代理区（0xD800–0xDFFF）与 >0x10FFFF 的非法
/// 码点不产孤立代理、也不抛错，统一给 U+FFFD（2.1.22；此前
/// String.fromCharCode 在代理区静默产孤立代理、超界抛 ArgumentError）。
/// tryParse 失败（超长数字溢出）同样给 U+FFFD。
String _charFromEntityCode(int? n) {
  if (n == null || n > 0x10FFFF || (n >= 0xD800 && n <= 0xDFFF)) {
    return '\uFFFD';
  }
  return String.fromCharCode(n);
}

/// 剥掉所有 HTML 标签并解码常见实体，得纯文本；末尾过一遍
/// sanitizeUtf16——源串里已有的孤立代理（JSON 坏转义漏网时）同样洗掉
String stripNameHtml(String s) =>
    sanitizeUtf16(_decodeEntities(s.replaceAll(_tagRe, '')));

// ===== 弹幕接口匹配用的标题清洗（2026-09-21，参考 danmu_api 接入文档 §4.2）=====

/// 匹配用的噪声词：这些词出现在标题里会让服务端搜不到（它是拿整个字符串去
/// 各平台搜的）。词表取常见形态，不追求穷举——**清洗只是提高命中率的一环，
/// 真正的兜底是多标题回退链**（cleanTitleForMatch 的调用方逐级尝试）。
final RegExp _matchNoiseRe = RegExp(
  // 括号形态的附加信息：中英文方/圆括号、书名号
  r'[\[【(（〈《][^\]】)）〉》]*[\]】)）〉》]'
  // 年份（19xx / 20xx）
  r'|(?:19|20)\d{2}'
  // 画质/版本/集数/语言等常见噪声词（词边界内匹配）
  r'|(?<![A-Za-z0-9])(?:HD|BD|4K|8K|蓝光|高清|超清|抢鲜|抢先|完整版|未删减'
  r'|国语|粤语|双语|中字|中配|日配|原声'
  r'|更新至\s*\d+\s*[集话期]?|全\s*\d+\s*[集话期]|已完结|完结|全集'
  r')(?![A-Za-z0-9])',
  caseSensitive: false,
);

/// 弹幕匹配用标题清洗：剥标签 → 去噪声（括号内容/年份/画质/集数/语言）。
///
/// 与 [stripNameHtml] 的区别：后者只剥 HTML（用于展示，不能改变用户看到的
/// 文字），本函数**主动删词**（用于把标题喂给弹幕服务搜索，越干净命中率越高）。
/// 例：`名侦探柯南（中配）【更新至1273集】` → `名侦探柯南`。
String cleanTitleForMatch(String raw) {
  var s = stripNameHtml(raw);
  if (s.isEmpty) return s;
  s = s
      .replaceAll(_matchNoiseRe, ' ')
      // 分隔符归一成空格（_ - | / · 等）
      .replaceAll(RegExp(r'[_\-|/\·．]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  return s;
}

/// 生成「多标题回退链」（依次尝试，谁先有结果用谁）。
///
/// 顺序依据（2026-09-21 依 danmu_api 接入文档 §4.2 的实战结论）：
/// 1. **清洗后**的标题——最可能命中（去掉了平台后缀/集数噪声），且比原始
///    标题短，服务端模糊匹配更容易；
/// 2. **原始标题**——清洗有可能误删有意义的词（如片名本身含年份、或片名
///    带「全集」字样），留作第二手；
/// 3. 若清洗后与原串相同则去重。
///
/// 空串与重复项会被剔除；返回至少一项（除非输入全空）。
List<String> titleFallbackChain(String raw) {
  final cleaned = cleanTitleForMatch(raw);
  final original = stripNameHtml(raw).trim();
  final out = <String>[];
  for (final t in [cleaned, original]) {
    if (t.isNotEmpty && !out.contains(t)) out.add(t);
  }
  return out;
}

/// 拆 `<em>` 高亮段为 TextSpan：em 内容用主题色加粗，其余普通文本。
/// 无 em 时返回单段剥标签文本（调用方拿到结果直接给 Text.rich）
List<TextSpan> buildNameSpans(String text, {TextStyle? base}) {
  final emStyle = (base ?? const TextStyle()).copyWith(
    color: AppColors.primary,
    fontWeight: FontWeight.w600,
  );
  final spans = <TextSpan>[];
  var last = 0;
  for (final m in _emRe.allMatches(text)) {
    if (m.start > last) {
      spans.add(TextSpan(
          text: stripNameHtml(text.substring(last, m.start)), style: base));
    }
    spans.add(TextSpan(text: stripNameHtml(m.group(1)!), style: emStyle));
    last = m.end;
  }
  if (spans.isEmpty) {
    return [TextSpan(text: stripNameHtml(text), style: base)];
  }
  if (last < text.length) {
    spans.add(
        TextSpan(text: stripNameHtml(text.substring(last)), style: base));
  }
  return spans;
}
