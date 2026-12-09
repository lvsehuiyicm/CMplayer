/// 响应体解码方式。对齐原版 `Req.buffer`：
/// 0=文本，1=字节数组，2=base64 字符串。
enum HttpBufferMode {
  text(0),
  bytes(1),
  base64(2);

  const HttpBufferMode(this.code);
  final int code;

  static HttpBufferMode from(int? v) => switch (v) {
        1 => HttpBufferMode.bytes,
        2 => HttpBufferMode.base64,
        _ => HttpBufferMode.text,
      };
}

/// POST 数据编码方式，对齐原版 `Req.postType`。
enum HttpPostType { json, form, formData }

/// 同步 HTTP 请求。字段对齐原版 `Req.java`。
class SyncHttpRequest {
  const SyncHttpRequest({
    required this.url,
    this.method = 'get',
    this.headers = const {},
    this.data,
    this.body,
    this.postType = HttpPostType.json,
    this.buffer = HttpBufferMode.text,
    this.timeoutMs = 10000,
    this.connectTimeoutMs = 5000,
    this.followRedirects = true,
    this.charset,
    this.tag,
  });

  final String url;

  /// get / post / header。原版用 `header` 表示 HEAD 请求。
  final String method;

  final Map<String, String> headers;

  /// POST 数据，按 [postType] 编码。
  final Object? data;

  /// 原始请求体，与 [data] 二选一。
  final String? body;

  final HttpPostType postType;
  final HttpBufferMode buffer;
  final int timeoutMs;

  /// TCP 连接建立超时；总超时见 [timeoutMs]。
  final int connectTimeoutMs;
  final bool followRedirects;

  /// 强制指定字符集；不指定时按原版规则从 Content-Type 推断，默认 UTF-8。
  final String? charset;
  /// 请求标签，对应原版 `Req.tag`（如 JS 侧 `Connect.cancelByTag('js_okhttp_tag')`
  /// 的取消目标）。同一 tag 的请求可被 [SyncHttpClient.cancelByTag] 取消。
  final Object? tag;

  bool get isPost => method.toLowerCase() == 'post';

  bool get isHead => method.toLowerCase() == 'header';
}

/// 同步 HTTP 响应。对齐原版 `Connect.success()` 构造的对象结构。
class SyncHttpResponse {
  const SyncHttpResponse({
    required this.content,
    this.status = 200,
    this.headers = const {},
  });
  /// 按 [SyncHttpRequest.buffer] 编码后的内容。
  /// bytes 模式下这里是 `List<int>`，其余模式是 String。
  final Object content;
  /// HTTP 状态码；网络失败时为 0（对应 Java `Connect.error` 后
  /// 上层以字符串空值判错的场景，这里保持数值便于判断）。
  final int status;
  final Map<String, List<String>> headers;

  String get contentAsString =>
      content is String ? content as String : content.toString();
}

/// 诊断日志用 URL：只留 scheme://host[:port]/path，去 query/fragment，
/// 防 token/口令进日志。解析失败时原样返回。
String syncHttpLogUrl(String url) {
  final q = url.indexOf('?');
  final h = url.indexOf('#');
  var end = url.length;
  if (q >= 0) end = q;
  if (h >= 0 && h < end) end = h;
  return url.substring(0, end);
}

/// 诊断日志用响应体字节数（近似值）：bytes 模式取 List 长度；base64 模式
/// 按编码长度折算；text 模式取字符数。
int syncHttpResponseBytes(SyncHttpResponse res, HttpBufferMode buffer) {
  final c = res.content;
  if (c is List) return c.length;
  if (c is String) {
    if (buffer == HttpBufferMode.base64) return c.length * 3 ~/ 4;
    return c.length;
  }
  return 0;
}

/// 同步 HTTP 客户端。
///
/// **这是整个项目的架构级决策点。** JS 爬虫大量使用同步请求：
/// ```js
/// let html = req(url).content;   // net.js: async:false → 同步返回
/// ```
/// 而 Dart 只有异步的 `HttpClient`，HTTPS 又必须走 native 的 TLS。
/// 当前实现（DartSyncHttpClient）走共享内存握手路线：
/// - 主 isolate（FFI 调用栈内）把请求写入共享内存并 `sleep` 忙等；
/// - 辅助 isolate 内用 dart:io `HttpClient` 异步请求，响应写回共享内存。
/// 另一条可行路线是 flutter_qjs_next：在 worker isolate 里阻塞等待
/// native 结果。
///
/// 无论哪条路线，调用方（JS 引擎）都必须跑在独立 isolate 上，
/// 否则同步阻塞会卡死 UI——原版也是 `newSingleThreadExecutor()`。
abstract class SyncHttpClient {
  /// 同步执行请求。失败时返回空内容的响应，不抛异常（对齐原版 `Connect.error`）。
  SyncHttpResponse execute(SyncHttpRequest request);

  /// 取消打了同一 tag 的请求，对应原版 `Connect.cancelByTag("js_okhttp_tag")`。
  void cancelByTag(Object tag);
}
