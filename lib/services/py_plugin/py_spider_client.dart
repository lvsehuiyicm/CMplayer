import 'dart:async' show TimeoutException, unawaited;

import 'package:flutter/foundation.dart' show compute, debugPrint, kDebugMode;

import 'package:ds_player/utils/extension/num_ext.dart' show toIntOrNull;
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/diag/detail_trace.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/py_plugin/py_result_cache.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';

/// py 源客户端：与 T4Client 六方法同构（docs/plugin/PY-PLUGIN-DESIGN.md §6.7），
/// 协议映射以 drpy-node libs/hipy.js 为基准：
/// home(1)+homeVod / category(tid,pg,1,extend对象) / detail(ids) /
/// search(wd,0,pg) / play(flag,id,[]) / action(action,value)。
/// 返回值经 manager 的 json2str 统一为 JSON 字符串（bridge 契约）。
///
/// 性能层（docs/infra/IMAGE-PY-PERF-DEV-PLAN.md M2/M3）：方法级合并等待（T12，
/// 挂 PyPluginManager.call）+ 引擎忙冷却（T11）+ home/category 结果缓存
/// （T15）+ 首屏 home/homeVod 并行（T16）+ 大响应 isolate 解析（T13）。
class PySpiderClient {
  final T4Site site;
  PySpiderClient(this.site);

  /// 方法级超时：统一走 LocalSourceLimits 档位表（2026-10-17 本地源限速，
  /// 用户拍板；此前本处写死 读10/play15/其它30）。超时善后见 _onCallTimeout。
  static const _bigResp = 256 * 1024;

  /// 超时善后（配套插件 1.1.2）：标忙冷却 + 单飞逐出该源实例——超时在
  /// Dart 侧发生，Python 侧长任务占着实例锁取消不掉，只标忙不逐出的话
  /// 该源会「繁忙很久救不回」（失控任务占锁多久源就瘫多久）；逐出后
  /// 下次 ensureReady 重新 loadSource 得到全新模块类/实例锁，立即恢复。
  Never _onCallTimeout() {
    PyPluginManager.markEngineBusy(site.key);
    unawaited(PySourceStore.evictInstanceOnce(site));
    throw TimeoutException('引擎调用超时');
  }

  /// py 调用追踪（3.0.3 取证）：py 此前不进 last-detail-trace，
  /// py 源空白/详情失败无据可查（trace_18 实锤）。与 jar/qjs 同口径：
  /// call-start / call-returned（结果摘要）/ call-throw（错误原文）。
  void _traceReturned(String method, Stopwatch sw, Object? result) {
    final summary = switch (result) {
      String s => 'len=${s.length} empty=${s.isEmpty}',
      Map m =>
        'keys=${m.keys.take(8).join(",")} list=${(m['list'] as List?)?.length} class=${(m['class'] as List?)?.length}',
      _ => 'type=${result.runtimeType}',
    };
    DetailTrace.line(
        'call-returned', '$method ms=${sw.elapsedMilliseconds} $summary');
  }

  Future<Map<String, dynamic>?> _invoke(
    String method,
    List<dynamic> args,
  ) async {
    // 真机耗时打点（debug-only）：不含缓存命中的引擎真实调用全耗时
    // （ensureReady 幂等 + Binder + 引擎执行 + 解析），logcat [PYTIME]
    final sw = kDebugMode ? (Stopwatch()..start()) : null;
    final traceSw = Stopwatch()..start();
    DetailTrace.line('call-start', '$method site=${site.name}');
    try {
      // 引擎忙冷却（T11）：同源刚超时后的短窗内先等冷却结束再落引擎（原
      // 直接抛「引擎繁忙」逼用户手等——切源/重试体验差，2026-10-17 改
      // 等待式；上限 = 冷却时长 2s，不会长挂）
      await PyPluginManager.waitWhileBusy(site.key);
      // 首次调用判定须在 ensureReady 之前（它内部会装载并写 loadedKeys）
      final coldStart = !PySourceStore.isLoaded(site);
      final key = await PySourceStore.ensureReady(site);
      // 冷启动（模块 import + 实例化 + init）走 coldStartLimit，不与读接口
      // 15s 档共用——单解释器下新源 import 被其它源慢任务拖慢时，误杀会把
      // 该源打成「繁忙」，用户切源后要等提示才敢重试（2026-10-17 实锤）
      final resp = await LocalSourceLimits.run(
        PyPluginManager.call(key, method, PySourceStore.envFor(site), args),
        method,
        onTimeout: _onCallTimeout,
        limitOverride:
            coldStart ? LocalSourceLimits.coldStartLimit : null,
      );
      if (resp == null) throw PyPluginException('引擎无响应');
      if (resp['success'] != true) {
        final err = resp['error']?.toString() ?? '未知错误';
        if (err.contains('unknown key')) PySourceStore.markSessionUnloaded();
        // 三类「瞬时拥挤」错误统一短退避重试一次（原只认 instance busy）：
        // · instance busy：写敏感方法撞实例锁（1.2.0 已降 3s 窗口）
        // · init resource busy：全场同时初始化撞 MAX_CONCURRENT_INITS=3
        // 上限（切源 + 首页并行场景常见，尤其中低端机）
        // · init timeout or failed：init 等待超时（等其它 init 让信号量）
        // 三者都是「过一会儿就能好」的引擎内排队态，直接抛给用户等于
        // 「切源报繁忙、要等提示过了才敢重试」（2026-10-17 用户实锤）
        if (err.contains('instance busy') ||
            err.contains('init resource busy') ||
            err.contains('init timeout or failed')) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          // 重试同样受档位限时，且超时走同一善后（原实现此路无超时罩——
          // 2026-10-17 统一补上；onTimeout 必须带，否则裸 TimeoutException
          // 绕过节流标记与实例逐出，该源会一直「繁忙」救不回）
          final retry = await LocalSourceLimits.run(
            PyPluginManager.call(key, method, PySourceStore.envFor(site), args),
            method,
            onTimeout: _onCallTimeout,
          );
          if (retry != null && retry['success'] == true) {
            final r = retry['result'];
            _traceReturned(method, traceSw, r);
            if (r is String) {
              return r.length > _bigResp
                  ? await compute(decodeResult, r)
                  : decodeResult(r);
            }
            return r is Map<String, dynamic> ? r : null;
          }
          throw PyPluginException('源忙：长任务执行中，请稍后重试');
        }
        // 脚本内容类失败（实例创建即抛：SyntaxError/缺 Spider 类等，红果漫剧
        // (hipy) 双 docstring 坏缓存实锤）+ 在线源 → 自动重下载一次再试：
        // 下发站修复后（fileHeaderManager 老版本写坏双 header 的场景）无需
        // 用户手动「检查更新」。仅 py-online 走此通道（本地源用户可自行改文件）；
        // 已确认坏脚本的源（hasScriptError）不再重复真下载——自愈重试轮
        // 引擎侧秒回即可（2026-10-14）
        if (isScriptContentError(err) &&
            site.sourceType == 'py-online' &&
            !PySourceStore.hasScriptError(site.key)) {
          final newKey = await PySourceStore.redownloadOnce(site);
          final retryResp = await PyPluginManager.call(
              newKey, method, PySourceStore.envFor(site), args);
          if (retryResp != null && retryResp['success'] == true) {
            final retryResult = retryResp['result'];
            _traceReturned(method, traceSw, retryResult);
            if (retryResult is String) {
              return retryResult.length > _bigResp
                  ? await compute(decodeResult, retryResult)
                  : decodeResult(retryResult);
            }
            return retryResult is Map<String, dynamic> ? retryResult : null;
          }
        }
        final friendly = _friendlyScriptError(err);
        // 确定性脚本错误会话缓存（2026-10-13「坏源第一时间反馈」）：重下载
        // 也失败/本地源 → 记入 ensureReady 前置短路——自愈链与用户重试都
        // 毫秒级秒错，不再 30s×N 苦等（本地源改文件后指纹失配自动解封）
        if (isScriptContentError(err)) {
          PySourceStore.markScriptError(site.key, friendly);
        }
        throw PyPluginException(friendly);
      }
      final result = resp['result'];
      _traceReturned(method, traceSw, result);
      if (result is String) {
        // manager 的 json2str 已转字符串：再解一层；大响应走 isolate（T13）
        return result.length > _bigResp
            ? await compute(decodeResult, result)
            : decodeResult(result);
      }
      return result is Map<String, dynamic> ? result : null;
    } catch (e) {
      DetailTrace.line(
          'call-throw', '$method ms=${traceSw.elapsedMilliseconds} $e');
      rethrow;
    } finally {
      if (sw != null) {
        // 空 args（homeVod 等）用 first 会抛 StateError: No element——
        // 已实锤：打点异常从 finally 逃逸炸掉整个 home 并行链
        final first = args.isEmpty ? '' : args.first;
        debugPrint('[PYTIME] $method($first) ${sw.elapsedMilliseconds}ms');
      }
    }
  }

  /// 脚本内容类失败特征（引擎 manager._create_spider 抛出后原样回传的
  /// error 文本）：实例创建即失败，重试无意义，唯一出路是换脚本文件。
  /// 2026-10-13 扩 ImportError/ModuleNotFoundError——TVBox/Chaquopy 系源
  /// `from java import jclass`（java 桥）等宿主环境缺失在本引擎恒失败，
  /// 同属确定性错误（重下载也救不了）
  static bool isScriptContentError(String err) {
    final lower = err.toLowerCase();
    return lower.contains('syntaxerror') ||
        lower.contains('from __future__') ||
        lower.contains('create spider failed') ||
        lower.contains("missing class 'spider'") ||
        lower.contains('indentationerror') ||
        lower.contains('invalid syntax') ||
        lower.contains('no module named') ||
        lower.contains('modulenotfounderror') ||
        lower.contains('importerror');
  }

  /// 错误文案转译：**原始 Python 异常保留**（诊断价值：哪个模块缺失/哪行
  /// 语法错，用户实测反馈泛化文案不如具体错误）+ 行动引导追加；长错误
  /// 截断防炸 toast/错误卡
  static String _friendlyScriptError(String err) {
    final brief = err.length > 300 ? '${err.substring(0, 300)}…' : err;
    if (err.contains("No module named 'java'")) {
      return '该源依赖 TVBox/Chaquopy 宿主（java 桥），本引擎环境不支持'
          '（$brief）';
    }
    if (isScriptContentError(err)) {
      return '源脚本无法运行：$brief\n'
          '在线源可到「我的」→ 源管理「检查更新」重新下载；'
          '本地源请更新脚本文件';
    }
    return err;
  }

  /// 源 proxy 调用（本地网关 /proxy 转发，docs/infra/LOCAL-PROXY-MCP-DESIGN.md §4.4）。
  /// 返回 TVBox 五元组 [status, contentType, content, headers?, toBytes?]。
  /// 不走 _invoke（六方法返回对象；proxy 返回数组，json2str 后需按 List 还原）。
  Future<List?> proxyRaw(
    Map<String, String> query,
    String envJson,
  ) async {
    // 繁忙冷却等待式（切源不必手等，见 _invoke 同款注释）
    await PyPluginManager.waitWhileBusy(site.key);
    final key = await PySourceStore.ensureReady(site);
    final resp = await LocalSourceLimits.run(
      PyPluginManager.call(key, 'proxy', envJson, [query]),
      'proxy',
      onTimeout: _onCallTimeout,
    );
    if (resp == null) throw PyPluginException('引擎无响应');
    if (resp['success'] != true) {
      final err = resp['error']?.toString() ?? '未知错误';
      if (err.contains('unknown key')) PySourceStore.markSessionUnloaded();
      throw PyPluginException(err);
    }
    final result = resp['result'];
    if (result is String && result.isNotEmpty) {
      // 大响应（MB 级 proxy 五元组）解析降载（PERF B1-2）
      final parsed = await JsonUtils.parseLarge(result);
      return parsed is List ? parsed : null;
    }
    return result is List ? result : null;
  }

  // ============ T4Client 同构六方法 ============  // ============ T4Client 同构六方法 ============

  /// 首页：homeContent(class+filters) + homeVideoContent(list)。
  /// 首次并行发起（T16：骨架等待 = max 而非 sum）；结果缓存 5min（T15，
  /// 命中零引擎调用，回看秒开）。
  Future<({List<T4Category> classes, Map<String, List<T4FilterGroup>> filters,
          List<T4Vod> list})?>
      home() async {
    final ck = PyResultCache.keyOf(site.key, 'home', ['1']);
    final hit = PyResultCache.get(ck, isHome: true);
    if (hit != null) {
      final rec = hit as ({List<T4Category> classes,
          Map<String, List<T4FilterGroup>> filters, List<T4Vod> list});
      // 拷贝出队：防调用方改动污染缓存
      return (
        classes: List<T4Category>.of(rec.classes),
        filters: rec.filters
            .map((k, v) => MapEntry(k, List<T4FilterGroup>.of(v))),
        list: List<T4Vod>.of(rec.list),
      );
    }
    final (content, vod) =
        await (_invoke('home', ['1']), _invoke('homeVod', const [])).wait;
    if (content == null) return null;
    final classes = (content['class'] as List? ?? [])
        .map((e) => T4Category.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
    final filters = <String, List<T4FilterGroup>>{};
    final rawFilters = content['filters'];
    if (rawFilters is Map) {
      rawFilters.forEach((tid, groups) {
        if (groups is List) {
          filters[tid.toString()] = groups
              .map((g) => T4FilterGroup.fromJson(Map<String, dynamic>.from(g as Map)))
              .toList();
        }
      });
    }
    final result = (
      classes: classes,
      filters: filters,
      list: _parseVodList(vod?['list']),
    );
    // 空结果不进缓存：上游偶发空/脚本损坏的空结果一旦落缓存（TTL 5min），
    // 自愈重拉全部撞脏缓存秒回空——空态固化（红果漫剧(hipy) 实锤）
    if (result.classes.isNotEmpty || result.list.isNotEmpty) {
      PyResultCache.put(site.key, ck, result);
    }
    // 拷贝出队：返回的 record 必须与缓存对象解耦。调用方拿到后会改动
    // （home_controller 把 classes 挂上 RxList，换源清场时 classes.clear()
    // 直接改的就是这份 list）——返回同一对象等于把缓存的 classes 也清了，
    // 之后 5min 内全部撞脏缓存 0ms 秒回空（2.1.29 缓存投毒实锤）。
    // 命中分支已拷贝，缺失分支同样拷贝，两路同口径。
    return (
      classes: List<T4Category>.of(result.classes),
      filters: result.filters
          .map((k, v) => MapEntry(k, List<T4FilterGroup>.of(v))),
      list: List<T4Vod>.of(result.list),
    );
  }

  /// 分类：extend 直接传对象（本地调用不走 HTTP，无需 base64）。
  /// 结果缓存（T15，60s TTL）命中零引擎调用；当前页返回后空闲预取
  /// 下一页进缓存——py 引擎的真实爬取耗时（数百 ms）被藏进用户浏览
  /// 当前页的时间窗，触底 loadMore 缓存命中秒开（消除 py 翻页体感延迟）。
  Future<T4Page> category({
    required String tid,
    int pg = 1,
    Map<String, String> ext = const {},
  }) async {
    final ck = PyResultCache.keyOf(site.key, 'category', [tid, pg, 1, ext]);
    final hit = PyResultCache.get(ck);
    if (hit is T4Page) {
      _prefetchNextPage(tid, pg, ext, hit);
      return T4Page(
          list: List.of(hit.list),
          page: hit.page,
          hasNext: hit.hasNext,
          style: hit.style);
    }
    final page = await _categoryRemote(tid, pg, ext);
    _prefetchNextPage(tid, pg, ext, page);
    return page;
  }

  /// 引擎真实拉取 + 落缓存。[prefetch]=预取链的调用，不再继续预取（每次
  /// 只预取 +1 页，防无限链式预取）
  Future<T4Page> _categoryRemote(
    String tid,
    int pg,
    Map<String, String> ext, {
    bool prefetch = false,
  }) async {
    final json = await _invoke('category', [tid, pg, 1, ext]);
    final list = _parseVodList(json?['list']);
    final page = T4Page(
      list: list,
      page: pg,
      hasNext: _resolveHasNext(json, list, pg),
      style: T4CardStyle.fromStyleJson(json?['style']),
    );
    // 空页仅在已到底（!hasNext，合法末页）时缓存；「空页+还有下一页」是
    // 上游异常信号，落缓存会把空态固化到自愈重拉（同 home 的脏缓存问题）
    if (page.list.isNotEmpty || !page.hasNext) {
      PyResultCache.put(site.key,
          PyResultCache.keyOf(site.key, 'category', [tid, pg, 1, ext]), page);
    }
    if (!prefetch) _prefetchNextPage(tid, pg, ext, page);
    // 拷贝出队：与缓存的 T4Page 解耦（同 home 的投毒问题，调用方改动
    // page.list 不再污染缓存；命中分支已拷贝，两路同口径）。
    return T4Page(
        list: List.of(page.list),
        page: page.page,
        hasNext: page.hasNext,
        style: page.style);
  }

  /// 空闲预取下一页：延迟 500ms（错开当前页渲染帧）后后台拉取；引擎忙
  /// 冷却期/已有缓存/无下一页时静默跳过，失败不影响任何调用方。
  /// 仅用户在 py 源设置里开启预取后生效（默认关，多一次引擎真实爬取）；
  /// 仅分类页（tid 非空）参与——推荐页翻页不走预取。
  void _prefetchNextPage(
    String tid,
    int pg,
    Map<String, String> ext,
    T4Page page,
  ) {
    if (!Pref.pyPrefetchEnabled || tid.isEmpty || !page.hasNext) return;
    unawaited(Future<void>.delayed(const Duration(milliseconds: 500), () async {
      try {
        final next = pg + 1;
        final ck =
            PyResultCache.keyOf(site.key, 'category', [tid, next, 1, ext]);
        if (PyResultCache.get(ck) != null) return;
        if (PyPluginManager.isEngineBusy(site.key)) return;
        await _categoryRemote(tid, next, ext, prefetch: true);
      } catch (_) {
        // 预取失败静默：真实 loadMore 时未命中缓存会正常拉取
      }
    }));
  }

  /// 详情：ids 按服务端语义 split 成数组再传（api.js: `query.ids.split(',')`，
  /// 源内 array[0] 取下标——传原样 str 会取到首字符，真机实锤）
  Future<T4Vod?> detail(String vodId) async {
    final json = await _invoke('detail', [vodId.split(',')]);
    final rawList = json?['list'];
    if (rawList is List) {
      for (final raw in rawList) {
        if (raw is Map && (raw['vod_id'] == null || raw['vod_id'] == '')) {
          raw['vod_id'] = vodId;
        }
      }
    }
    final list = _parseVodList(rawList);
    for (final vod in list) {
      if (vod.vodId == vodId) return vod;
    }
    return list.isEmpty ? null : list.first;
  }

  /// 搜索：quick 恒 0（quickSearch 站点开关只影响是否参与全局聚合）
  Future<T4Page> search(String keyword, {int pg = 1}) async {
    final json = await _invoke('search', [keyword, 0, pg]);
    final list = _parseVodList(json?['list']);
    return T4Page(list: list, page: pg, hasNext: _resolveHasNext(json, list, pg));
  }

  /// 播放：返回与 T4 playRaw 同构的原始 JSON（进既有 PlayResolver 管线）
  Future<Map<String, dynamic>?> playRaw({
    required String playUrl,
    String flag = '',
  }) {
    return _invoke('play', [flag, playUrl, const []]);
  }

  /// 源内动作透传（响应可能为对象或纯文本，同 T4Client.action 语义）
  Future<dynamic> action({required String action, String value = ''}) async {
    // 繁忙冷却等待式（切源不必手等，见 _invoke 同款注释）
    await PyPluginManager.waitWhileBusy(site.key);
    final key = await PySourceStore.ensureReady(site);
    final resp = await LocalSourceLimits.run(
      PyPluginManager.call(
          key, 'action', PySourceStore.envFor(site), [action, value]),
      'action',
      onTimeout: _onCallTimeout,
    );
    if (resp == null || resp['success'] != true) {
      throw PyPluginException(resp?['error']?.toString() ?? 'action 失败');
    }
    final result = resp['result'];
    if (result is String) {
      try {
        return JsonUtils.parse(result);
      } catch (_) {
        return result; // 纯文本（如「设置成功」toast）
      }
    }
    return result;
  }

  // ============ 内部 ============

  List<T4Vod> _parseVodList(dynamic raw) {
    if (raw is! List) return [];
    return raw
        .map((e) => T4Vod.fromJson(Map<String, dynamic>.from(e as Map)))
        .where((v) => v.isValid)
        .toList();
  }

  bool _resolveHasNext(Map<String, dynamic>? json, List<T4Vod> list, int pg) {
    if (json == null) return false;
    final pagecount = toIntOrNull(json['pagecount']) ?? toIntOrNull(json['totalPages']);
    if (pagecount != null) return pg < pagecount;
    if (list.isEmpty) return false;
    final total = toIntOrNull(json['total']) ?? toIntOrNull(json['recordcount']);
    final limit = toIntOrNull(json['limit']) ?? toIntOrNull(json['pagesize']);
    if (total != null && limit != null && limit > 0) return pg * limit < total;
    return true;
  }
}
