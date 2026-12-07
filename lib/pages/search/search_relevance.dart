import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/utils/vod_name_text.dart';

/// 聚合搜索相关度排序（2.2.16 排序 → 2.2.18 藏不沾边）：
/// 源自己按字模糊搜，壳子以前按源顺序原样拼——你要的那部在哪，全看它那个
/// 源排第几。现在按片名和搜索词的像不像打分排前面；一个字都不沾的
/// （4 档）聚合「全部」视图里藏起来（xu 2026-12-07 定「不沾边的藏起来」），
/// 单源视图不动（各源自己的结果照样全显示）。
///
/// 档位（数字越小越前）：
/// - 0：片名和搜索词完全一样
/// - 1：片名以搜索词开头
/// - 2：片名包含搜索词
/// - 3：只沾上几个字（按沾上的不同字数多→少）
/// - 4：一个字都不沾
///
/// 比较前先归一：剥 HTML 标签（CMS 搜索常带 <em> 高亮）、去空白、转小写
/// （只影响拉丁字母，中文无差）。
String normalizeSearchText(String s) =>
    stripNameHtml(s).replaceAll(RegExp(r'\s+'), '').toLowerCase();

/// 片名对搜索词的相关度：(tier, shared)，tier 见上；shared = 沾上的不同
/// 字数（只在 tier 3 有意义，其余档填 0）。
({int tier, int shared}) searchRelevance(String title, String keyword) {
  final t = normalizeSearchText(title);
  final k = normalizeSearchText(keyword);
  if (k.isEmpty) return (tier: 4, shared: 0);
  if (t == k) return (tier: 0, shared: 0);
  if (t.startsWith(k)) return (tier: 1, shared: 0);
  if (t.contains(k)) return (tier: 2, shared: 0);
  final shared = k.runes.toSet().intersection(t.runes.toSet()).length;
  if (shared == 0) return (tier: 4, shared: 0);
  return (tier: 3, shared: shared);
}

/// 聚合结果排一遍：先档位、档内沾字多的在前、同档同沾字数保持原顺序
/// （源顺序；下标兜底，List.sort 本身也是稳定的）。
/// [hideUnrelated]（2.2.18）：为真时一个字都不沾的（4 档）不进表。
List<MapEntry<T4Site, T4Vod>> sortSearchEntries(
  List<MapEntry<T4Site, T4Vod>> entries,
  String keyword, {
  bool hideUnrelated = false,
}) {
  final scored = entries.indexed.map((e) {
    final r = searchRelevance(e.$2.value.vodName, keyword);
    return (entry: e.$2, tier: r.tier, shared: r.shared, index: e.$1);
  }).toList();
  return (scored
        ..sort((a, b) {
          if (a.tier != b.tier) return a.tier.compareTo(b.tier);
          if (a.shared != b.shared) return b.shared.compareTo(a.shared);
          return a.index.compareTo(b.index);
        }))
      .where((e) => !hideUnrelated || e.tier < 4)
      .map((e) => e.entry)
      .toList();
}
