import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/site_checker.dart';
import 'package:ds_player/services/site/site_service.dart';

/// 源检测结果按接口分组（2.2.10，xu 2026-12-07 拍板：按每个接口名字分）。
/// 纯函数（可测）：只决定展示层分组与闲时行合成，不改检测本身、不改统计
/// 口径；2.2.14 起闲时也列全部接口（没测过的补未检测行）。

/// 接口分组归属：文件夹源 → 文件夹组（名 = 文件夹名）；其余 → 该源所属
/// 接口组（名 = 接口名，在线/本地包）；无所属接口 → 单源组。
/// [folder] 为 SiteController.folderOfSite 的返回值（null = 不在文件夹）。
/// 文件夹优先于所属接口：源的物理路径落在导入文件夹里时，按文件夹归属
/// （比接口归属更具体）。
({String key, String name, String cat}) checkGroupOf({
  required String? folder,
  required SourceProfile? profile,
}) {
  if (folder != null) {
    return (
      key: 'folder:$folder',
      name: folderDisplayName(folder),
      cat: '文件夹',
    );
  }
  final p = profile;
  if (p != null) {
    return (
      key: 'profile:${p.id}',
      name: p.name,
      cat: SiteController.isOnlineProfile(p) ? '在线' : '本地包',
    );
  }
  return (key: 'single', name: '单源接口', cat: '');
}

/// 全量待测源拼装（2.2.13：检测不再只看当前接口，而是全部接口 + 全部手动/
/// 本地源）。纯函数（可测）：只决定待测集合，不碰检测本身。
/// [profiles] 全部接口（按源管理页顺序）；[profileSitesOf] 按接口 id 取
/// 该接口的站点（调用方供数：SiteController.profileSites 同款含改名覆盖 +
/// py/qjs-online 过滤）；[manualSites] 全部手动/本地源注册表。
/// 顺序 = 接口顺序（各接口内保持原顺序）+ 手动/本地源；按 key 去重，先
/// 出现者胜；同时返回 key→站点 与 key→所属接口（手动/本地源无所属接口）。
({List<T4Site> sites, Map<String, T4Site> byKey, Map<String, SourceProfile> profileByKey})
    assembleAllCheckSites({
  required List<SourceProfile> profiles,
  required List<T4Site> Function(String profileId) profileSitesOf,
  required Iterable<T4Site> manualSites,
}) {
  final sites = <T4Site>[];
  final byKey = <String, T4Site>{};
  final profileByKey = <String, SourceProfile>{};
  void add(T4Site s, SourceProfile? p) {
    if (byKey.containsKey(s.key)) return;
    byKey[s.key] = s;
    sites.add(s);
    if (p != null) profileByKey[s.key] = p;
  }

  for (final p in profiles) {
    for (final s in profileSitesOf(p.id)) {
      add(s, p);
    }
  }
  for (final s in manualSites) {
    add(s, null);
  }
  return (sites: sites, byKey: byKey, profileByKey: profileByKey);
}

/// 闲时列表合成（2.2.14：检测页闲时也列全部接口，没测过的源显示未检测，
/// 点组头「检测」就能只测它——此前闲时只显示上次报告里的源，没测过的组
/// 根本不出现）。纯函数（可测）：只决定行集合，不碰检测本身、不改统计
/// 口径（统计卡仍用 _mergedResults）。
/// [sites] 已按范围 chips 过滤的待测源（调用方供数：scopeSites）；
/// [resultsByKey] 本轮 + 上次报告的合并表（_mergedResults）；
/// [siteTypeOf] 取类型徽标（调用方供数：typeBadgeOf）。
List<SiteCheckResult> assembleIdleCheckRows({
  required List<T4Site> sites,
  required Map<String, SiteCheckResult> resultsByKey,
  required String Function(T4Site site) siteTypeOf,
}) {
  final rows = <SiteCheckResult>[];
  for (final s in sites) {
    final r = resultsByKey[s.key];
    if (r != null) {
      rows.add(r);
    } else {
      rows.add(SiteCheckResult(
        siteKey: s.key,
        siteName: s.name,
        siteType: siteTypeOf(s),
        verdict: SiteVerdict.pending,
        okSteps: 0,
        totalSteps: 0,
        costMs: 0,
        steps: const [],
        checkedAt: 0,
      ));
    }
  }
  return rows;
}

/// 文件夹显示名：去尾斜杠后取最后一段；无斜杠 → 原样。
String folderDisplayName(String folder) {
  final t = folder.endsWith('/')
      ? folder.substring(0, folder.length - 1)
      : folder;
  final i = t.lastIndexOf('/');
  return i < 0 ? t : t.substring(i + 1);
}

/// 组计数分段：dead > 0 → "N 源 · " + "M 失效"（tailKind 'dead'，调用方
/// 标红）；否则 partial > 0 → "N 源 · " + "P 部分"（'partial'，标 amber）；
/// 否则一个都没测过 → "N 源 · " + "未检测"（'pending'，灰；2.2.15：此前
/// 没测过的组也写「全部正常」，撒旦 207 源一个没测就显示全部正常，假的）；
/// 否则 "N 源 · " + "全部正常"（'ok'）。
({String head, String tail, String tailKind}) checkGroupCountLabel({
  required int total,
  required int dead,
  required int partial,
  required int tested,
}) {
  final head = '$total 源 · ';
  if (dead > 0) return (head: head, tail: '$dead 失效', tailKind: 'dead');
  if (partial > 0) {
    return (head: head, tail: '$partial 部分', tailKind: 'partial');
  }
  if (total > 0 && tested == 0) {
    return (head: head, tail: '未检测', tailKind: 'pending');
  }
  return (head: head, tail: '全部正常', tailKind: 'ok');
}
