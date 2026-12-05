/// UTF-16 坏字符清洗（2.1.22）：源站 JSON 里的坏 `\uXXXX` 转义、实体解码
/// 产出的孤立代理（lone surrogate），在 release 下不崩、但那段文字
/// 渲染空白。每个不成对的代理码元换成 U+FFFD，合法代理对原样保留。
///
/// 两个入口共用：JsonUtils.parse（全部爬虫结果）与 stripNameHtml
///（全部展示标题）。

/// 清洗单个字符串：无代理码元时原串原样返回（零分配）。
String sanitizeUtf16(String s) {
  var hasSurrogate = false;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c >= 0xD800 && c <= 0xDFFF) {
      hasSurrogate = true;
      break;
    }
  }
  if (!hasSurrogate) return s;
  final out = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c >= 0xD800 && c <= 0xDBFF) {
      // 高代理：后跟低代理才成对，否则孤立
      if (i + 1 < s.length) {
        final n = s.codeUnitAt(i + 1);
        if (n >= 0xDC00 && n <= 0xDFFF) {
          out.writeCharCode(c);
          out.writeCharCode(n);
          i++;
          continue;
        }
      }
      out.writeCharCode(0xFFFD);
    } else if (c >= 0xDC00 && c <= 0xDFFF) {
      // 孤立低代理
      out.writeCharCode(0xFFFD);
    } else {
      out.writeCharCode(c);
    }
  }
  return out.toString();
}

/// 递归清洗解码结构里的全部字符串（Map/List/String；其余原样返回）。
/// 干净的子结构返回原对象（零分配、零拷贝），只有确实含坏字符的
/// 容器才新建。非 String 键的 Map 不会由 JSON 解码产生，不处理。
dynamic sanitizeUtf16Deep(dynamic value) {
  if (value is String) return sanitizeUtf16(value);
  if (value is Map<String, dynamic>) {
    Map<String, dynamic>? out;
    for (final e in value.entries) {
      final nk = sanitizeUtf16(e.key);
      final nv = sanitizeUtf16Deep(e.value);
      if (out != null) {
        out[nk] = nv;
      } else if (nk != e.key || !identical(nv, e.value)) {
        out = Map<String, dynamic>.from(value);
        if (nk != e.key) out.remove(e.key);
        out[nk] = nv;
      }
    }
    return out ?? value;
  }
  if (value is List) {
    List<dynamic>? out;
    for (var i = 0; i < value.length; i++) {
      final nv = sanitizeUtf16Deep(value[i]);
      if (out != null) {
        out[i] = nv;
      } else if (!identical(nv, value[i])) {
        out = List<dynamic>.from(value);
        out[i] = nv;
      }
    }
    return out ?? value;
  }
  return value;
}
