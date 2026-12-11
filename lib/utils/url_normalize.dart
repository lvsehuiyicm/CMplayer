/// 源 api/地址归一化（2026-09-19 todo4#15）：部分在线源在配置里把 api 写成
/// 相对路径（./xxx.php、../api、裸路径），需以配置文件 URL 为基座转绝对。
///
/// 规则：
/// - 空串原样返回；http(s):// 开头视为已是绝对地址原样返回；
/// - 基座支持 http(s):// 与 file://（本地 file:// 配置的相对源，FILE-PROXY
///   §C1）——`Uri.resolve` 对两类基座同构（RFC 3986）；
/// - 其余按 RFC 3986 relative resolution；基座从 [base] 起、解析失败逐个跳过；
/// - 无可用基座时原样返回（交由下游按原行为报错）。
String normalizeRelativeUrl(String url, [List<String> bases = const []]) {
  final raw = url.trim();
  if (raw.isEmpty ||
      raw.startsWith('http://') ||
      raw.startsWith('https://')) {
    return raw;
  }
  for (final b in bases) {
    final baseStr = b.trim();
    final isBase = baseStr.startsWith('http://') ||
        baseStr.startsWith('https://') ||
        baseStr.startsWith('file://');
    if (!isBase) {
      continue;
    }
    try {
      return Uri.parse(stripUrlUserInfo(baseStr)).resolve(raw).toString();
    } catch (_) {
      continue;
    }
  }
  return raw;
}

/// 剥掉基座地址的 userinfo 再解析（3.0.2，trace_13 定罪）：坚果云
/// 账号是邮箱、userinfo 里带裸 '@'（https://a@b.com:pass@host/…），
/// Uri.parse 按第一个 '@' 切 authority、端口段解析失败抛错，相对
/// 源地址（./js/豆瓣.js、./jar/spider.jar）归一被跳过原样返回，
/// 下游下载全失败、整接口源全空。按 authority 里最后一个 '@'
/// 剥掉 userinfo 后解析；拼出的干净地址由 ConfigAuthStore 按
/// host 记账补 Basic 头（basic_auth_url.dart），验证不丢。
/// 无 userinfo 的基座原样返回，既有解析路径不变。
String stripUrlUserInfo(String base) {
  final schemeEnd = base.indexOf('://');
  if (schemeEnd < 0) return base;
  final authStart = schemeEnd + 3;
  var authEnd = base.length;
  for (final sep in ['/', '?', '#']) {
    final i = base.indexOf(sep, authStart);
    if (i >= 0 && i < authEnd) authEnd = i;
  }
  final at = base.lastIndexOf('@', authEnd - 1);
  if (at < authStart) return base;
  return '${base.substring(0, authStart)}${base.substring(at + 1)}';
}
