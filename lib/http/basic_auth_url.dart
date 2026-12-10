import 'dart:convert' show base64Encode, utf8;

/// 配置认证记账（微光 ConfigAuth 同机制、CMplayer 自研实现）：
/// 配置地址带账号密码时，只有拉配置这一步看得到 userinfo；配置里
/// 补全出来的源地址（spider.jar / sites[].api / ext）可能是干净
/// 地址，下载时没有验证头 → 401 → 站点全空。记下「哪个 host 用
/// 哪套认证」，同 host 的请求自动补头。只记内存、不落盘。
abstract final class ConfigAuthStore {
  static String? _host;
  static String? _header;

  /// 记账变化监听（py/jar 插件管理器注册，重推给 Python 与 catvod）。
  static final List<void Function()> _listeners = [];

  static void addListener(void Function() fn) {
    if (!_listeners.contains(fn)) _listeners.add(fn);
  }

  static String get host => _host ?? '';
  static String get header => _header ?? '';

  /// 从带 userinfo 的地址记下认证；无账号的地址不覆盖已有记录
  /// （live 与 vod 常共用同一地址）。
  static void rememberFromUrl(String url) {
    final auth = _extract(url);
    if (auth == null) return;
    if (_host == auth.host && _header == auth.header) return;
    _host = auth.host;
    _header = auth.header;
    for (final fn in _listeners) {
      fn();
    }
  }

  static String? headerFor(String url) {
    final h = _host;
    final v = _header;
    if (h == null || v == null) return null;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return null;
    return uri.host.toLowerCase() == h ? v : null;
  }

  static ({String host, String header})? _extract(String url) {
    final r = _split(url);
    if (r == null) return null;
    final uri = Uri.tryParse(r.url);
    if (uri == null || uri.host.isEmpty) return null;
    return (host: uri.host.toLowerCase(), header: r.header);
  }
}

/// URL 嵌账号密码（坚果云 WebDAV 直链接口形态）→ 摘 userinfo 改
/// Authorization: Basic 头；URL 本身没带账号但 host 与配置记账
/// 一致时，补记账的头。dart:io HttpClient 不会把 userinfo 变
/// Authorization，裸请求被 401 打回（2026-12-10 trace_181 定罪：
/// 配置能开、py/js 源文件全灭）。OK影视/微光的 OkHttp 网络层自动
/// 带，本函数是同一行为的 Dart 实现；账号是邮箱含裸 '@' 时按最
/// 后一个 '@' 手工拆（Uri 解析不出 host）。
///
/// 所有「拿用户给的/配置里的 URL 去请求」的路径都应先过一遍本函数。
({String url, Map<String, String>? headers}) withBasicAuthUrl(String url) {
  final split = _split(url);
  if (split != null) {
    ConfigAuthStore.rememberFromUrl(url);
    return (url: split.url, headers: {'authorization': split.header});
  }
  final remembered = ConfigAuthStore.headerFor(url);
  if (remembered != null) {
    return (url: url, headers: {'authorization': remembered});
  }
  return (url: url, headers: null);
}

({String url, String header})? _split(String url) {
  final uri = Uri.tryParse(url);
  if (uri != null && uri.userInfo.isNotEmpty && uri.host.isNotEmpty) {
    return _fromUserInfo(uri.userInfo, uri.replace(userInfo: ''));
  }
  final schemeEnd = url.indexOf('://');
  if (schemeEnd < 0) return null;
  final authStart = schemeEnd + 3;
  var authEnd = url.length;
  for (final sep in ['/', '?', '#']) {
    final i = url.indexOf(sep, authStart);
    if (i >= 0 && i < authEnd) authEnd = i;
  }
  final at = url.lastIndexOf('@', authEnd - 1);
  if (at < authStart) return null;
  final cleanUri =
      Uri.tryParse('${url.substring(0, authStart)}${url.substring(at + 1)}');
  if (cleanUri == null || cleanUri.host.isEmpty) return null;
  return _fromUserInfo(url.substring(authStart, at), cleanUri);
}

({String url, String header}) _fromUserInfo(
  String userInfo,
  Uri cleanUri,
) {
  final colon = userInfo.indexOf(':');
  String decode(String s) {
    try {
      return Uri.decodeComponent(s);
    } catch (_) {
      return s;
    }
  }

  final user = decode(colon < 0 ? userInfo : userInfo.substring(0, colon));
  final pass = colon < 0 ? '' : decode(userInfo.substring(colon + 1));
  return (
    url: cleanUri.toString(),
    header: 'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
  );
}
