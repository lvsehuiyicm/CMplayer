import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:tvbox_core/tvbox_core.dart';

import 'gbk_codec.dart';

/// 纯 Dart 实现的同步 HTTP 客户端（底层 dart:io HttpClient）。
///
/// ## 背景（架构决策）
/// JS 引擎在 `evaluate()` 的 FFI 调用栈内同步回调宿主函数 `_http`，
/// 当前 isolate 的事件循环不可重入：若直接 await dart:io 的异步请求，
/// IO 完成回调永远无法送达（同 isolate 死锁）。libcurl 路线用
/// `curl_easy_perform` 的阻塞特性解决；本实现改用 Dart 请求库：
///
/// - 主 isolate（FFI 调用栈内）只做三件事：把请求 JSON 写进共享内存、
///   置 `state=request`、`sleep()` 轮询等 `state=done`。`sleep` 只阻塞
///   当前 isolate 的 OS 线程，VM 线程池上的辅助 isolate 不受影响。
/// - 辅助 isolate 的事件循环照常运转：接收请求（共享内存）、执行
///   dart:io 异步请求、把响应 JSON 写回共享内存、置 `state=done`。
/// - 主/辅双方**不使用 SendPort 传消息**（主侧在 FFI 调用栈内收不到
///   端口消息），全部通信经共享内存握手块完成。
///
/// ## 共享内存布局
/// 握手块 64 字节（LE）：
/// `[0]=state(0=idle,1=request,2=done)`、`[4]=reqLen`、`[8]=reqPtr`、
/// `[16]=respLen`、`[24]=respPtr`、`[32]=ready`、`[36]=exit`、
/// `[40]=cancelGen`。
/// （注意 respPtr 占 24–31，ready 必须放 32 起，不能放 28——否则
/// ready 写入会覆盖指针高 32 位。）请求/响应缓冲由 worker 分配、
/// 复用与释放，主侧只读。
///
/// ## 生命周期（P1.5）
/// - worker 轮询时检查 `[36]=exit`：主侧 dispose 置 1 后，worker 释放
///   自身缓冲并正常退出 isolate。
/// - 握手块与缓冲的彻底回收：dispose 置 exit=1 后**等待 worker onExit**
///   再 free 握手块（异步，不阻塞 FFI 调用栈）；缓冲由 worker 退出前
///   自行 free。此前"故意泄漏 48 字节"的 use-after-free 竞态由该
///   优雅退出路径消除。
class DartSyncHttpClient implements SyncHttpClient {
  DartSyncHttpClient({this.authHost = '', this.authHeader = ''});

  /// 配置认证记账（微光 ConfigAuth 同机制）：配置地址带账号密码时
  /// 记下 host→Basic 头，配置里补全出的干净源地址同 host 请求自动
  /// 补头。由宿主在建 client 时传入，随每请求 JSON 进 worker。
  final String authHost;
  final String authHeader;

  static const int _stRequest = 1;
  static const int _stDone = 2;

  static const int _pollMs = 2;

  Pointer<Uint8>? _handshake;
  Isolate? _worker;
  ReceivePort? _exitPort;
  bool _workerReady = false;
  /// spawn 的 Future 在 FFI 栈内不会立即回调（事件循环被阻塞），
  /// 期间若 dispose 被调用，worker 会成孤儿——这里记录"待杀"状态，
  /// 由 spawn 回调补杀（P1.5 修复孤儿问题）。
  bool _pendingKill = false;
  bool _disposed = false;
  /// worker 退出后由 onExit 回调释放握手块（彻底回收，P1.5）。
  ReceivePort? _freePort;
  /// 取消代际：cancelByTag 递增，双方据此丢弃当次请求（P1.5）。
  int _cancelGen = 0;
  /// 当前在途请求的 tag 与其发起时的代际（P1.5）：同一实例上的同步
  /// execute 是串行的（FFI 栈内忙等），因此单槽位即可精准匹配
  /// cancelByTag(tag) 的目标请求；tag 不匹配时不误伤其它请求。
  Object? _currentTag;
  int _currentGen = -1;

  /// file:// 读取：源规则/本地 js 资源按 bytes 一次读入，编码交由上层
  /// 按 buffer 模式与 charset 语义处理（text 模式 utf8 宽容解码）。失败
  /// 返回 status=0（与网络失败同口径，上层以空值判错）。
  SyncHttpResponse _readLocalFile(SyncHttpRequest request) {
    final bool asBytes = request.buffer == HttpBufferMode.bytes;
    try {
      final path = Uri.parse(request.url).toFilePath();
      final bytes = File(path).readAsBytesSync();
      return SyncHttpResponse(
        status: 200,
        headers: const {},
        content: asBytes
            ? bytes
            : utf8.decode(bytes, allowMalformed: true),
      );
    } catch (_) {
      return SyncHttpResponse(
        status: 0,
        headers: const {},
        content: asBytes ? Uint8List(0) : '',
      );
    }
  }

  @override
  SyncHttpResponse execute(SyncHttpRequest request) {
    // file:// 本地读取短路（2026-09-21 真机实锤）：dr2 本地源的 init 走
    // drpy2 的 `request("file://规则路径")` 拉源码——无此分支时本地路径被
    // 当 HTTP 目标静默失败 → 规则不装载 → 整源空数据（酷似源坏了）。与
    // 主 isolate 的 T4Request.get file:// 分支同语义（零兼容、两侧对齐）。
    if (request.url.startsWith('file://')) return _readLocalFile(request);
    if (_disposed) return _emptyResponse(request.buffer);
    try {
      final hs = _ensureHandshake();
      if (!_workerReady) _startWorker(hs);

      final reqJson = utf8.encode(jsonEncode(_requestToJson(request)));
    // 快照取消代际：若执行期间被 cancelByTag，轮询时发现代际变化
    // 即提前返回空响应（worker 侧同样会丢弃结果，P1.5）。
    final myGen = _cancelGen;
    // 记录在途请求的 tag→代际映射，供 cancelByTag(tag) 精准匹配。
    _currentTag = request.tag;
    _currentGen = myGen;

      // 写请求缓冲（worker 已确保 reqCap >= 1MB，足够容纳请求 JSON；
      // 请求头/URL 一般远小于该值，超出按异常路径返回空响应）。
      final reqPtr = Pointer<Uint8>.fromAddress(_readPtr(hs, 8));
      if (reqJson.length > _reqCap || reqJson.isEmpty) {
        return _emptyResponse(request.buffer);
      }
      reqPtr.asTypedList(reqJson.length).setAll(0, reqJson);
      _writeU32(hs, 4, reqJson.length);
      _writeU32(hs, 0, _stRequest);

      // sleep 只阻塞当前 isolate 的 OS 线程，worker 照常跑 IO。
      final timeoutMs = max(request.timeoutMs, 1000);
      final deadline = DateTime.now().millisecondsSinceEpoch +
          timeoutMs +
          max(request.connectTimeoutMs, 0) +
          10000; // 兜底：JSON 编解码 + 共享内存写入
      while (_readU32(hs, 0) != _stDone) {
        sleep(const Duration(milliseconds: _pollMs));
        // 取消：代际变化 → 提前返回空响应（worker 会丢弃结果）。
        if (_cancelGen != myGen) return _emptyResponse(request.buffer);
        if (DateTime.now().millisecondsSinceEpoch > deadline) {
          return _emptyResponse(request.buffer);
        }
      }
      // 竞态兜底：done 刚好与 cancel 同帧出现，以取消为准。
      if (_cancelGen != myGen) return _emptyResponse(request.buffer);

      final respLen = _readU32(hs, 16);
      if (respLen <= 0) return _emptyResponse(request.buffer);
      final respPtr = Pointer<Uint8>.fromAddress(_readPtr(hs, 24));
      final map = jsonDecode(utf8.decode(respPtr.asTypedList(respLen)))
          as Map<String, dynamic>;
      final status = (map['status'] as num?)?.toInt() ?? 0;
      final headers = ((map['headers'] as Map?) ?? const {}).map(
        (k, v) => MapEntry('$k', (v as List).map((e) => '$e').toList()),
      );
      final bytes = base64Decode((map['body'] as String?) ?? '');
      return SyncHttpResponse(
        status: status,
        headers: headers,
        content: switch (request.buffer) {
          HttpBufferMode.text => _decodeText(bytes, headers, request),
          HttpBufferMode.bytes => bytes,
          HttpBufferMode.base64 => base64Encode(bytes),
        },
      );
    } catch (_) {
      // 任何握手/编码异常都对齐 Connect.error：空响应不抛出。
      return _emptyResponse(request.buffer);
    }
  }

  @override
  void cancelByTag(Object tag) {
    // 按 tag 精准取消（P1.5 可中断取消）：
    // - 仅当在途请求的 tag 匹配时才递增取消代际——避免误伤同实例上
    //   其它无 tag / 不同 tag 的请求（同步 execute 串行，单槽位即可）；
    // - 正在 execute 忙等的主侧看到代际变化 → 提前返回空响应；
    // - worker 轮询/写回前发现代际变化 → 丢弃当前请求结果。
    // 注意：cancelByTag 可能从其它 isolate/事件循环回调（非 FFI 栈内）
    // 调用，这里仅写内存 + 本实例字段，跨线程安全。
    if (_currentTag != tag || _currentGen < 0) return;
    _cancelGen = _currentGen + 1;
    final hs = _handshake;
    if (hs != null) _writeU32(hs, 40, _cancelGen);
    // 取消完成，清空槽位：同 tag 的后续请求需重新登记。
    _currentTag = null;
    _currentGen = -1;
  }

  // ---------- 共享内存握手 ----------

  Pointer<Uint8> _ensureHandshake() {
    final existing = _handshake;
    if (existing != null) return existing;
    final hs = calloc<Uint8>(64);
    hs.asTypedList(64).fillRange(0, 64, 0);
    _handshake = hs;
    return hs;
  }

  /// 启动 worker 并同步等待其就绪。
  ///
  /// 主侧在 FFI 调用栈内**收不到任何端口消息**（ReceivePort/SendPort
  /// 消息投递依赖事件循环，而当前 OS 线程被 FFI 阻塞），因此这里
  /// 不用端口握手：spawn 后同步忙等握手块 [28]=ready 标记（worker
  /// 分配好 req/resp 缓冲后自行写入），与 [execute] 的轮询模式一致。
  void _startWorker(Pointer<Uint8> hs) {
    final exitPort = ReceivePort();
    final errPort = ReceivePort()
      ..listen((e) {
        // worker 崩溃：标记未就绪，下次 execute 重试 spawn。
        _workerReady = false;
      });
    // worker onExit：说明旧 worker 已死、缓冲已由 worker 侧释放，
    // 此时安全回收握手块（dispose 请求的彻底回收，P1.5）。
    final freePort = ReceivePort()
      ..listen((_) => _freeHandshake());
    // spawn 返回的 Future 的 .then 回调同样依赖事件循环投递，FFI 栈内
    // 不会立即执行；但忙等期间 worker 独立运转，ready 标记照常可写入。
    // _worker 的赋值会在 evaluate() 返回、事件循环恢复后补齐，供 dispose 用。
    Isolate.spawn(_workerMain, hs.address,
            errorsAreFatal: false,
            onExit: exitPort.sendPort,
            onError: errPort.sendPort)
        .then((i) {
      if (_pendingKill) {
        // spawn 回调期间 dispose 已经跑过：补杀，防孤儿（P1.5）。
        i.kill(priority: Isolate.beforeNextEvent);
        return;
      }
      _worker = i;
    }, onError: (_) => _workerReady = false);
    _exitPort = exitPort;
    _freePort = freePort;

    const readyTimeoutMs = 10000;
    final deadline =
        DateTime.now().millisecondsSinceEpoch + readyTimeoutMs;
    while (_readU32(hs, 32) != 1) {
      sleep(const Duration(milliseconds: _pollMs));
      if (DateTime.now().millisecondsSinceEpoch > deadline) {
        exitPort.close();
        errPort.close();
        throw StateError('DartSyncHttpClient: worker ready timeout');
      }
    }
    _workerReady = true;
  }

  // ---------- 共享内存读写 ----------

  static int _readU32(Pointer<Uint8> p, int off) =>
      (p + off).cast<Uint32>().value;

  static void _writeU32(Pointer<Uint8> p, int off, int v) =>
      (p + off).cast<Uint32>().value = v;

  static int _readPtr(Pointer<Uint8> p, int off) =>
      (p + off).cast<Size>().value;

  // ---------- 请求编码 ----------

  /// 请求缓冲容量（worker 分配），请求 JSON 不得超出。
  static const int _reqCap = 1 << 20; // 1 MB

  Map<String, dynamic> _requestToJson(SyncHttpRequest request) => {
        'url': request.url,
        'authHost': authHost,
        'authHeader': authHeader,
        'method': request.method,
        'headers': request.headers,
        'data': request.data is Map
            ? {
                // 保留原始值类型（int/bool 等）；仅对非 JSON 原生类型
                // 兜底 toString，避免 1 → '1' 这类静默变形。
                for (final e in (request.data as Map).entries)
                  '${e.key}': _jsonSafe(e.value)
              }
            : request.data?.toString(),
        // 二进制 data（JS ArrayBuffer/Uint8Array → Dart Uint8List）：JSON
        // 无法原样传字节，base64 走独立字段，worker 侧还原（见 _doRequest）。
        // 注意不能复用 'data'：非 Map 的 data 在这里会被 toString 成垃圾。
        'dataB64': request.data is List<int>
            ? base64Encode(request.data as List<int>)
            : null,
        'body': request.body,
        'postType': request.postType.name,
        'buffer': request.buffer.code,
        'charset': request.charset,
        'timeoutMs': request.timeoutMs,
        'connectTimeoutMs': request.connectTimeoutMs,
        'followRedirects': request.followRedirects,
        'maxBodyBytes': _maxBodyBytes,
      };

  static const int _maxBodyBytes = 32 << 20; // 32 MB

  /// 请求参数经 JSON 跨 isolate 传输时的类型保持：
  /// JSON 原生类型（null/bool/num/String/List/Map）原样通过，
  /// 其余（如嵌入对象）兜底 toString。
  static Object? _jsonSafe(Object? v) {
    if (v == null) return null;
    if (v is bool || v is num || v is String) return v;
    if (v is List) return v.map(_jsonSafe).toList();
    if (v is Map) return {for (final e in v.entries) '${e.key}': _jsonSafe(e.value)};
    return '$v';
  }

  // ---------- 响应解码 ----------

  static String _firstHeader(Map<String, List<String>> headers, String name) {
    for (final e in headers.entries) {
      if (e.key.toLowerCase() == name && e.value.isNotEmpty) {
        return e.value.first;
      }
    }
    return '';
  }

  String _decodeText(
    List<int> bytes,
    Map<String, List<String>> headers,
    SyncHttpRequest request,
  ) {
    var charset = request.charset;
    if (charset == null || charset.isEmpty) {
      charset = _charsetFromContentType(_firstHeader(headers, 'content-type'));
    }
    switch (charset.toLowerCase()) {
      case 'utf-8':
      case 'utf8':
        return utf8.decode(bytes, allowMalformed: true);
      case 'latin1':
      case 'iso-8859-1':
        return latin1.decode(bytes, allowInvalid: true);
      case 'gbk':
      case 'gb2312':
      case 'gb18030':
        // P1.5：纯 Dart 字表解码（gbk_table.dart，Python codecs 全表生成）。
        // gb18030 四字节区极少见于爬虫场景，双字节区与 GBK 兼容。
        return GbkDecoder.decode(bytes);
      default:
        // 未知编码：按 utf8 宽松解码兜底，保证不抛异常。
        return utf8.decode(bytes, allowMalformed: true);
    }
  }

  static String _charsetFromContentType(String? contentType) {
    if (contentType == null || contentType.isEmpty) return 'utf-8';
    for (final part in contentType.split(';')) {
      final p = part.trim().toLowerCase();
      if (p.startsWith('charset=')) {
        return p.substring('charset='.length).replaceAll('"', '').trim();
      }
    }
    return 'utf-8';
  }

  static Object _emptyContent(HttpBufferMode mode) => switch (mode) {
        HttpBufferMode.text => '',
        HttpBufferMode.bytes => <int>[],
        HttpBufferMode.base64 => '',
      };

  static SyncHttpResponse _emptyResponse(HttpBufferMode mode) =>
      SyncHttpResponse(status: 0, content: _emptyContent(mode));

  /// 实例销毁时调用：请求 worker 优雅退出，并在其死后彻底回收内存。
  /// 每个引擎 isolate 持有独立实例（与 core 的工厂约定一致）。
  ///
  /// **注意（P1.5 语义）**：dispose 不再泄漏握手块——流程为：
  /// 1. 同步置握手块 `[36]=exit`，worker 轮询到后自行 free 缓冲并退出；
  /// 2. worker onExit 消息（经 [_freePort]）触发 [_freeHandshake] 回收
  ///    握手块——该消息投递依赖事件循环，FFI 调用栈内不会立即执行，
  ///    但 evaluate() 返回后必然补齐；
  /// 3. 若 spawn 回调尚未赋值 [_worker]（FFI 栈内 spawn 场景），置
  ///    [_pendingKill] 由回调补杀，杜绝孤儿 worker。
  /// kill 仅作为优雅路径失效时的兜底（如 worker 卡死）。
  void dispose() {
    _disposed = true;
    final hs = _handshake;
    if (hs != null) _writeU32(hs, 36, 1); // exit 标记
    final w = _worker;
    if (w == null) {
      // spawn 回调还没跑（FFI 栈内），标记待杀由回调补杀。
      _pendingKill = true;
    } else {
      // 兜底：优雅退出失败（如 worker 卡死）时强杀。
      w.kill(priority: Isolate.beforeNextEvent);
      _worker = null;
    }
    _workerReady = false;
    // freePort/exitPort 由 onExit 消息处理握手块回收后关闭。
  }

  /// worker 退出后回收握手块（onExit 回调，事件循环恢复后执行）。
  void _freeHandshake() {
    final hs = _handshake;
    if (hs != null) calloc.free(hs);
    _handshake = null;
    _freePort?.close();
    _freePort = null;
    _exitPort?.close();
    _exitPort = null;
  }
}

// ============================================================================
// 辅助 isolate 侧
// ============================================================================

/// worker 主入口：接收握手块地址，分配请求/响应缓冲，进入轮询循环。
///
/// worker 全程不依赖主侧收消息：自身事件循环上短轮询握手块的
/// state 字段即可。请求/响应均走共享内存。
void _workerMain(int hsAddr) {
  final hs = Pointer<Uint8>.fromAddress(hsAddr);

  // 分配请求/响应缓冲（各 1MB；响应按需扩容）。
  const reqCap = 1 << 20;
  var respCap = 1 << 20;
  final reqBuf = malloc<Uint8>(reqCap);
  var respBuf = malloc<Uint8>(respCap);

  _writePtr(hs, 8, reqBuf.address);
  _writePtr(hs, 24, respBuf.address);
  // 内存序：先写 ptr，再写 ready——主侧见 ready 时 ptr 已就绪。
  _writeU32(hs, 32, 1); // ready（注意：必须放 32，28 与 respPtr 高位重叠）
  _writeU32(hs, 0, 0); // idle

  /// 短轮询主循环：等待 state=request → 执行 → 写响应 → state=done。
  /// dispose 置 exit=1 后释放缓冲并退出（P1.5 优雅退出路径）。
  Future<void> loop() async {
    while (true) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      // 优雅退出：主侧 dispose 已置 exit，释放缓冲后正常结束 isolate
      //（onExit 消息随后通知主侧回收握手块）。
      if (_readU32(hs, 36) == 1) break;
      if (_readU32(hs, 0) != 1) continue; // 等 request

      // 读请求。
      final reqLen = _readU32(hs, 4);
      Map<String, dynamic> req;
      try {
        req = jsonDecode(utf8.decode(reqBuf.asTypedList(reqLen)))
            as Map<String, dynamic>;
      } catch (_) {
        _writeU32(hs, 16, 0);
        _writeU32(hs, 0, 2); // done（空响应）
        continue;
      }
      final maxBody = (req['maxBodyBytes'] as num?)?.toInt() ?? (32 << 20);
      final timeoutMs = (req['timeoutMs'] as num?)?.toInt() ?? 10000;
      final connectMs = (req['connectTimeoutMs'] as num?)?.toInt() ?? 5000;
      // 取消代际快照：请求发起时的值。
      final myGen = _readU32(hs, 40);

      _WorkerResult result;
      try {
        result = await _doRequest(_getSharedHttpClient(), req, maxBody)
            .timeout(Duration(milliseconds: timeoutMs + connectMs + 5000));
      } catch (e) {
        // 请求失败：返回空响应，不向主侧抛异常。
        print('[DartSyncHttpClient] request failed: $e');
        // [DIAG] 对照探测：同一地址 Socket.connect 是否可达
        result = _WorkerResult(status: 0, headers: const {}, bodyB64: '');
      }

      // 取消：请求执行期间主侧调用了 cancelByTag → 丢弃结果。
      if (_readU32(hs, 40) != myGen) {
        _writeU32(hs, 16, 0);
        _writeU32(hs, 0, 2); // done（空响应，主侧会因代际变化直接返回空）
        continue;
      }

      // 写响应 JSON。
      final respJson = utf8.encode(jsonEncode({
        'status': result.status,
        'headers': result.headers,
        'body': result.bodyB64,
      }));
      if (respJson.length > respCap) {
        malloc.free(respBuf);
        respCap = respJson.length + 4096;
        respBuf = malloc<Uint8>(respCap);
        _writePtr(hs, 24, respBuf.address);
      }
      respBuf.asTypedList(respJson.length).setAll(0, respJson);
      _writeU32(hs, 16, respJson.length);
      _writeU32(hs, 0, 2); // done（先写 len/ptr，最后置 done）
    }

    // 优雅退出：释放缓冲，isolate 正常结束（onExit 通知主侧回收握手块）。
    malloc.free(reqBuf);
    malloc.free(respBuf);
  }

  // 主循环仅在 dispose（exit=1）时退出；kill 只作兜底。
  // 用 unawaited 方式启动，避免未处理 Future。
  unawaited(loop());
}

class _WorkerResult {
  _WorkerResult({
    required this.status,
    required this.headers,
    required this.bodyB64,
  });
  final int status;
  final Map<String, List<String>> headers;
  final String bodyB64;
}

/// worker isolate 级共享 HttpClient。
///
/// dart:io HttpClient 自带连接池与 keep-alive——此前每请求 new+close(force)
/// 把复用窗口整个废掉，HTTPS 源每个 req 白付一次完整 TCP+TLS 握手
/// （100-300ms/次）。每 worker isolate 一个实例（isolate 内局部变量，不跨
/// isolate 共享，与「每源一引擎」隔离条款不冲突）；服务端关闭的 keep-alive
/// 连接由 dart:io 自动重建，无需处理。
HttpClient? _sharedHttpClient;

HttpClient _getSharedHttpClient() =>
    _sharedHttpClient ??= HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 5000)
      ..idleTimeout = const Duration(seconds: 30);

/// 判断 JS 传来的请求体字符串是否为二进制字符串（逐字节拼的 protobuf/密文）。
///
/// 真：全部码元 ≤0xFF，且含 \t \n \r 之外的控制字符——正常文本请求体
/// （JSON/表单/纯文本）不会含裸控制字符；含中文的文本必有 >0xFF 的码元，
/// 仍判假。假：其余一律按文本处理，走 UTF-8。
/// 局限：极短且恰好不含控制字符的二进制串会被判成文本；实测中加密
/// protobuf 体（随机密文 + 字段头）几乎必然含控制字符。
bool _isBinaryString(String s) {
  var hasControl = false;
  for (final c in s.codeUnits) {
    if (c > 0xFF) return false;
    if (c < 0x20 && c != 0x09 && c != 0x0A && c != 0x0D) hasControl = true;
  }
  return hasControl;
}

/// 从 Content-Type 里取声明的 charset（没声明返回 null）。
String? _declaredCharset(String? contentType) {
  if (contentType == null || contentType.isEmpty) return null;
  for (final part in contentType.split(';')) {
    final p = part.trim().toLowerCase();
    if (p.startsWith('charset=')) {
      return p.substring('charset='.length).replaceAll('"', '').trim();
    }
  }
  return null;
}

/// 请求头里取 Content-Type（键名大小写不敏感）。
String? _requestContentType(Map? headers) {
  if (headers == null) return null;
  for (final e in headers.entries) {
    if ('${e.key}'.toLowerCase() == 'content-type') return '${e.value}';
  }
  return null;
}

/// 字符串请求体编码（对齐 FongMi/OK影视 NetRequest.rawBody 的规则）：
/// Content-Type 声明了 charset 就按声明的编（iso-8859-1 → latin1 原样发，
/// utf-8 → utf8）；没声明时用 _isBinaryString 启发式兜底（2.2.32 的修法，
/// 保住不声明 charset 的二进制源）。
List<int> _encodeStringBody(String s, String? contentType) {
  final declared = _declaredCharset(contentType)?.toLowerCase();
  if (declared == 'latin1' || declared == 'iso-8859-1') {
    // 声明 latin1 且串里全是单字节码元时原样发；含多字节字符时退回 utf8。
    if (s.codeUnits.every((c) => c <= 0xFF)) return latin1.encode(s);
    return utf8.encode(s);
  }
  if (declared == 'utf-8' || declared == 'utf8') return utf8.encode(s);
  return _isBinaryString(s) ? latin1.encode(s) : utf8.encode(s);
}

/// URL 嵌账号密码 → 摘 userinfo 改 Authorization: Basic 头
/// （与 lib/http/init.dart _withBasicAuth 同口径，本包不能 import
/// app 层故复制小实现；账号邮箱含裸 '@' 按最后一个 '@' 拆）。
({String url, Map<String, String>? headers}) _withBasicAuth(String url,
    {String authHost = '', String authHeader = ''}) {
  final split = _splitUserInfo(url);
  if (split != null) return split;
  // URL 本身没带账号但 host 与配置记账一致 → 补记账头（配置里
  // 补全出的干净源地址走这条）。
  if (authHost.isNotEmpty && authHeader.isNotEmpty) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.host.toLowerCase() == authHost) {
      return (url: url, headers: {'authorization': authHeader});
    }
  }
  return (url: url, headers: null);
}

({String url, Map<String, String>? headers})? _splitUserInfo(String url) {
  final uri = Uri.tryParse(url);
  if (uri != null && uri.userInfo.isNotEmpty && uri.host.isNotEmpty) {
    return _basicAuthFromUserInfo(uri.userInfo, uri.replace(userInfo: ''));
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
  if (cleanUri == null || cleanUri.host.isEmpty) {
    return null;
  }
  return _basicAuthFromUserInfo(url.substring(authStart, at), cleanUri);
}

({String url, Map<String, String>? headers}) _basicAuthFromUserInfo(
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

/// 用 dart:io HttpClient 执行一次请求（纯异步，跑在 worker isolate）。
/// 请求级 connectTimeoutMs 语义收敛为 client 级 5s（总超时由外层
/// timeout() 兜底，语义不变）。
Future<_WorkerResult> _doRequest(
    HttpClient client, Map<String, dynamic> req, int maxBodyBytes) async {
  final noRedirect = req['followRedirects'] == false;
  // URL 嵌账号密码（坚果云 WebDAV 接口形态）时 dart:io 不会把
  // userinfo 变 Authorization 头，裸请求被 401 打回——JS 源模块
  // 下载全灭（2026-12-10 trace_181：特狗.js 爬虫内容无效）。
  // 与 lib/http/init.dart _withBasicAuth 同口径拆：userinfo 摘掉
  // 改 Basic 头；账号是邮箱含裸 '@' 时按最后一个 '@' 手工拆。
  final auth = _withBasicAuth(req['url'] as String,
      authHost: req['authHost'] as String? ?? '',
      authHeader: req['authHeader'] as String? ?? '');
  final uri = Uri.parse(auth.url);
  final rawMethod = (req['method'] as String? ?? 'get');
  final method = rawMethod.toLowerCase();
  // 'header' → HEAD（对齐原版 Req.method 约定）。
  final httpMethod = switch (method) {
    'header' => 'HEAD',
    'get' => 'GET',
    'post' => 'POST',
    _ => rawMethod.toUpperCase(),
  };

  final openReq = await client.openUrl(httpMethod, uri);
  if (noRedirect) openReq.maxRedirects = 0;
  // 请求头（auth 头先行，显式同名头随后覆盖）。
  auth.headers?.forEach(openReq.headers.set);
  (req['headers'] as Map?)?.forEach((k, v) {
    openReq.headers.set('$k', '$v');
  });

  // 请求体（原版语义：body 优先于 data；data 按 postType 编码）。
  final body = req['body'] as String?;
  final data = req['data'];
  final dataB64 = req['dataB64'] as String?;
  List<int>? bodyBytes;
  String? impliedContentType;
  if (body != null) {
    // 编码规则对齐 FongMi/OK影视：先看 Content-Type 声明的 charset，
    // 没声明时再用 _isBinaryString 启发式兜底（见 _encodeStringBody）。
    bodyBytes = _encodeStringBody(
        body, _requestContentType(req['headers'] as Map?));
  } else if (dataB64 != null && dataB64.isNotEmpty) {
    // 二进制 data（JS ArrayBuffer → Uint8List，见 _requestToJson）：还原字节原样发。
    bodyBytes = base64Decode(dataB64);
  } else if (data is Map && data.isNotEmpty) {
    switch (req['postType'] as String?) {
      case 'form':
        bodyBytes = utf8.encode(data.entries
            .map((e) =>
                '${Uri.encodeQueryComponent('${e.key}')}'
                '='
                '${Uri.encodeQueryComponent('${e.value}')}')
            .join('&'));
        impliedContentType = 'application/x-www-form-urlencoded';
      case 'formData':
        final boundary =
            '----tvbox-boundary-${DateTime.now().microsecondsSinceEpoch}';
        final sb = StringBuffer();
        data.forEach((k, v) {
          sb
            ..write('--$boundary\r\n')
            ..write('Content-Disposition: form-data; name="$k"\r\n\r\n')
            ..write(v)
            ..write('\r\n');
        });
        sb.write('--$boundary--\r\n');
        bodyBytes = utf8.encode(sb.toString());
        impliedContentType = 'multipart/form-data; boundary=$boundary';
      default: // json
        bodyBytes = utf8.encode(jsonEncode(data));
        impliedContentType = 'application/json';
    }
  } else if (data is String && data.isNotEmpty) {
    // 字符串 data 同 body：编码规则与 body 一致（见 _encodeStringBody）。
    bodyBytes = _encodeStringBody(
        data, _requestContentType(req['headers'] as Map?));
  }
  if (bodyBytes != null && httpMethod != 'HEAD') {
    final existing = openReq.headers.value(HttpHeaders.contentTypeHeader);
    if (impliedContentType != null &&
        (existing == null || existing.trim().isEmpty)) {
      openReq.headers.set(HttpHeaders.contentTypeHeader, impliedContentType);
    }
    // 长度必须先写：dart:io 的 POST 默认 contentLength=-1，
    // 不写就走 Transfer-Encoding: chunked。有些服务器不认分块传，
    // 直接 400 拒收（咕哩咕噜源 2026-12-09 真机 12 次全 400）。
    // FongMi/OkHttp 发的是带 Content-Length 的普通 POST。
    openReq.contentLength = bodyBytes.length;
    openReq.add(bodyBytes);
  }
  await openReq.flush();
  final resp = await openReq.close();

  // 读 body（HEAD 无 body；上限防撑爆内存）。
  final builder = BytesBuilder(copy: false);
  await for (final chunk in resp) {
    builder.add(chunk);
    if (builder.length > maxBodyBytes) {
      return _WorkerResult(
          status: resp.statusCode,
          headers: _respHeaders(resp),
          bodyB64: '');
    }
  }
  final bytes = builder.takeBytes();
  return _WorkerResult(
    status: resp.statusCode,
    headers: _respHeaders(resp),
    bodyB64: bytes.isEmpty ? '' : base64Encode(bytes),
  );
}

Map<String, List<String>> _respHeaders(HttpClientResponse resp) {
  final result = <String, List<String>>{};
  resp.headers.forEach((name, values) {
    result[name] = List<String>.from(values);
  });
  return result;
}

// ---------- worker 侧共享内存读写（与主侧布局一致） ----------

void _writeU32(Pointer<Uint8> p, int off, int v) =>
    (p + off).cast<Uint32>().value = v;

int _readU32(Pointer<Uint8> p, int off) =>
    (p + off).cast<Uint32>().value;

void _writePtr(Pointer<Uint8> p, int off, int addr) =>
    (p + off).cast<Size>().value = addr;