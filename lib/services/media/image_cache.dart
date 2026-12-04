import 'dart:async' show Completer, unawaited;
import 'dart:collection' show LinkedHashMap;
import 'dart:convert' show base64, utf8;
import 'dart:io'
    show Directory, File, HttpClient, Platform, RandomAccessFile;
import 'dart:typed_data' show BytesBuilder, Uint8List;
import 'dart:ui' as dart_ui show ImmutableBuffer, ImageDescriptor;

import 'package:crypto/crypto.dart' show sha1;
import 'package:dio/dio.dart';
import 'package:dio/io.dart' show IOHttpClientAdapter;
import 'package:flutter/painting.dart' show PaintingBinding;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:path_provider/path_provider.dart';

import 'package:ds_player/models/t4/t4.dart' show parseT4PicUrl;
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:ds_player/utils/local_path.dart';
import 'package:ds_player/utils/storage_pref.dart';

/// T4 海报磁盘缓存：`<temp>/t4img/<sha1(防盗链解析后 url)>`。
/// 加载顺序 磁盘 → 下载（Android 原生通道过 TLS 指纹风控，桌面 dio）；
/// 卡片上屏走 [T4ImageCache.fetchFile]（FileImage 路径化，P1-2），
/// 漫画阅读器走 [T4ImageCache.fetch]（bytes 版）。同 url 并发去重；
/// 确定性失败（403/404）记忆本次会话不再重试，暂时性失败（429/5xx/
/// 超时/取消）不记忆，滚回视口自然重发。
abstract final class T4ImageCache {
  static const MethodChannel _channel = MethodChannel('com.dsplayer/image');

  /// 内存缓存 LRU：上限 1024 项或 96MB（先到先逐）。仅供 bytes 版
  /// fetch()（漫画）与高宽比计算；卡片 FileImage 路径不经过此表。
  /// 内存压力时 trimMemory() 裁剪（P1-5）。
  static final LinkedHashMap<String, Uint8List?> _mem = LinkedHashMap();
  static final Map<String, ImageFetchGroup> _inflight = {};
  static final Map<String, Future<File?>> _fileInflight = {};

  /// 确定性失败记忆（403/404）：fetchFile 版的「不再重试」，会话级
  static final Set<String> _failedPermanent = {};

  static int _memBytes = 0;
  static const int _memMaxCount = 1024;
  static const int _memMaxBytes = 96 * 1024 * 1024;

  /// 图片高宽比（h/w，仅头解析非全量解码）：漫画 fit=width 预留高度用，
  /// 消灭「加载完成高度跳变」。命中过 fetch 的 url 才有值。
  /// 随 _mem 同 key 逐出；独立硬上限 2048（FIFO）。
  static final LinkedHashMap<String, double> _aspect = LinkedHashMap();

  static Directory? _dir;

  /// 清掉该 url 的负面记忆（毒化失败/内存空值），供「点击重试」强制重拉。
  /// 正常去重与内存命中不受影响。
  static void invalidate(String url) {
    _mem.remove(url);
    _failedPermanent.remove(url);
  }

  /// 已知图片高宽比；未知返回 null（调用方回退占位高度）
  static double? aspectOf(String url) => _aspect[url];

  // ============ 内存 LRU（map 尾 = 最近使用） ============

  static Uint8List? _memGet(String url) {
    if (!_mem.containsKey(url)) return null;
    final v = _mem.remove(url)!;
    _mem[url] = v;
    // 命中同步移尾 aspect，两表热度一致
    if (_aspect.containsKey(url)) _aspect[url] = _aspect.remove(url)!;
    return v;
  }

  static void _memPut(String url, Uint8List? bytes) {
    final old = _mem.remove(url);
    if (old != null) _memBytes -= old.length;
    if (bytes != null) _memBytes += bytes.length;
    _mem[url] = bytes;
    _trimMem();
  }

  static void _trimMem() {
    while (_mem.length > _memMaxCount || _memBytes > _memMaxBytes) {
      final evicted = _mem.keys.first;
      final old = _mem.remove(evicted);
      if (old != null) _memBytes -= old.length;
      _aspect.remove(evicted);
    }
  }

  /// 内存压力响应（P1-5，对标 onTrimMemory）：清引擎解码缓存（磁盘缓存
  /// 保留，回滑重解码即可）+ 内存字节 LRU 裁到 25%。挂 app 根生命周期
  /// （main.dart AppLifecycleListener），勿逐页调用。
  static void trimMemory({bool clearEngineCache = true}) {
    if (clearEngineCache) PaintingBinding.instance.imageCache.clear();
    final targetCount = _mem.length ~/ 4;
    final targetBytes = _memBytes ~/ 4;
    while (_mem.isNotEmpty &&
        (_mem.length > targetCount || _memBytes > targetBytes)) {
      final evicted = _mem.keys.first;
      final old = _mem.remove(evicted);
      if (old != null) _memBytes -= old.length;
      _aspect.remove(evicted);
    }
  }

  /// 下载并发唯一事实源 = imageWorkers（P0-3：删除旧 min(6) 硬闸与
  /// 失实的「解码闸门」注释——解码由引擎处理不受此设置控制）。
  /// 全局并发之外，同一图床另有 [_maxPerHost] 上限（2026-12-04
  /// 海报首屏慢：16 路齐发撞小图床的按 IP 限流会被拖到 15 秒超时）。
  static int get _downloadConcurrency => Pref.imageWorkers.clamp(1, 16);

  /// 同一图床最大并发下载数（全局 16 路之内再分主机节流）
  static const int _maxPerHost = 4;

  /// 各主机当前在途下载数（与 _running 同增同减）
  static final Map<String, int> _runningByHost = {};

  static int _running = 0;
  static final List<_QueueEntry> _queue = [];

  static bool _hostAtCap(String host) =>
      host.isNotEmpty && (_runningByHost[host] ?? 0) >= _maxPerHost;

  /// 选下一条可出队的任务：priority 先（FIFO）、其余后（FIFO），
  /// 跳过已达每主机上限的条目；全部被限流时返回 -1，等在途任务腾槽。
  static int _nextEligibleIndex() {
    for (var pass = 0; pass < 2; pass++) {
      for (var i = 0; i < _queue.length; i++) {
        final e = _queue[i];
        if ((e.priority ? 0 : 1) != pass) continue;
        if (_hostAtCap(e.host)) continue;
        return i;
      }
    }
    return -1;
  }

  /// 入队任务：priority 任务优先出队；normal 等待 >2s 自动升 priority
  /// （防可视任务持续插队饿死普通任务）。
  static void _pump() {
    final deadline = DateTime.now().subtract(const Duration(seconds: 2));
    for (final e in _queue) {
      if (!e.priority && e.enqueuedAt.isBefore(deadline)) e.priority = true;
    }
    while (_running < _downloadConcurrency && _queue.isNotEmpty) {
      final idx = _nextEligibleIndex();
      if (idx < 0) break; // 全是被限流主机，等在途任务完成再泵
      final entry = _queue.removeAt(idx);
      _running++;
      if (entry.host.isNotEmpty) {
        _runningByHost[entry.host] = (_runningByHost[entry.host] ?? 0) + 1;
      }
      entry.run();
    }
  }

  static String _key(String url) => sha1.convert(utf8.encode(url)).toString();

  static bool _pruneBootstrapped = false;
  static int _downloadCount = 0;

  static Future<Directory> _cacheDir() async {
    final dir = _dir ??=
        Directory('${(await getTemporaryDirectory()).path}/t4img');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    if (!_pruneBootstrapped) {
      _pruneBootstrapped = true;
      // 首次使用触发一次后台治理（P1-4：启动异步跑，不阻塞 UI 路径）
      unawaited(pruneDisk());
    }
    return dir;
  }

  /// 取图（bytes 版，漫画阅读器用）：内存 → 磁盘 → 下载。
  /// [priority] 可视插队；[cancel] 取消令牌（排队中直接放空，在途任务
  /// 头到手/body 读取中可断开，见 _download）。
  ///
  /// 同 URL 并发去重走 [ImageFetchGroup] **引用计数**：多个调用方（可视项 +
  /// 预取）共享一份下载，谁取消只减自己那票引用，全部退出才真的断开
  /// ——否则快速滑动时预取退窗口的取消会把可视项那份下载一起误杀
  /// （旧实现第二个调用方拿到的是第一个的 Future，且 cancel 被直接忽略）。
  static Future<Uint8List?> fetch(
    String url,
    Map<String, String> headers, {
    bool priority = false,
    CancelToken? cancel,
  }) async {
    if (url.isEmpty) return null;
    // data: URI 内嵌图（源直接回 base64 封面/漫画页）：不走网络/磁盘，
    // 解码字节进内存 LRU（key = 整段 URI）；解不开按毒化记忆不再重试
    if (url.startsWith('data:')) {
      final cached = _memGet(url);
      if (_mem.containsKey(url)) return cached;
      final bytes = decodeDataUri(url);
      _memPut(url, bytes); // null 也入表 = 本会话不再重试
      if (bytes != null) unawaited(_computeAspect(url, bytes));
      return bytes;
    }
    final cached = _memGet(url);
    if (_mem.containsKey(url)) {
      if (cached != null) unawaited(_computeAspect(url, cached));
      return cached;
    }
    if (cancel?.isCancelled ?? false) return null;
    var existing = _inflight[url];
    // 组已被全部调用方放弃（token 取消）还在表里：不要接它的尾巴
    if (existing != null && existing.token.isCancelled) {
      _inflight.remove(url);
      existing = null;
    }
    final Uint8List? bytes;
    try {
      if (existing != null) {
        bytes = await existing.join(cancel);
      } else {
        late final ImageFetchGroup group;
        group = ImageFetchGroup(
          (token) => _fetch(url, headers, priority: priority, cancel: token),
          onIdle: () {
            if (identical(_inflight[url], group)) _inflight.remove(url);
          },
        );
        _inflight[url] = group;
        // 兜底摘表（正常路径 join 的 leave 已摘，这里防「没有任何调用方
        // 的组」残留）。用 then 双回调而非 whenComplete——后者在错误路径
        // 会产生一个无人 await 的错误 Future。
        unawaited(group.future.then<void>(
          (_) {
            if (identical(_inflight[url], group)) _inflight.remove(url);
          },
          onError: (_) {
            if (identical(_inflight[url], group)) _inflight.remove(url);
          },
        ));
        bytes = await group.join(cancel);
      }
    } catch (_) {
      return null; // 契约：失败一律 null，不向 UI 抛
    }
    if (bytes != null) unawaited(_computeAspect(url, bytes));
    return bytes;
  }

  /// 取图（文件路径版，卡片上屏用，P1-2）：成功返回稳定磁盘文件——
  /// 引擎 ImageCache key = 文件路径，跨内存 LRU 生命周期不失效，
  /// 消除「字节 LRU 逐出 → 重复解码」。磁盘命中零 IO（不读文件）。
  /// [priority] 默认 true（P0-1：入队即可视插队；离屏任务被 P0-2
  /// 取消回收，插队滥用可控；漫画翻页预取等离屏场景传 false）。
  static Future<File?> fetchFile(
    String url,
    Map<String, String> headers, {
    bool priority = true,
    CancelToken? cancel,
  }) async {
    // file://（本地 file:// 配置源的 icon）经网关 /file 代理转 http
    //（FILE-PROXY §C9）：原生下载通道只认 http；缓存 key 含端口，端口
    // 漂移后重拉本地文件（R6，无害）。data: 内嵌图原样放行（网关只动 file://）
    if (!url.startsWith('data:')) url = LocalGatewayPort.gatewayUrlOf(url);
    if (url.isEmpty) return null;
    if (_failedPermanent.contains(url)) return null;
    final inflight = _fileInflight[url];
    if (inflight != null) return inflight;
    final fut = _fetchFile(url, headers, priority: priority, cancel: cancel);
    _fileInflight[url] = fut;
    try {
      return await fut;
    } finally {
      _fileInflight.remove(url);
    }
  }

  /// 首屏海报预取（2026-12-04 海报首屏慢）：分类/首页数据到后，
  /// 先把前 [count] 张（默认 12 张，约一屏）的字节下进磁盘缓存，
  /// 网格挂载时直接命中。fire-and-forget：不阻塞列表渲染、不抛错；
  /// priority: false——离屏预热不抢可视卡片的槽位（可视卡片随后
  /// 以 priority: true 加入同一份在途下载，见 fetchFile 去重）。
  /// 只预取首屏，不扫整列；空图跳过。
  static void prefetchPosters(Iterable<String> rawPicUrls, {int count = 12}) {
    var n = 0;
    for (final raw in rawPicUrls) {
      if (n >= count) break;
      if (raw.isEmpty) continue;
      n++;
      final (:url, :headers) = parseT4PicUrl(raw);
      if (url.isEmpty) continue;
      unawaited(fetchFile(url, headers, priority: false));
    }
  }

  static Future<File?> _fetchFile(
    String url,
    Map<String, String> headers, {
    bool priority = true,
    CancelToken? cancel,
  }) async {
    // data: URI 内嵌图：解码 →（SVG 先栅格化）→ 原子落盘 → 复用
    // FileImage 稳定路径链路（引擎解码缓存 key = 路径，滚动重挂不重复
    // 解码）；失败入毒化记忆。并发去重由 fetchFile 的 _fileInflight
    // 覆盖，同 key 不会双写 .part
    if (url.startsWith('data:')) {
      final bytes = decodeDataUri(url);
      if (bytes == null || bytes.isEmpty || _looksLikeSvg(bytes)) {
        // SVG 不支持（2026-10-13 用户拍板移除 flutter_svg）：矢量字节直接
        // 判失败入毒化，UI 走占位——与其它图片加载失败同语义
        _failedPermanent.add(url);
        return null;
      }
      unawaited(_computeAspect(url, bytes));
      try {
        final file = File('${(await _cacheDir()).path}/${_key(url)}');
        if (!file.existsSync()) await _writeAtomic(file, bytes);
        return file;
      } catch (_) {
        return null;
      }
    }
    // 1) 磁盘缓存：文件即答案，零读取；mtime 刷新 LRU 热度（P1-4）
    try {
      final file = File('${(await _cacheDir()).path}/${_key(url)}');
      if (file.existsSync()) {
        unawaited(file
            .setLastModified(DateTime.now())
            .then<void>((_) {}, onError: (_) {}));
        return file;
      }
    } catch (_) {}
    // 2) 下载（并发限流 + 分段可取消 + 暂时性失败屏上自动重试）
    final r = await _downloadRetrying(url, headers,
        priority: priority, cancel: cancel);
    final bytes = r.bytes;
    if (bytes == null || bytes.isEmpty) {
      if (r.permanent) {
        _failedPermanent.add(url);
        _memPut(url, null); // 与 bytes 版 fetch 的失败记忆保持一致
      }
      return null; // 暂时性失败不记忆：已在屏上自动重试 2 次仍失败才
      // 返回；滚回视口 T4Image 重建再重发
    }
    unawaited(_computeAspect(url, bytes));
    final file = File('${(await _cacheDir()).path}/${_key(url)}');
    await _writeAtomic(file, bytes);
    return file;
  }

  static Future<Uint8List?> _fetch(
    String url,
    Map<String, String> headers, {
    bool priority = false,
    CancelToken? cancel,
  }) async {
    // file:// 经网关 /file 代理转 http（与 fetchFile 同款）：本地图片
    // 单/连播的看图器载荷就是本地路径，漫画 bytes 通道此前未转换必失败
    url = LocalGatewayPort.gatewayUrlOf(url);
    if (url.isEmpty) return null;
    // 1) 磁盘缓存
    try {
      final file = File('${(await _cacheDir()).path}/${_key(url)}');
      if (file.existsSync()) {
        final bytes = await file.readAsBytes();
        _memPut(url, bytes);
        return bytes;
      }
    } catch (_) {}
    // 2) 下载
    final r = await _download(url, headers,
        priority: priority, cancel: cancel);
    if (r.bytes == null) {
      if (r.permanent) {
        _memPut(url, null); // 403/404 毒化（本会话不再重试）
      }
      return null; // 暂时性失败不毒化：下次 fetch 重新走磁盘/下载
    }
    _memPut(url, r.bytes);
    await _writeAtomic(
        File('${(await _cacheDir()).path}/${_key(url)}'), r.bytes!);
    return r.bytes;
  }

  /// 统一下载入口：并发限流 + 分段可取消。任务开跑时才绑定取消通道
  /// （排队中取消由 _runLimited 直接放空）。
  static Future<_DlResult> _download(
    String url,
    Map<String, String> headers, {
    bool priority = false,
    CancelToken? cancel,
  }) {
    return _runLimited(
      () {
        if (Platform.isAndroid) {
          final id = cancel == null ? '' : 'img${++_cancelSeq}';
          _bindNativeCancel(cancel, id);
          return _fetchNative(url, headers, id);
        }
        return _fetchDio(url, headers, cancel);
      },
      priority: priority,
      cancel: cancel,
      host: Uri.tryParse(url)?.host ?? '',
    );
  }

  /// 下载 + 暂时性失败屏上自动重试（海报首屏用，_fetchFile 专属）：
  /// 初始 1 次 + 最多 2 次重试，退避 3 秒 → 5 秒；只重试暂时性失败
  /// （429/5xx/超时/断网），403/404 确定性失败与取消立即返回。
  /// 退避在队外等（每次重下重新排队，不占下载槽位）；取消令牌触发
  /// 即停——卡片滚出视口 dispose 后不再为它烧流量。
  static Future<_DlResult> _downloadRetrying(
    String url,
    Map<String, String> headers, {
    bool priority = false,
    CancelToken? cancel,
  }) async {
    const backoffs = [Duration(seconds: 3), Duration(seconds: 5)];
    var r = await _download(url, headers, priority: priority, cancel: cancel);
    for (final backoff in backoffs) {
      final bytes = r.bytes;
      if (bytes != null && bytes.isNotEmpty) return r;
      if (r.permanent || r.cancelled) return r;
      if (cancel?.isCancelled ?? false) {
        return const _DlResult(null, cancelled: true);
      }
      await Future<void>.delayed(backoff);
      if (cancel?.isCancelled ?? false) {
        return const _DlResult(null, cancelled: true);
      }
      r = await _download(url, headers, priority: priority, cancel: cancel);
    }
    return r;
  }

  static int _cancelSeq = 0;

  /// Android 在途取消通道：CancelToken 触发时通知原生 disconnect 对应
  /// 连接（P0-2 离屏让槽位；排队中/已完成的调用原生侧自会忽略）
  static void _bindNativeCancel(CancelToken? cancel, String id) {
    if (cancel == null || id.isEmpty) return;
    unawaited(cancel.whenCancel.then((_) {
      _channel.invokeMethod('cancelImage', {'id': id}).catchError((_) {});
    }));
  }

  /// 解析图片头取高宽比（ImageDescriptor.raw 只读文件头，非全量解码）；
  /// 失败静默（调用方回退占位高度）
  static Future<void> _computeAspect(String url, Uint8List bytes) async {
    if (_aspect.containsKey(url)) return;
    try {
      final buffer = await dart_ui.ImmutableBuffer.fromUint8List(bytes);
      final desc = await dart_ui.ImageDescriptor.encoded(buffer);
      if (desc.height > 0 && desc.width > 0) {
        _aspect.remove(url); // 重复写入移尾保持热度
        _aspect[url] = desc.height / desc.width;
        while (_aspect.length > 2048) {
          _aspect.remove(_aspect.keys.first);
        }
      }
      desc.dispose();
    } catch (_) {}
  }

  /// 解析图片头部宽高（本地文件预热专用）：JPEG 扫 SOF 段 / PNG IHDR /
  /// GIF 逻辑屏幕描述符；WebP 结构多变不解析（回落估高）。失败返回 null。
  static (int, int)? _parseImageDimens(Uint8List b) {
    if (b.length < 24) return null;
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      final w = (b[16] << 24) | (b[17] << 16) | (b[18] << 8) | b[19];
      final h = (b[20] << 24) | (b[21] << 16) | (b[22] << 8) | b[23];
      if (w > 0 && h > 0) return (w, h);
      return null;
    }
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
      final w = b[6] | (b[7] << 8);
      final h = b[8] | (b[9] << 8);
      if (w > 0 && h > 0) return (w, h);
      return null;
    }
    if (b[0] == 0xFF && b[1] == 0xD8) {
      var i = 2;
      while (i + 9 < b.length) {
        if (b[i] != 0xFF) {
          i++;
          continue;
        }
        final marker = b[i + 1];
        if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
          i += 2;
          continue;
        }
        if (marker == 0xDA) return null;
        final len = (b[i + 2] << 8) | b[i + 3];
        if (len < 2) return null;
        if ((marker >= 0xC0 && marker <= 0xCF) &&
            marker != 0xC4 &&
            marker != 0xC8 &&
            marker != 0xCC) {
          final h = (b[i + 5] << 8) | b[i + 6];
          final w = (b[i + 7] << 8) | b[i + 8];
          if (w > 0 && h > 0) return (w, h);
          return null;
        }
        i += 2 + len;
      }
    }
    return null;
  }

  /// 本地文件批量预热高宽比（阅读器长列表防跳）：file:// 只读头部解析
  /// JPEG/PNG/GIF 尺寸写进 aspect 缓存——未加载项占位/估高与真实一致，
  /// 消除「惯性 fling × 高度陆续确定 × 前缀修正」的视口回弹打架（364 张
  /// 连看一次用力 fling 被弹回第 3 张往复跳动实锤）。解析失败的项回落
  /// 原估高行为。并发 8、每文件只读头部 128KB（SOF 过深的图放弃）。
  static Future<void> warmUpFileAspects(Iterable<String> urls) async {
    const headLen = 128 * 1024;
    final queue = urls
        .where((u) => isLocalFileRef(u) && !_aspect.containsKey(u))
        .toList();
    if (queue.isEmpty) return;
    var idx = 0;
    Future<void> worker() async {
      while (idx < queue.length) {
        final my = idx++;
        final url = queue[my];
        RandomAccessFile? raf;
        try {
          raf = await File(localFilePathOf(url)!).open();
          final b = await raf.read(headLen);
          final d = _parseImageDimens(b);
          if (d != null && !_aspect.containsKey(url)) {
            _aspect.remove(url); // 重复写入移尾保持热度
            _aspect[url] = d.$2 / d.$1;
          }
        } catch (_) {
          // 单文件失败忽略（无权限/已删除/解析不出）
        } finally {
          try {
            await raf?.close();
          } catch (_) {}
        }
      }
    }

    await Future.wait([for (var k = 0; k < 8; k++) worker()]);
  }

  /// 并发限流包裹：超出 [_downloadConcurrency] 的任务排队；排队中取消
  /// 直接放空（cancelled，不毒化）。
  static Future<_DlResult> _runLimited(
    Future<_DlResult> Function() task, {
    bool priority = false,
    CancelToken? cancel,
    String host = '',
  }) {
    final completer = Completer<_DlResult>();
    _queue.add(_QueueEntry(
      priority: priority,
      host: host,
      run: () async {
        try {
          if (cancel?.isCancelled ?? false) {
            completer.complete(const _DlResult(null, cancelled: true));
          } else {
            completer.complete(await task());
          }
        } catch (_) {
          completer.complete(const _DlResult(null));
        } finally {
          _running--;
          if (host.isNotEmpty) {
            final n = (_runningByHost[host] ?? 1) - 1;
            if (n <= 0) {
              _runningByHost.remove(host);
            } else {
              _runningByHost[host] = n;
            }
          }
          _pump();
        }
      },
    ));
    _pump();
    return completer.future;
  }

  /// Android 原生下载（部分图床按 TLS 指纹风控，dart:io 带 Referer 仍 403）。
  /// 原生透传 HTTP 错误码（PlatformException.message = code，-1 网络异常，
  /// -2 被取消），供毒化决策区分确定性/暂时性失败。
  static Future<_DlResult> _fetchNative(
    String url,
    Map<String, String> headers,
    String cancelId,
  ) async {
    try {
      final bytes = await _channel.invokeMethod<Uint8List>(
        'fetchImage',
        {'url': url, 'headers': headers, 'id': cancelId},
      );
      return _DlResult(bytes);
    } on PlatformException catch (e) {
      final code = int.tryParse(e.message ?? '') ?? -1;
      return _DlResult(
        null,
        permanent: isPermanentImageFailure(code),
        cancelled: code == -2,
      );
    } catch (_) {
      return const _DlResult(null);
    }
  }

  /// 桌面全局单例：连接池 keep-alive 复用（替代每请求 new Dio）。
  /// 底层 HttpClient maxConnectionsPerHost 对齐设置值（P0-3 桌面防漏：
  /// socket 数与下载并发同步；adapter 的 client 懒建单例，热切换的下载
  /// 并发即时生效，socket 池重启对齐）。
  static final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 15),
    responseType: ResponseType.bytes,
  ))..httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () => HttpClient()
        ..idleTimeout = const Duration(seconds: 15)
        ..maxConnectionsPerHost = Pref.imageWorkers.clamp(1, 16),
    );

  /// 桌面 dio（流式分段，P0-2）：响应头到手即可取消；body 读取中取消
  /// 即断流——半途字节直接丢弃（回滚视口从头重下，比独占槽位跑完更快
  /// 释放资源）。发空 Referer（项目约定，防部分图床防盗链误伤）。
  static Future<_DlResult> _fetchDio(
    String url,
    Map<String, String> headers,
    CancelToken? cancel,
  ) async {
    try {
      final res = await _dio.get<ResponseBody>(
        url,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers.isEmpty ? const {'Referer': ''} : headers,
        ),
        cancelToken: cancel,
      );
      final body = res.data;
      if (body == null) return const _DlResult(null);
      if (cancel?.isCancelled ?? false) {
        return const _DlResult(null, cancelled: true);
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in body.stream) {
        if (cancel?.isCancelled ?? false) {
          return const _DlResult(null, cancelled: true);
        }
        builder.add(chunk);
      }
      return _DlResult(builder.takeBytes());
    } on DioException catch (e) {
      final permanent = e.type == DioExceptionType.badResponse
          ? isPermanentImageFailure(e.response?.statusCode)
          : false;
      return _DlResult(null, permanent: permanent);
    } catch (_) {
      return const _DlResult(null);
    }
    // 取消/提前退出无需手动 close：await for 在 return/break 时 cancel
    // 订阅，底层 HttpClientResponse 随之断开连接
  }

  /// 原子落盘：先写 .part 再 rename，中断不产半文件污染磁盘缓存（P0-2）
  static Future<void> _writeAtomic(File target, Uint8List bytes) async {
    try {
      final part = File('${target.path}.part');
      await part.writeAsBytes(bytes, flush: true);
      await part.rename(target.path);
      _maybePruneDisk();
    } catch (_) {}
  }

  // ============ 磁盘缓存治理（P1-4，对标 DiskLruCache） ============

  /// 磁盘缓存上限（设置项，MB）：TTL 30 天 + 容量 LRU 淘汰
  static Future<void> pruneDisk() async {
    try {
      await pruneDirectory(
        await _cacheDir(),
        maxBytes: Pref.diskCacheMaxMb * 1024 * 1024,
      );
    } catch (_) {}
  }

  /// 目录级治理纯函数（单测直调）：.part 残留清理；TTL 过期直删；
  /// 超容量按 mtime 升序（最久未访问先删）删到上限的 90%（留余量
  /// 避免每次下载都触发清理）。
  static Future<void> pruneDirectory(
    Directory dir, {
    required int maxBytes,
    Duration ttl = const Duration(days: 30),
  }) async {
    try {
      if (!dir.existsSync()) return;
      final cutoff =
          DateTime.now().subtract(ttl).millisecondsSinceEpoch;
      final entries = <File, (int, int)>{}; // (size, mtimeMs)
      var total = 0;
      for (final e in dir.listSync(followLinks: false)) {
        if (e is! File) continue;
        if (e.path.endsWith('.part')) {
          try {
            e.deleteSync();
          } catch (_) {}
          continue;
        }
        try {
          final st = e.statSync();
          entries[e] = (st.size, st.modified.millisecondsSinceEpoch);
          total += st.size;
        } catch (_) {}
      }
      // TTL 过期直删（LRU 热度戳由磁盘命中 setLastModified 与落盘时间共同维护）
      for (final f in entries.keys.toList()) {
        final (_, mtime) = entries[f]!;
        if (mtime < cutoff) {
          total -= entries[f]!.$1;
          entries.remove(f);
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }
      if (total <= maxBytes) return;
      final target = (maxBytes * 0.9).floor();
      final keys = entries.keys.toList()
        ..sort((a, b) => entries[a]!.$2.compareTo(entries[b]!.$2));
      for (final f in keys) {
        if (total <= target) break;
        total -= entries[f]!.$1;
        try {
          f.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  static void _maybePruneDisk() {
    if (++_downloadCount % 50 != 0) return;
    unawaited(pruneDisk());
  }

  /// 设置热切换 → 通知原生线程池调整尺寸（MainActivity "setImageWorkers"，
  /// 仅 Android 生效，桌面空实现）
  static Future<void> syncNativeWorkers() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setImageWorkers', {'workers': Pref.imageWorkers});
    } catch (_) {}
  }

  /// 缓存目录占用的磁盘字节数
  static Future<int> totalSize() async {
    try {
      final dir = await _cacheDir();
      var total = 0;
      for (final entity in dir.listSync()) {
        if (entity is File) total += entity.lengthSync();
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 清空缓存并重建目录
  static Future<void> clear() async {
    _mem.clear();
    _memBytes = 0;
    _aspect.clear();
    _failedPermanent.clear();
    final dir = await _cacheDir();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
  }
}

/// 同 URL 共享下载组（引用计数取消）：首个调用方建组开跑，后来者
/// [join] 共享同一 Future；每个调用方各持一票引用，取消/完成时退票，
/// 全部退出才取消底层下载（[onIdle] 同步把组移出 _inflight，避免新
/// 调用方接到一个正在取消的组）。
///
/// 2026-10-17 漫画快速滚动根修：旧实现让第二个调用方直接 `return` 第一个
/// 的 Future，**丢弃了自己的 cancel**——预取退窗口的取消会连带杀掉可视项
/// 那份下载，或反之永远取消不掉。公开供单测。
class ImageFetchGroup {
  ImageFetchGroup(this.start, {required this.onIdle}) {
    future = start(token);
    unawaited(future.then<void>(
      (_) => _done = true,
      onError: (_) => _done = true,
    ));
  }

  /// 下载体（入参是组自己的取消令牌——构造期就要用，不能读组字段）
  final Future<Uint8List?> Function(CancelToken token) start;
  final void Function() onIdle;

  final CancelToken token = CancelToken();
  late final Future<Uint8List?> future;
  bool _done = false;
  int _refs = 0;

  Future<Uint8List?> join(CancelToken? cancel) {
    _refs++;
    final mine = Completer<Uint8List?>();
    var left = false;
    void leave() {
      if (left) return;
      left = true;
      _refs--;
      if (_refs <= 0) {
        onIdle();
        // 全部调用方放弃且下载未完才真取消；正常完成后退票只是收尾，
        // 不能再 cancel（否则每张图成功都要多打一次原生取消通道）
        if (!_done && !token.isCancelled) token.cancel();
      }
    }

    void finish(Uint8List? value) {
      if (mine.isCompleted) return;
      mine.complete(value);
      leave();
    }

    future.then(
      finish,
      onError: (Object e, StackTrace st) {
        if (mine.isCompleted) return;
        mine.completeError(e, st);
        leave();
      },
    );
    if (cancel != null) {
      if (cancel.isCancelled) {
        finish(null);
      } else {
        unawaited(cancel.whenCancel.then((_) => finish(null)));
      }
    }
    return mine.future;
  }
}

/// 下载结果：bytes 非空 = 成功；失败时 [permanent] = 确定性失败（403/404，
/// 可毒化失败记忆），[cancelled] = 被取消（离屏让位）；其余为暂时性失败
/// （429/5xx/超时/断网），不毒化、滚回视口重试。
class _DlResult {
  const _DlResult(this.bytes, {this.permanent = false, this.cancelled = false});

  final Uint8List? bytes;
  final bool permanent;
  final bool cancelled;
}

/// 确定性失败判定（毒化门槛，P0-3）：403 防盗链配置错、404 图不存在，
/// 重试无意义；429/5xx/超时/断网/取消一律视为暂时性（不毒化——16 路并发
/// 打爆限流图床收 429 时，不允许整页灰图到会话结束）。公开供单测。
bool isPermanentImageFailure(int? statusCode) =>
    statusCode == 403 || statusCode == 404;

/// data: URI 内嵌图解码（`data:image/xxx;base64,<payload>`，源侧密文图
/// 解密后内嵌封面，如野果短剧类 AES 图床）。仅认 base64 形态，payload
/// 容忍空白/换行；非 data: 返回 null，非 base64 形态（svg+xml 明文等）或
/// 解码失败也返回 null（调用方按毒化处置）。公开供单测。
Uint8List? decodeDataUri(String url) {
  if (!url.startsWith('data:')) return null;
  final comma = url.indexOf(',');
  if (comma < 0) return null;
  if (!url.substring('data:'.length, comma).toLowerCase().contains(';base64')) {
    return null;
  }
  final payload = url.substring(comma + 1).replaceAll(RegExp(r'\s'), '');
  if (payload.isEmpty) return null;
  try {
    return base64.decode(payload);
  } catch (_) {
    return null;
  }
}

/// SVG 字节嗅探：头部 512 字节内含 `<svg` 或 `DOCTYPE svg`（xml 声明/
/// DOCTYPE 在前，svg 根元素紧随——iconfont 导出形态实测）。
/// img 链路不支持 SVG（2026-10-13 移除 flutter_svg 后的快速失败判据：
/// 命中即毒化走占位，不再尝试栅格化桥接）
bool _looksLikeSvg(Uint8List bytes) {
  final head = String.fromCharCodes(bytes.take(512)).toLowerCase();
  return head.contains('<svg') || head.contains('doctype svg');
}

/// 下载队列条目：priority = 可视插队（等待 >2s 的 normal 会被 _pump 自动升级）；
/// host = 图片主机（Uri.host），供每主机并发上限；空 = 不参与限流
class _QueueEntry {
  _QueueEntry({required this.run, this.priority = false, this.host = ''})
      : enqueuedAt = DateTime.now();

  final Future<void> Function() run;
  bool priority;
  final String host;
  final DateTime enqueuedAt;
}
