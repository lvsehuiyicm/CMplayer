import 'dart:math' show Random;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/site_family.dart';
import 'package:ds_player/utils/source_kind.dart';

/// 自定义底部导航标签页配置（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §2.1）：
/// 用户自建特化 tab——tab 内容是点播页镜像，换源/收藏/历史被源过滤
/// 条件收敛。框架不穷举任何预设：类别值域跟随源生态动态生成。
///
/// 匹配语义：类别/源类型/白名单三维之间并集、维内 OR；三维全空 = 匹配
/// 全部源（行为同点播，允许创建）。本文件禁 import site_service
/// （SiteController 的作用域自愈要用 [matchCustomTab]，反向依赖会循环，
/// 红线 R2）。
class CustomTabConfig {
  /// 稳定 id（创建时生成），作用域/持久化锚点（scopedSite/tag 都用它）
  final String id;

  /// tab 名（用户任意输入，建议 ≤4 字）
  final String label;

  /// emoji 图标（非空优先渲染；空走 [iconKey]）
  final String? emoji;

  /// 图片图标路径（`file:///sdcard/x.png` 本地文件 或 `assets://images/x.png`
  /// 内置资产；非空时渲染优先级最高：iconPath > emoji > iconKey）
  final String? iconPath;

  /// 预设图标 key（emoji 空时兜底；UI 层单点映射表 → IconData）
  final String iconKey;

  /// 类别过滤（归一化类别字面，空 = 不限）
  final List<String> categories;

  /// 源类型过滤（家族 tag：web/ds/dr2/dr3/py/hipy/cat/jar，判定 =
  /// [matchSiteFamilyTag]；空 = 不限。2026-10-13 加维）
  final List<String> types;

  /// 源白名单（site.key 列表，空 = 不限）
  final List<String> siteKeys;

  /// 是否显示在底栏（停用保留配置）
  final bool enabled;

  const CustomTabConfig({
    required this.id,
    required this.label,
    this.emoji,
    this.iconPath,
    this.iconKey = '',
    this.categories = const [],
    this.types = const [],
    this.siteKeys = const [],
    this.enabled = true,
  });

  /// 新建时的 id 生成（时间戳 36 进制 + 真随机尾，够防碰撞）
  static String newId() =>
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}'
      '${_rnd.nextInt(0x7fffffff).toRadixString(36)}';

  static final _rnd = Random();

  CustomTabConfig copyWith({
    String? id,
    String? label,
    String? emoji,
    String? iconPath,
    String? iconKey,
    List<String>? categories,
    List<String>? types,
    List<String>? siteKeys,
    bool? enabled,
  }) =>
      CustomTabConfig(
        id: id ?? this.id,
        label: label ?? this.label,
        emoji: emoji ?? this.emoji,
        iconPath: iconPath ?? this.iconPath,
        iconKey: iconKey ?? this.iconKey,
        categories: categories ?? this.categories,
        types: types ?? this.types,
        siteKeys: siteKeys ?? this.siteKeys,
        enabled: enabled ?? this.enabled,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        if (emoji != null && emoji!.isNotEmpty) 'emoji': emoji,
        if (iconPath != null && iconPath!.isNotEmpty) 'iconPath': iconPath,
        'iconKey': iconKey,
        'categories': categories,
        'types': types,
        'siteKeys': siteKeys,
        'enabled': enabled,
      };

  factory CustomTabConfig.fromJson(dynamic json) {
    if (json is! Map) return const CustomTabConfig(id: '', label: '');
    String str(Object? v) => v?.toString() ?? '';
    return CustomTabConfig(
      id: str(json['id']),
      label: str(json['label']),
      emoji: json['emoji'] == null ? null : str(json['emoji']),
      iconPath: json['iconPath'] == null ? null : str(json['iconPath']),
      iconKey: str(json['iconKey']),
      categories: (json['categories'] as List? ?? const [])
          .map((e) => e.toString())
          .toList(),
      types: (json['types'] as List? ?? const [])
          .map((e) => e.toString())
          .toList(),
      siteKeys: (json['siteKeys'] as List? ?? const [])
          .map((e) => e.toString())
          .toList(),
      enabled: json['enabled'] is! bool || json['enabled'] as bool,
    );
  }

  /// Pref.customTabs 整表反序列化（坏项静默剔除，不炸整表）
  static List<CustomTabConfig> listFromPref(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    final list = JsonUtils.parseList(raw);
    if (list == null) return const [];
    return list
        .map(CustomTabConfig.fromJson)
        .where((c) => c.id.isNotEmpty && c.label.isNotEmpty)
        .toList();
  }
}

/// 单点匹配判定（全 app 唯一入口，docs/ui/CUSTOM-NAV-TAB-DESIGN.md §2.1）：
/// 维度内 OR、维度间 **并集**——设置过的维度才参与（空维度 = 不参与而非
/// 不限，否则 OR 会被空维度短路恒真），任一参与维度命中即收录。三维全空
/// = 匹配全部源。2026-10-03 用户拍板由交集改并集：显式勾选的源不被类别
/// 条件收窄（勾 26 个源 + 选短剧类 → 26 个全保留 + 短剧类补充）；
/// 2026-10-13 加源类型维（web/ds/dr2/dr3/py/hipy/cat/jar，同并集语义）
bool matchCustomTab(CustomTabConfig cfg, T4Site site) {
  final hasCat = cfg.categories.isNotEmpty;
  final hasTypes = cfg.types.isNotEmpty;
  final hasKeys = cfg.siteKeys.isNotEmpty;
  if (!hasCat && !hasTypes && !hasKeys) return true; // 三维全空 = 匹配全部源
  final catOk = hasCat && cfg.categories.contains(siteCategoryOf(site));
  final typeOk = hasTypes && cfg.types.any((t) => matchSiteFamilyTag(site, t));
  final keyOk = hasKeys && cfg.siteKeys.contains(site.key);
  return catOk || typeOk || keyOk;
}

/// 命中源集合（调用方传 SiteController.to.sites 现算，勿缓存结果——
/// sites 是实时反映源增删的合成视图）
List<T4Site> matchSites(List<T4Site> all, CustomTabConfig cfg) =>
    all.where((s) => matchCustomTab(cfg, s)).toList();

/// 命中源 key 集合（收藏/历史过滤用）
Set<String> matchSiteKeys(List<T4Site> all, CustomTabConfig cfg) =>
    matchSites(all, cfg).map((s) => s.key).toSet();

/// 条件摘要（管理页卡片/编辑预览共用单点，勿散拼字符串）：
/// 「类别：小说 · 音乐 · 12 个源」/「类型：WEB · DR2」/「指定 5 个源」/
/// 「全部源（同点播）」
String matchSummary(List<T4Site> all, CustomTabConfig cfg) {
  final n = matchSites(all, cfg).length;
  final cond = cfg.categories.isEmpty
      ? null
      : '类别：${cfg.categories.join(' · ')}';
  final types = cfg.types.isEmpty
      ? null
      : '类型：${cfg.types.map((t) => t.toUpperCase()).join(' · ')}';
  final keys = cfg.siteKeys.isEmpty ? null : '指定 ${cfg.siteKeys.length} 个源';
  final tail = cfg.categories.isEmpty && cfg.types.isEmpty && cfg.siteKeys.isEmpty
      ? '全部源（同点播）· $n'
      : '$n 个源';
  return [?cond, ?types, ?keys, tail].join(' · ');
}
