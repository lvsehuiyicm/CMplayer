part of 'legado_rule.dart';

/// @XPath 与 JSONPath 子集（规则引擎拆分文件，同 library 共享私有成员）。
extension LegadoRuleXpath on LegadoRule {
  // ===== @XPath: 子集 =====

  static Object? evalXpath(Object? content, String seg, bool wantList) {
    final root = LegadoRule._asElement(content);
    if (root == null) return wantList ? const [] : '';
    var expr = seg.trim();
    String? extractor;
    if (expr.endsWith('/text()')) {
      extractor = 'text';
      expr = expr.substring(0, expr.length - 7);
    }
    final attrMatch = RegExp(r'/@([\w-]+)$').firstMatch(expr);
    if (attrMatch != null) {
      extractor = attrMatch.group(1);
      expr = expr.substring(0, attrMatch.start);
    }
    var current = <dom.Element>[root];
    final steps = _xpathSteps(expr);
    for (final (descendant, step) in steps) {
      final next = <dom.Element>[];
      for (final el in current) {
        next.addAll(_xpathStep(el, step, descendant));
      }
      current = LegadoRule._dedupe(next);
      if (current.isEmpty) break;
    }
    if (extractor != null) {
      final values = [for (final el in current) LegadoRule._extract(el, extractor)];
      return wantList ? values : (values.isEmpty ? '' : values.first);
    }
    return wantList
        ? current
        : (current.isEmpty ? '' : LegadoRule._elementText(current.first));
  }

  static List<(bool, String)> _xpathSteps(String expr) {
    final out = <(bool, String)>[];
    var i = 0;
    var descendant = false;
    if (expr.startsWith('//')) {
      descendant = true;
      i = 2;
    } else if (expr.startsWith('/')) {
      i = 1;
    } else if (expr.startsWith('./')) {
      i = 2;
    }
    var depth = 0;
    var quote = '';
    var start = i;
    while (i < expr.length) {
      final c = expr[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
      } else if (c == '"' || c == "'") {
        quote = c;
      } else if (c == '[') {
        depth++;
      } else if (c == ']') {
        depth--;
      } else if (c == '/' && depth == 0) {
        final step = expr.substring(start, i).trim();
        if (step.isNotEmpty) out.add((descendant, step));
        if (i + 1 < expr.length && expr[i + 1] == '/') {
          descendant = true;
          i += 2;
        } else {
          descendant = false;
          i += 1;
        }
        start = i;
        continue;
      }
      i++;
    }
    final last = expr.substring(start).trim();
    if (last.isNotEmpty) out.add((descendant, last));
    return out;
  }

  static List<dom.Element> _xpathStep(
    dom.Element root,
    String step,
    bool descendant,
  ) {
    if (step == '..') {
      final p = root.parent;
      return p == null ? const [] : [p];
    }
    if (step == '.') return [root];
    final m = RegExp(r'^([\w*-]+)((?:\[[^\]]*\])*)$').firstMatch(step);
    if (m == null) return const [];
    final tag = m.group(1)!.toLowerCase();
    final predicates =
        RegExp(r'\[([^\]]*)\]').allMatches(m.group(2)!).map((e) => e.group(1)!).toList();

    bool tagOk(dom.Element el) => tag == '*' || el.localName == tag;
    var pool = descendant
        ? root.querySelectorAll('*').where(tagOk).toList()
        : root.children.where(tagOk).toList();

    for (final pred in predicates) {
      final p = pred.trim();
      final pos = int.tryParse(p);
      if (pos != null) {
        final i = pos < 0 ? pool.length + pos : pos - 1;
        pool = i >= 0 && i < pool.length ? [pool[i]] : const [];
        continue;
      }
      pool = pool.where((el) => _xpathPredicate(el, p)).toList();
    }
    return pool;
  }

  static bool _xpathPredicate(dom.Element el, String p) {
    var m = RegExp(r'''^@([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')$''').firstMatch(p);
    if (m != null) {
      return el.attributes[m.group(1)] == (m.group(2) ?? m.group(3));
    }
    m = RegExp(r'^@([\w-]+)$').firstMatch(p);
    if (m != null) return el.attributes.containsKey(m.group(1));
    m = RegExp(r'''^contains\(@([\w-]+)\s*,\s*(?:"([^"]*)"|'([^']*)')\)$''')
        .firstMatch(p);
    if (m != null) {
      return (el.attributes[m.group(1)] ?? '')
          .contains(m.group(2) ?? m.group(3) ?? '');
    }
    m = RegExp(r'''^text\(\)\s*=\s*(?:"([^"]*)"|'([^']*)')$''').firstMatch(p);
    if (m != null) {
      return LegadoRule._elementText(el) == (m.group(1) ?? m.group(2));
    }
    m = RegExp(r'''^contains\(text\(\)\s*,\s*(?:"([^"]*)"|'([^']*)')\)$''')
        .firstMatch(p);
    if (m != null) {
      return LegadoRule._elementText(el).contains(m.group(1) ?? m.group(2) ?? '');
    }
    m = RegExp(r'''^contains\(\.\s*,\s*(?:"([^"]*)"|'([^']*)')\)$''')
        .firstMatch(p);
    if (m != null) {
      return LegadoRule._elementText(el).contains(m.group(1) ?? m.group(2) ?? '');
    }
    return false;
  }

  // ===== JSONPath 子集 =====

  static Object? evalJsonPath(Object? content, String seg, bool wantList) {
    final json = LegadoRule._asJson(content) ?? content;
    final values = _jsonPath(json, seg.trim());
    if (wantList) return values;
    return values.isEmpty ? '' : values.first;
  }

  static Object? _jsonField(Object? json, String field) {
    Object? cur = json;
    for (final part in field.split('.')) {
      if (cur is Map) {
        cur = cur[part];
      } else if (cur is List) {
        final i = int.tryParse(part);
        if (i == null) return null;
        final idx = i < 0 ? cur.length + i : i;
        if (idx < 0 || idx >= cur.length) return null;
        cur = cur[idx];
      } else {
        return null;
      }
    }
    return cur;
  }

  static List<Object?> _jsonPath(Object? root, String expr) {
    var e = expr;
    if (e.startsWith(r'$')) e = e.substring(1);
    var current = <Object?>[root];
    var i = 0;
    while (i < e.length) {
      if (e.startsWith('..', i)) {
        // 递归下降 ..field
        i += 2;
        final m = RegExp(r'^[\w-]+').firstMatch(e.substring(i));
        if (m == null) break;
        final field = m.group(0)!;
        i += field.length;
        final next = <Object?>[];
        void walk(Object? v) {
          if (v is Map) {
            if (v.containsKey(field)) next.add(v[field]);
            v.values.forEach(walk);
          } else if (v is List) {
            v.forEach(walk);
          }
        }

        current.forEach(walk);
        current = next;
      } else if (e[i] == '.') {
        i++;
        if (i < e.length && e[i] == '*') {
          i++;
          current = [
            for (final v in current)
              if (v is Map) ...v.values else if (v is List) ...v,
          ];
          continue;
        }
        final m = RegExp(r'^[\w-]+').firstMatch(e.substring(i));
        if (m == null) break;
        final field = m.group(0)!;
        i += field.length;
        current = [
          for (final v in current)
            if (v is Map && v.containsKey(field))
              v[field]
            else if (v is List)
              for (final item in v)
                if (item is Map && item.containsKey(field)) item[field],
        ];
      } else if (e[i] == '[') {
        final end = e.indexOf(']', i);
        if (end < 0) break;
        final body = e.substring(i + 1, end).trim();
        i = end + 1;
        if (body == '*') {
          current = [
            for (final v in current)
              if (v is List) ...v else if (v is Map) ...v.values,
          ];
        } else if (body.startsWith('?')) {
          current = _jsonFilter(current, body);
        } else if (body.startsWith("'") || body.startsWith('"')) {
          final field = body.substring(1, body.length - 1);
          current = [
            for (final v in current)
              if (v is Map && v.containsKey(field)) v[field],
          ];
        } else {
          final idx = int.tryParse(body);
          if (idx == null) {
            current = const [];
          } else {
            current = [
              for (final v in current)
                if (v is List)
                  if ((idx < 0 ? v.length + idx : idx) >= 0 &&
                      (idx < 0 ? v.length + idx : idx) < v.length)
                    v[idx < 0 ? v.length + idx : idx],
            ];
          }
        }
      } else {
        break;
      }
      if (current.isEmpty) break;
    }
    return current.where((v) => v != null).toList();
  }

  static List<Object?> _jsonFilter(List<Object?> current, String body) {
    // [?(@.field=='v')] / [?(@.field)] 子集
    final m = RegExp(r'''^\(\s*@\.([\w-]+)\s*(?:==\s*(?:"([^"]*)"|'([^']*)'|([\d.]+)))?\s*\)$''')
        .firstMatch(body.substring(1));
    if (m == null) return const [];
    final field = m.group(1)!;
    final expected = m.group(2) ?? m.group(3) ?? m.group(4);
    final out = <Object?>[];
    for (final v in current) {
      final items = v is List ? v : [v];
      for (final item in items) {
        if (item is! Map) continue;
        final actual = item[field];
        if (expected == null) {
          if (actual != null && actual != false && actual != '') out.add(item);
        } else if (actual?.toString() == expected) {
          out.add(item);
        }
      }
    }
    return out;
  }
}
