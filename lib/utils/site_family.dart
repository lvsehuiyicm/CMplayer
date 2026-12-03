import 'package:ds_player/models/t4/t4.dart';

/// 固定家族 tag（在动态 [xx] tag 之外常驻）：按源 key 前缀 + api 特征词 +
/// 名称标记归家，真实 key 形态 drpy2_*/catvod_*/hipy_py_*/local_drpy3_*
///（site_service 实测注释）。顺序 2026-10-13 用户拍板：cat 紧跟 dr3、
/// php 殿后 hipy。换源弹层固定 tag 与自定义标签页「源类型」过滤共用
///（单点，勿在页面复制）。
const List<String> kSitePickerFixedTags = [
  'ds',
  'dr2',
  'dr3',
  'cat',
  'py',
  'hipy',
  'php',
  'web',
  'jar',
];

/// 固定家族 tag → 源匹配判定（纯函数，供弹层过滤与单测共用）。
/// 三路信号：key 前缀（drpy2_*/catvod_*/hipy_py_*/local_drpy3_*）、api 特征词
/// （drpy2.min.js 等引擎路径）、名称家族标记（接口源的名称后缀
/// 「(DS)/(DR2)/(hipy)/(PY)/(DR3)」形态，括号锚定防误伤普通词）。
/// py 只识本地源（py-local/(PY)），线上 py 源归 hipy 不重叠；
/// dr3 兼容存量 (D3) 名称（2026-09-19 todo4#8 命名统一为 (DR3)）
bool matchSiteFamilyTag(T4Site s, String tag) {
  final key = s.key.toLowerCase();
  final api = s.api.toLowerCase();
  final name = s.name.toLowerCase();
  switch (tag) {
    case 'ds':
      return key.startsWith('ds') ||
          name.startsWith('ds') ||
          name.contains('(ds)');
    case 'dr2':
      return key.startsWith('dr2') ||
          key.startsWith('drpy2') ||
          api.contains('drpy2') ||
          name.contains('(dr2)');
    case 'hipy':
      return key.startsWith('hipy') ||
          api.contains('hipy') ||
          api.endsWith('.py') ||
          s.isPy ||
          name.contains('(hipy)');
    case 'cat':
      return key.startsWith('cat') ||
          api.contains('catvod') ||
          name.contains('(cat)');
    case 'py':
      return s.sourceType == 'py-local' || name.contains('(py)');
    case 'dr3':
      return key.startsWith('local_drpy3') ||
          key.startsWith('drpy3') ||
          s.isDrpy3 ||
          name.contains('(dr3)') ||
          name.contains('(d3)');
    case 'php':
      // php 源家族（drpyS do=php / hipy php 引擎）：key 前缀 + api 以
      // .php 结尾 + 名称 (PHP) 标记三路信号（与 hipy 同构）。api 只认
      // endsWith——CMS 采集接口普遍是 api.php/provide/vod 路径段，
      // contains 会把海量普通 t4 源误判进来
      return key.startsWith('hipy_php') ||
          key.startsWith('php_') ||
          api.endsWith('.php') ||
          name.contains('(php)');
    case 'web':
      // Web 源家族（Web 源设计 §3.4）：sourceType 判定为准，key 前缀兜底
      // 本地扫描源（local_web_*）；api 形态双保险（手动源 key 是 manual_*）
      return s.isWeb ||
          key.startsWith('local_web') ||
          key.startsWith('web_') ||
          name.contains('(web)');
    case 'jar':
      // jar 爬虫源家族（J3 解析放行后 api 即 csp_XXX 类名）：sourceType
      // 判定为准，api 的 csp_ 前缀与名称 (JAR) 标记双保险
      return s.isJar || api.startsWith('csp_') || name.contains('(jar)');
  }
  return false;
}
