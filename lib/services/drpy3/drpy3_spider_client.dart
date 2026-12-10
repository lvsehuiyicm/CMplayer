import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show toIntOrNull;
import 'package:ds_player/services/drpy3/drpy3_host.dart';
import 'package:ds_player/services/drpy3/drpy3_service.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:flutter/foundation.dart' show debugPrint;

/// drpy3 源客户端：与 T4Client/QjsSpiderClient 六方法同构（对外返回同构结构，
/// 调用点无感）。实际执行在本体进程内 QJS 引擎（qjs_ultra，原 fjs 版换核；
/// Drpy3Service 单例宿主，
/// Rust 执行器跑 JS，异步 Promise 桥）。
///
/// 源装载：api 是文件路径（drpy3-local）或脚本 URL（drpy3-online），首次调用
/// 时读/拉源码 loadSource + init（胶水按 key 注册实例；同 key 重复 load =
/// 替换实例，即源热更路径——文件变化后调 [invalidate]）。
class Drpy3SpiderClient {
  Drpy3SpiderClient(this.site);
  final T4Site site;

  /// 源文件变化后强制下次重载（本地源热更）：销毁该源 runtime，下次
  /// _ensureLoaded 按装载判定自然重装。
  ///
  /// 与在途装载互斥（2026-10-15 真机实锤）：启动扫描对每个本地源发
  /// invalidate，与首页对同源的首次 load 并发——load 刚装完即被 evict
  /// 销毁，紧接的 init/home 报「源未装载」、首页卡加载。在途 load 读的
  /// 就是磁盘最新文件，无需再销毁；未装载的源同理（下次 load 自然重建）。
  static Future<void> invalidate(String key) async {
    if (_loading.containsKey(key)) return;
    if (!Drpy3Service.isLoaded(key)) return;
    await Drpy3Service.evict(key);
  }

  /// 在途装载（按源 key 合流，跨 client 实例共享）：同源并发两次 load
  /// 时第二次会 retire 第一次刚建的引擎再新建，第一路的 init/home 落在
  /// 尚未装载的新引擎上报「源未装载」（2026-10-15 IPC 模式真机实锤——
  /// 跨进程往返放大了该竞态窗口）。
  static final _loading = <String, Future<void>>{};

  Future<void> _ensureLoaded() {
    if (Drpy3Service.isLoaded(site.key)) return Future.value();
    final key = site.key;
    // ⚠️ 回调必须块体：箭头体会把 remove 返回的「本 Future」交给
    // whenComplete 等待 = 自己等自己，永不完成（2026-10-15 真机实锤首页永久转圈）
    return _loading[key] ??= _load().whenComplete(() {
      _loading.remove(key);
    });
  }

  Future<void> _load() async {
    final code = await _readSource();
    await Drpy3Service.loadSource(code, site.key,
        extend: site.ext.isEmpty ? null : site.ext,
        localDir: site.sourceType == 'drpy3-local'
            ? File(site.api).parent.path
            : null);
    try {
      await Drpy3Service.call(site.key, 'init', ['']);
    } catch (e) {
      // init 可选环节：失败不阻断（登录/取 token 类副作用源自行容错）
      debugPrint('[drpy3] ${site.key} init 失败（忽略）: $e');
    }
  }

  Future<String> _readSource() async {
    if (site.sourceType == 'drpy3-local') {
      return File(site.api).readAsString();
    }
    // drpy3-online：api = 脚本 URL（file:// 配置源经网关 /file 代理转 http，
    // FILE-PROXY §C11——req 桥只认 http）。req 出错不抛（返回 headers.error），
    // 此处把空内容转成显式异常供上层错误态呈现
    final res =
        await Drpy3IoHandlers().req(LocalGatewayPort.gatewayUrlOf(site.api), const {});
    final content = res['content'];
    if (content is! String || content.isEmpty) {
      final err = (res['headers'] as Map?)?['error'] ?? 'HTTP 无内容';
      throw StateError('drpy3 源脚本拉取失败: $err');
    }
    return content;
  }

  /// 首页：home + homeVod（list 缺失时补），与 QjsSpiderClient 同构。
  Future<({List<T4Category> classes, Map<String, List<T4FilterGroup>> filters,
          List<T4Vod> list})>
      home() async {
    await _ensureLoaded();
    final homeJson = await Drpy3Service.call(site.key, 'home', ['']);
    final classes = (homeJson['class'] as List? ?? [])
        .map((e) => T4Category.fromJson(Map<String, dynamic>.from(e)))
        .toList();
    final filters = <String, List<T4FilterGroup>>{};
    final rawFilters = homeJson['filters'];
    if (rawFilters is Map) {
      rawFilters.forEach((tid, groups) {
        if (groups is List) {
          filters[tid.toString()] = groups
              .map((g) => T4FilterGroup.fromJson(Map<String, dynamic>.from(g)))
              .toList();
        }
      });
    }
    var list = _parseVodList(homeJson['list']);
    if (list.isEmpty) {
      // homeVod 是推荐补充：失败（超时/源报错）不连坐已拿到的分类——
      // 此前整个 home 抛错，分类可用的源也落错误页（玩物_dr3 实锤）
      try {
        final vodJson =
            await Drpy3Service.call(site.key, 'homeVod', ['']);
        list = _parseVodList(vodJson['list']);
      } catch (e) {
        if (classes.isEmpty) rethrow; // 分类也没有：保持失败语义
        debugPrint('[drpy3] ${site.key} homeVod 失败（保留分类）: $e');
      }
    }
    return (classes: classes, filters: filters, list: list);
  }

  Future<T4Page> category({
    required String tid,
    int pg = 1,
    Map<String, String> ext = const {},
  }) async {
    await _ensureLoaded();
    final json = await Drpy3Service.call(
        site.key, 'category', [tid, pg, true, ext]);
    final list = _parseVodList(json['list']);
    return T4Page(
      list: list,
      page: pg,
      hasNext: _resolveHasNext(json, list, pg),
      style: T4CardStyle.fromStyleJson(json['style']),
    );
  }

  Future<T4Vod?> detail(String vodId) async {
    await _ensureLoaded();
    final json = await Drpy3Service.call(site.key, 'detail', [vodId]);
    final list = _parseVodList(json['list']);
    for (final vod in list) {
      if (vod.vodId == vodId) return vod;
    }
    return list.isEmpty ? null : list.first;
  }

  Future<T4Page> search(String keyword, {int pg = 1}) async {
    await _ensureLoaded();
    final json =
        await Drpy3Service.call(site.key, 'search', [keyword, false, pg]);
    final list = _parseVodList(json['list']);
    return T4Page(list: list, page: pg, hasNext: _resolveHasNext(json, list, pg));
  }

  /// 源内动作（vod_tag=action 条目 → T4Client.action 分发）：调源 action
  /// 钩子，返回原样——纯文本 = 壳子 toast（ToastResult），结构化对象 =
  /// dispatchActionResult 继续分发。走 callDynamic（返回值非 Map 契约）。
  Future<dynamic> action(String action, {String value = ''}) async {
    await _ensureLoaded();
    return Drpy3Service.callDynamic(site.key, 'action', [action, value]);
  }

  /// 播放：play 原始 JSON 直接进 PlayResolver 管线（TVBox 形态 parse/jx/url/header）。
  Future<Map<String, dynamic>?> playRaw({
    required String playUrl,
    String flag = '',
  }) async {
    await _ensureLoaded();
    return Drpy3Service.call(site.key, 'play', [flag, playUrl, <String>[]]);
  }

  /// 本地代理（网关 /proxy 转发，docs/infra/LOCAL-PROXY-MCP-DESIGN.md §4.3）。
  /// 返回源 proxy 钩子五元组 [status, contentType, body, headers?, toBytes?]。
  Future<List?> proxyLocal(Map<String, String> params) async {
    await _ensureLoaded();
    final r = await Drpy3Service.callDynamic(site.key, 'proxy', [params]);
    return r is List ? r : null;
  }

  // ============ 内部 ============

  List<T4Vod> _parseVodList(dynamic raw) {
    if (raw is! List) return [];
    return raw
        .map((e) =>
            T4Vod.fromJson(Map<String, dynamic>.from(e as Map)))
        .where((v) => v.isValid)
        .toList();
  }

  bool _resolveHasNext(Map<String, dynamic> json, List<T4Vod> list, int pg) {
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
