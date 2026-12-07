import 'package:ds_player/services/site/site_service.dart';

/// 源检测结果按接口分组（2.2.10，xu 2026-12-07 拍板：按每个接口名字分）。
/// 纯函数（可测）：只决定展示层分组，不改检测本身、不改 displayList 的
/// 行顺序之外的任何语义；没结果的组自然不存在。

/// 接口分组归属：文件夹源 → 文件夹组（名 = 文件夹名）；其余 → 当前激活
/// 接口组（名 = 接口名，在线/本地包）；无激活接口 → 单源组。
/// [folder] 为 SiteController.folderOfSite 的返回值（null = 不在文件夹）。
/// 文件夹优先于激活接口：源的物理路径落在导入文件夹里时，按文件夹归属
/// （比接口归属更具体）。
({String key, String name, String cat}) checkGroupOf({
  required String? folder,
  required SourceProfile? activeProfile,
}) {
  if (folder != null) {
    return (
      key: 'folder:$folder',
      name: folderDisplayName(folder),
      cat: '文件夹',
    );
  }
  final p = activeProfile;
  if (p != null) {
    return (
      key: 'profile:${p.id}',
      name: p.name,
      cat: SiteController.isOnlineProfile(p) ? '在线' : '本地包',
    );
  }
  return (key: 'single', name: '单源接口', cat: '');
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
/// 否则 "N 源 · " + "全部正常"（'ok'）。
({String head, String tail, String tailKind}) checkGroupCountLabel({
  required int total,
  required int dead,
  required int partial,
}) {
  final head = '$total 源 · ';
  if (dead > 0) return (head: head, tail: '$dead 失效', tailKind: 'dead');
  if (partial > 0) {
    return (head: head, tail: '$partial 部分', tailKind: 'partial');
  }
  return (head: head, tail: '全部正常', tailKind: 'ok');
}
