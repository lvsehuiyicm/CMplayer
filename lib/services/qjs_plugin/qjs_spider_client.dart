import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/qjs_plugin/qjs_engine_ipc.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show toIntOrNull;
import 'package:ds_player/utils/json_utils.dart';

/// QJS 源客户端：与 T4Client/PySpiderClient 六方法同构（对外返回同构
/// 结构，调用点无感，docs/plugin/QJS-PLUGIN-DESIGN.md §6.3）。
/// 实际执行在 QjsRunnerPool 的 worker isolate（Spider 协议名）。
class QjsSpiderClient {
  QjsSpiderClient(this.site);
  final T4Site site;

  /// 后端分派（进程隔离 §二 平台边界）：Android → :qjs 进程 IPC；
  /// 桌面 → 进程内 pool（冻结条款）。方法集同构，此处是唯一分叉点。
  final _pool = QjsRunnerPool.instance;
  QjsIpcSession get _ipc => QjsIpcSession.instance;

  /// IPC → 进程内 pool 的可回落分派：IPC 基础设施不可用时（模拟器 ABI
  /// 不匹配/引擎拉不起来）一次性降级到进程内，保证源始终可用。
  /// 「源自身报错」不触发降级（照常上抛）。
  Future<String> _dispatch(
    Future<String> Function() viaIpc,
    Future<String> Function() viaPool,
  ) async {
    if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) return viaPool();
    try {
      return await viaIpc();
    } on QjsIpcUnavailable catch (e) {
      QjsBackend.markIpcUnavailable('$e');
      return viaPool();
    }
  }

  Future<String> _home(bool filter) => _dispatch(
        () => _ipc.homeContent(site, filter),
        () => _pool.homeContent(site, filter),
      );
  Future<String> _homeVideo() => _dispatch(
        () => _ipc.homeVideoContent(site),
        () => _pool.homeVideoContent(site),
      );
  Future<String> _category(String tid, String pg, Map<String, String> ext) =>
      _dispatch(
        () => _ipc.categoryContent(site, tid, pg, true, ext),
        () => _pool.categoryContent(site, tid, pg, true, ext),
      );
  Future<String> _detail(List<String> ids) => _dispatch(
        () => _ipc.detailContent(site, ids),
        () => _pool.detailContent(site, ids),
      );
  Future<String> _search(String kw, String pg) => _dispatch(
        () => _ipc.searchContent(site, kw, false, pg),
        () => _pool.searchContent(site, kw, false, pg),
      );
  Future<String> _play(String flag, String url) => _dispatch(
        () => _ipc.playerContent(site, flag, url),
        () => _pool.playerContent(site, flag, url),
      );

  /// 预热（2.1.2）：拉起该源的 QJS worker（IPC 路拉起 :qjs 引擎进程 +
  /// 开会话；进程内路 spawn + init worker），不发任何爬虫调用。
  /// IPC 不可用时同 [_dispatch] 口径回落进程内；失败上抛由调用方静默。
  Future<void> warmup() async {
    if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) {
      await _pool.init(site);
      return;
    }
    try {
      await _ipc.open(site);
    } on QjsIpcUnavailable catch (e) {
      QjsBackend.markIpcUnavailable('$e');
      await _pool.init(site);
    }
  }

  /// 首页：home(filter) + homeVod() 并行，list 缺失时用 homeVod 补。
  Future<({List<T4Category> classes, Map<String, List<T4FilterGroup>> filters,
          List<T4Vod> list})>
      home() async {
    final homeJson = await _invokeMap(() => _home(true));
    final classes = (homeJson?['class'] as List? ?? [])
        .map((e) => T4Category.fromJson(Map<String, dynamic>.from(e)))
        .toList();
    final filters = <String, List<T4FilterGroup>>{};
    final rawFilters = homeJson?['filters'];
    if (rawFilters is Map) {
      rawFilters.forEach((tid, groups) {
        if (groups is List) {
          filters[tid.toString()] = groups
              .map((g) => T4FilterGroup.fromJson(Map<String, dynamic>.from(g)))
              .toList();
        }
      });
    }
    var list = _parseVodList(homeJson?['list']);
    if (list.isEmpty) {
      final vodJson = await _invokeMap(_homeVideo);
      list = _parseVodList(vodJson?['list']);
    }
    return (classes: classes, filters: filters, list: list);
  }

  Future<T4Page> category({
    required String tid,
    int pg = 1,
    Map<String, String> ext = const {},
  }) async {
    final json = await _invokeMap(
        () => _category(tid, '$pg', ext));
    final list = _parseVodList(json?['list']);
    final hasNext = _resolveHasNext(json, list, pg);
    return T4Page(
      list: list,
      page: pg,
      hasNext: hasNext,
      style: T4CardStyle.fromStyleJson(json?['style']),
    );
  }

  Future<T4Vod?> detail(String vodId) async {
    final json = await _invokeMap(() => _detail([vodId]));
    final list = _parseVodList(json?['list']);
    for (final vod in list) {
      if (vod.vodId == vodId) return vod;
    }
    return list.isEmpty ? null : list.first;
  }

  Future<T4Page> search(String keyword, {int pg = 1}) async {
    final json =
        await _invokeMap(() => _search(keyword, '$pg'));
    final list = _parseVodList(json?['list']);
    return T4Page(list: list, page: pg, hasNext: _resolveHasNext(json, list, pg));
  }

  /// 播放：playerContent 原始 JSON 直接进 PlayResolver 管线（TVBox 形态，
  /// hipy py 源同血统——parse/playUrl/url/header 字段）。
  Future<Map<String, dynamic>?> playRaw({
    required String playUrl,
    String flag = '',
  }) =>
      _invokeMap(() => _play(flag, playUrl));

  /// 代理请求（网关 /proxy 转发，docs/infra/LOCAL-PROXY-MCP-DESIGN.md §4.3）。
  /// 返回 [status, contentType, body, headers?] 四元组。
  Future<List?> proxyLocal(Map<String, String> params) async {
    if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) {
      return _pool.proxyLocal(site, params);
    }
    try {
      return await _ipc.proxyLocal(site, params);
    } on QjsIpcUnavailable catch (e) {
      QjsBackend.markIpcUnavailable('$e');
      return _pool.proxyLocal(site, params);
    }
  }

  /// 源内动作（T4Client.action 的 qjs 分支）：走 action 档位。
  Future<String?> action(String action) async {
    if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) {
      return _pool.action(site, action);
    }
    try {
      return await _ipc.action(site, action);
    } on QjsIpcUnavailable catch (e) {
      QjsBackend.markIpcUnavailable('$e');
      return _pool.action(site, action);
    }
  }

  // ============ 内部 ============

  Future<Map<String, dynamic>?> _invokeMap(
      Future<String> Function() fn) async {
    final raw = await fn();
    if (raw.isEmpty) return null;
    return JsonUtils.parseMap(raw);
  }

  List<T4Vod> _parseVodList(dynamic raw) {
    if (raw is! List) return [];
    return raw
        .map((e) =>
            T4Vod.fromJson(Map<String, dynamic>.from(e as Map)))
        .where((v) => v.isValid)
        .toList();
  }

  bool _resolveHasNext(Map<String, dynamic>? json, List<T4Vod> list, int pg) {
    if (json == null) return false;
    final pagecount =
        toIntOrNull(json['pagecount']) ?? toIntOrNull(json['totalPages']);
    if (pagecount != null) return pg < pagecount;
    if (list.isEmpty) return false;
    final limit = toIntOrNull(json['limit']) ?? toIntOrNull(json['pagesize']);
    final total = toIntOrNull(json['total']);
    if (limit != null && limit > 0 && total != null) return pg * limit < total;
    return true;
  }
}
