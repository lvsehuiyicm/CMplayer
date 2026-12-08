import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/site_backup.dart';
import 'package:path/path.dart' as p;

/// 电视源注册表共享层（2026-10-16 新增，EPG/电视设置弹窗批次）：
/// `liveProfiles`（自定义地址列表）/ `livesOverrides`（接口 lives 本地覆盖
/// 层）/ `customLiveUrl`（启用中的自定义地址）/ `defaultLiveUrl`（接口默认
/// 选择）四个键的**唯一读写实现**——设置页源管理与电视页设置弹窗双消费，
/// 防两处各写一份的双源漂移（帧式与保留键语义见各方法注释）。
abstract final class LiveProfiles {
  static const _profilesKey = 'liveProfiles';
  static const _overridesKey = 'livesOverrides';
  static const defaultKey = 'defaultLiveUrl';

  /// 自定义电视地址列表（{name,url,ua,epg}；旧条目无 ua/epg 键兼容为空）
  static List<({String name, String url, String ua, String epg})> list() =>
      (GStorage.site.get(_profilesKey) as List? ?? const [])
          .map((e) {
            if (e is Map) {
              return (
                name: (e['name'] ?? '').toString(),
                url: (e['url'] ?? '').toString(),
                ua: (e['ua'] ?? '').toString(),
                epg: (e['epg'] ?? '').toString(),
              );
            }
            return (name: '', url: e.toString(), ua: '', epg: '');
          })
          .where((p) => p.url.isNotEmpty)
          .toList();

  /// 保存列表。保留原条目的额外键（marketId/marketVer——市场电视源包的
  /// 安装态凭据）：2026-10-14 用户实锤叠加根修——此前整表重写只剩 4 字段，
  /// marketId 被剥离后市场重装匹配不到旧条目（kept 过滤失效）→ 每装一次
  /// append 2 条
  static void save(List<({String name, String url, String ua, String epg})> list) {
    final prev = <String, Map>{};
    for (final e in (GStorage.site.get(_profilesKey) as List? ?? const [])) {
      if (e is Map) prev[e['url']?.toString() ?? ''] = e;
    }
    GStorage.site.put(_profilesKey, [
      for (final p in list)
        // 原条目全键打底（url 匹配），4 字段覆盖用户编辑值
        {
          ...?prev[p.url],
          'name': p.name,
          'url': p.url,
          'ua': p.ua,
          'epg': p.epg,
        },
    ]);
    SiteBackup.save(); // 崩溃兜底：site box 直写点也要进 JSON 快照
  }

  /// 单独更新某条目的 epg 字段（EPG 设置里「套用接口 EPG 到手动源」用；
  /// 未匹配 url 时静默，防误建条目）
  static void updateEpg(String url, String epg) {
    final items = list();
    final i = items.indexWhere((p) => p.url == url);
    if (i < 0) return;
    final old = items[i];
    items[i] = (name: old.name, url: old.url, ua: old.ua, epg: epg);
    save(items);
  }

  /// 当前启用的自定义电视地址（空 = 接口默认）
  static String get activeUrl =>
      (GStorage.setting.get(SettingBoxKey.customLiveUrl) ?? '').toString();

  /// 从手机上选的直播文件（.m3u/.txt）派生一条手动电视源：名字 = 文件名
  /// 去扩展名，地址 = file:// 绝对路径。纯函数（源管理页「添加电视文件」
  /// 入口用；T4Request.get 本来就对 file:// 走读盘短路）。
  static ({String name, String url, String ua, String epg}) fromFilePath(
    String path,
  ) =>
      (
        name: p.basenameWithoutExtension(path),
        url: 'file://$path',
        ua: '',
        epg: '',
      );

  /// 接口默认电视源选择（空 = 第一条）。存 site box 跟 liveProfiles 同箱
  /// 进 SiteBackup 快照
  static String get defaultUrl =>
      (GStorage.site.get(defaultKey) ?? '').toString();

  static void setDefaultUrl(String url) {
    GStorage.site.put(defaultKey, url);
    SiteBackup.save(); // site box 直写点进 JSON 快照
  }

  /// 启用自定义地址（[url] 空 = 切回接口默认）
  static void activate(String url) {
    GStorage.setting.put(SettingBoxKey.customLiveUrl, url);
    SiteBackup.save();
  }

  /// 接口 lives 本地覆盖层（2026-09-20：服务端下发的 ua/epg 不对时本地
  /// 调整；按 url 键控 {url:{ua,epg}}，ua/epg 清空 = 恢复下发值）
  static Map<String, dynamic> overrides() {
    final raw = GStorage.site.get(_overridesKey);
    final out = <String, dynamic>{};
    if (raw is Map) {
      for (final e in raw.entries) {
        if (e.value is Map) {
          out[e.key.toString()] = Map<String, dynamic>.from(e.value as Map);
        }
      }
    }
    return out;
  }

  static void saveOverride(String url, String ua, String epg) {
    final ov = overrides();
    if (ua.isEmpty && epg.isEmpty) {
      ov.remove(url); // 双空 = 恢复下发值
    } else {
      ov[url] = {'ua': ua, 'epg': epg};
    }
    GStorage.site.put(_overridesKey, ov);
    SiteBackup.save();
  }

  static bool isOverridden(String url) => overrides().containsKey(url);
}
