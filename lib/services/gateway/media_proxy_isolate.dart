import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

/// mediaProxy 独立转发 isolate（docs/infra/PERF-AUDIT-2026-09-23.md B2-1 一期）。
///
/// 根修「本地代理播放时 MB/s 级 chunk 事件与 UI 帧竞争主 isolate」：转发层
/// 在独立 isolate 自建 HttpServer（127.0.0.1 动态端口），主网关 /mediaProxy
/// 一律 302 到本层——播放器直连转发，主 isolate 彻底退出数据面（proxy 路由
/// 与三引擎调用仍留主 isolate，二期再议）。
///
/// query 协议与主网关同构（url/headers/thread），转发逻辑 = 原
/// LocalGateway._handleMediaProxy/_mediaProxyThreaded 原样搬迁（对齐
/// drpy-node mediaProxy 基本盘：Range 透传/206/白名单头 + G6 多线程分段），
/// isolate 内自持共享 HttpClient 连接池（PERF B0-2 语义）。
abstract final class MediaProxyIsolate {
  static Isolate? _isolate;
  static int? _port;
  static Future<int>? _spawning;
  static int _epoch = 0; // shutdown 自增：spawn 在途时防「关停后复活」孤儿

  /// 转发层端口（懒 spawn：首个 mediaProxy 请求才起 isolate）
  static Future<int> ensure() async {
    final p = _port;
    if (p != null) return p;
    return _spawning ??= _spawn();
  }

  static Future<int> _spawn() async {
    final myEpoch = _epoch;
    final ready = ReceivePort();
    final exited = ReceivePort();
    final iso = await Isolate.spawn(
      _mediaProxyEntry,
      ready.sendPort,
      onExit: exited.sendPort,
      errorsAreFatal: false,
      debugName: 'mediaProxy',
    );
    // bind 失败被 isolate 吞掉时 ready 永无消息：5s 超时兜底（否则
    // _spawning 永久滞留 → 后续全部 /mediaProxy 请求挂死且无 502）
    final port = await ready.first
        .timeout(const Duration(seconds: 5))
        .onError((e, _) => throw StateError('mediaProxy isolate 启动超时'))
        as int;
    if (myEpoch != _epoch) {
      // spawn 期间发生 shutdown：立即杀掉这个「关停后出生」的孤儿
      iso.kill(priority: Isolate.immediate);
      ready.close();
      exited.close();
      throw StateError('mediaProxy isolate 已关停');
    }
    _isolate = iso;
    // 崩溃/退出自愈：清引用，下次 ensure 重新 spawn（不关 ready——
    // 关了会让在途 await 挂死，超时兜底已覆盖）
    exited.listen((_) {
      if (myEpoch == _epoch) {
        _isolate = null;
        _port = null;
        _spawning = null;
      }
      exited.close();
    });
    _port = port;
    _spawning = null;
    return port;
  }

  static void shutdown() {
    _epoch++;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _port = null;
    _spawning = null;
  }
}

/// 转发 isolate 入口：bind 回环动态端口 → 回传端口 → 逐请求转发
void _mediaProxyEntry(SendPort mainPort) {
  unawaited(() async {
    // 绑 0.0.0.0（非回环）：主网关语义含 LAN 设备消费（__mediaProxy 按
    // 请求 Host 拼基址），转发层必须同样 LAN 可达
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    mainPort.send(server.port);
  // 连接池（PERF B0-2 语义搬迁）：HLS/分段每段复用，闲置 60s 回收
  final client = HttpClient()..idleTimeout = const Duration(seconds: 60);
    server.listen((req) {
      unawaited(() async {
        try {
          await _proxy(req, client);
        } catch (e) {
          _text(req, 502, 'mediaProxy failed: $e');
        }
      }());
    }, onError: (Object e) {
      // server 级错误：进程内日志面在主 isolate，这里静默（请求级已兜 502）
    });
  }());
}

Future<void> _proxy(HttpRequest req, HttpClient client) async {
  final q = req.uri.queryParameters;
  // 上游 URL 嵌账号密码（WebDAV 直链播放）→ 拆 Basic 头，裸请求
  // 会被 401 打回（withBasicAuthUrl 同口径，本 isolate 不能 import
  // app 层故内联小实现，见文件尾 _withBasicAuth）。
  final auth = _withBasicAuth(q['url'] ?? '');
  final url = auth.url;
  if (url.isEmpty) return _text(req, 400, 'missing url');
  Map<String, String> upstreamHeaders = {};
  final rawHeaders = q['headers'];
  if (rawHeaders != null && rawHeaders.isNotEmpty) {
    try {
      final decoded = jsonDecode(rawHeaders);
      if (decoded is Map) {
        upstreamHeaders =
            decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
      }
    } catch (_) {}
  }
  // 客户端 Range 透传（回归修复：原主网关实现有，迁移时丢失——缺它
  // seek/续播退化为整段重拉，严格播放器对「请求 206 收 200」直接报错）
  final range = req.headers.value(HttpHeaders.rangeHeader);
  if (range != null) upstreamHeaders['Range'] = range;
  auth.headers?.forEach((k, v) => upstreamHeaders[k] = v);
  // UA 兜底 + 键归一（回归修复，原主网关 putIfAbsent 语义）：headers JSON
  // 里可能是大写 'User-Agent'（大小写敏感 Map），threaded 的非空断言靠
  // 小写键——统一剥大写键注入小写，缺省给移动 UA（Dart 默认 UA 会被
  // 不少 CDN 403）
  final ua = _firstHeader(upstreamHeaders, 'user-agent') ??
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like '
          'Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
  upstreamHeaders
    ..removeWhere((k, _) => k.toLowerCase() == 'user-agent')
    ..['user-agent'] = ua;
  final thread = int.tryParse(q['thread'] ?? '') ?? 1;
  if (thread > 1) {
    final ok = await _threaded(req, url, upstreamHeaders, thread, client);
    if (ok) return;
    // 探测/分段失败（不支持 Range 等）→ 落回单线程 pipe
  }

  try {
    final rq = await client
        .openUrl('get', Uri.parse(url))
        .timeout(const Duration(seconds: 30));
    upstreamHeaders.forEach((k, v) => rq.headers.set(k, v));
    final resp = await rq.close();
    final res = req.response..statusCode = resp.statusCode;
    for (final k in const [
      HttpHeaders.contentTypeHeader,
      HttpHeaders.contentLengthHeader,
      HttpHeaders.contentRangeHeader,
      HttpHeaders.acceptRangesHeader,
    ]) {
      final v = resp.headers.value(k);
      if (v != null) res.headers.set(k, v);
    }
    res.headers.set(
        HttpHeaders.acceptRangesHeader,
        resp.headers.value(HttpHeaders.acceptRangesHeader) ?? 'bytes');
    await resp.pipe(res);
  } catch (e) {
    _text(req, 502, 'mediaProxy failed: $e');
  }
}

/// G6：多线程分段拉取（对齐 drpy-node chunk.js 语义；原样搬迁自主网关）
Future<bool> _threaded(
  HttpRequest req,
  String url,
  Map<String, String> upstreamHeaders,
  int thread,
  HttpClient client,
) async {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme) return false;
  try {
    // 1) 0-0 探测总长
    final probe = await client.openUrl('get', uri).timeout(const Duration(seconds: 15));
    probe.headers.set(HttpHeaders.userAgentHeader, upstreamHeaders['user-agent']!);
    final authz = upstreamHeaders['authorization'];
    if (authz != null) probe.headers.set('authorization', authz);
    probe.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
    final probeResp = await probe.close();
    final probeRange = probeResp.headers.value(HttpHeaders.contentRangeHeader);
    await probeResp.listen(null).cancel();
    if (probeResp.statusCode != 206 || probeRange == null) {
      return false;
    }
    final total = int.tryParse(probeRange.split('/').last);
    if (total == null || total <= 0) return false;

    // 2) 计算本次范围（客户端 Range 起点/终点，缺省整个文件）
    final range = req.headers.value('range');
    var start = 0;
    var end = total - 1;
    if (range != null) {
      final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
      if (m != null) {
        if (m.group(1)!.isNotEmpty) start = int.parse(m.group(1)!);
        if (m.group(2)!.isNotEmpty) end = int.parse(m.group(2)!);
      }
    }
    if (end < start) return false;
    final length = end - start + 1;
    final segSize = length ~/ thread;
    if (segSize < 1) return false;

    // 3) 并发发起全部段请求（响应头到达即挂起 body），按序消费
    final responses = <HttpClientResponse>[];
    try {
      for (var i = 0; i < thread; i++) {
        final segStart = start + i * segSize;
        final segEnd = i == thread - 1 ? end : segStart + segSize - 1;
        final rq = await client
            .openUrl('get', uri)
            .timeout(const Duration(seconds: 15));
        upstreamHeaders.forEach((k, v) => rq.headers.set(k, v));
        rq.headers.set(HttpHeaders.rangeHeader, 'bytes=$segStart-$segEnd');
        responses.add(await rq.close());
      }
      final res = req.response
        ..statusCode = 206
        ..headers.set(HttpHeaders.contentTypeHeader,
            responses.first.headers.value(HttpHeaders.contentTypeHeader) ??
                'application/octet-stream')
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total')
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..contentLength = length;
      for (final resp in responses) {
        await for (final chunk in resp) {
          res.add(chunk);
        }
      }
      await res.flush();
      await res.close();
      return true;
    } catch (e) {
      // 中途失败：断开已挂起的段连接，交给外层回退单线程
      for (final r in responses) {
        r.detachSocket().then((s) => s.destroy()).catchError((_) {});
      }
      return false;
    }
  } catch (_) {
    return false;
  }
}

void _text(HttpRequest req, int status, String body) {
  req.response
    ..statusCode = status
    ..headers.contentType = ContentType.text
    ..write(body);
  unawaited(req.response.close());
}

/// 大小写不敏感取首个命中的头（Map 键精确匹配，JS 侧惯用大写驼峰）
String? _firstHeader(Map<String, String> headers, String lowerName) {
  for (final e in headers.entries) {
    if (e.key.toLowerCase() == lowerName) return e.value;
  }
  return null;
}

/// URL 嵌账号密码 → 摘 userinfo 改 Authorization: Basic 头
/// （与 lib/http/basic_auth_url.dart 同口径；本文件跑在独立
/// isolate 入口、不 import app 层，故内联复制）。
({String url, Map<String, String>? headers}) _withBasicAuth(String url) {
  final uri = Uri.tryParse(url);
  if (uri != null && uri.userInfo.isNotEmpty && uri.host.isNotEmpty) {
    return _fromUserInfo(uri.userInfo, uri.replace(userInfo: ''));
  }
  final schemeEnd = url.indexOf('://');
  if (schemeEnd < 0) return (url: url, headers: null);
  final authStart = schemeEnd + 3;
  var authEnd = url.length;
  for (final sep in ['/', '?', '#']) {
    final i = url.indexOf(sep, authStart);
    if (i >= 0 && i < authEnd) authEnd = i;
  }
  final at = url.lastIndexOf('@', authEnd - 1);
  if (at < authStart) return (url: url, headers: null);
  final cleanUri =
      Uri.tryParse('${url.substring(0, authStart)}${url.substring(at + 1)}');
  if (cleanUri == null || cleanUri.host.isEmpty) {
    return (url: url, headers: null);
  }
  return _fromUserInfo(url.substring(authStart, at), cleanUri);
}

({String url, Map<String, String>? headers}) _fromUserInfo(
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
    headers: {
      'authorization': 'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
    },
  );
}
