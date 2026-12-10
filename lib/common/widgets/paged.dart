import 'dart:async';

import 'package:flutter/foundation.dart' show protected;
import 'package:flutter/widgets.dart'
    show Axis, OverscrollNotification, ScrollEndNotification,
    ScrollNotification, ScrollStartNotification, ScrollUpdateNotification;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

import 'package:ds_player/models/t4/t4.dart' show T4CardStyle;

/// 一页数据的结果（fetchPage 的返回值）
class PagedResult<T> {
  final List<T> items;

  /// 源侧的 hasNext 哨兵（no_data 过滤后由 t4_client 归一）
  final bool hasNext;

  /// 本页生效的卡片样式（蜘蛛 style/land 标记，见 T4CardStyle）；
  /// null = 没声明，渲染走默认海报网格
  final T4CardStyle? cardStyle;
  const PagedResult(this.items, {this.hasNext = false, this.cardStyle});
}

/// 分页列表控制器的最小基座：loading/error/list/hasNext + loadFirst/loadMore。
///
/// 子类只需实现 [fetchPage]；推荐/缓存叠加等特殊首屏逻辑在 fetchPage(1) 内组合。
/// 列表项去重默认用 [keyOf]（默认恒等），T4Vod 等有稳定 id 的类型请覆写。
// T 显式上界 Object：getx fork 导出的符号可能遮蔽 core 类型，显式上界避免解析歧义
abstract class PagedController<T extends Object> extends GetxController {
  final loading = true.obs;
  final error = ''.obs;
  final list = <T>[].obs;

  /// 当前列表生效的卡片样式（fetchPage 随 PagedResult 带回）；
  /// 网格据此决定横卡排版，null = 默认海报网格
  final cardStyle = Rxn<T4CardStyle>();

  bool hasNext = false;
  bool _loadingMore = false;
  int _page = 1;

  /// 触底加载状态：0 空闲 / 1 加载中 / 2 失败（失败可点 footer 重试，分页不判死）
  final loadMoreState = 0.obs;

  /// 切分类/筛选/换语境成功后的回顶信号（自增；视图层监听后 animateTo(0)，
  /// 避免新内容落在旧滚动位置）。原在 CategoryFilter 基座，回顶是分页基座
  /// 语义，上提供 PagedVodScrollView 等通用视图消费
  final scrollResetSignal = 0.obs;

  /// 首屏加载失败是否直接空白、不置 error（2.1.30，首页覆写为 true）：
  /// 源坏了（文件丢了/蜘蛛报错）整页报错会把顶栏接口行 +「切换」一起盖掉，
  /// 用户没法自己切源；直接空白出空态，顶栏留着他自己切源，不自动切源、
  /// 不拿别的内容顶替。precheck（没配首页源）不受影响，仍走 error 提示。
  bool get blankOnLoadFailure => false;

  // ===== 冷启动自愈退避（R3-1 收敛，2026-10-02）=====
  // home/vod 两份手写的 3/6/12s 退避同源归一（原两处靠注释互相同步口径）：
  // 成功即复位 [resetBootHeal]；用户驱动的重试窗口（切 tab 补拉等）也应复位。

  int _bootRetry = 0;

  /// 取当前轮退避延迟并推进计数（3s → 6s → 12s）
  @protected
  Duration bootHealDelay() {
    final d = Duration(seconds: 3 * (1 << _bootRetry));
    _bootRetry++;
    return d;
  }

  /// 自愈计数复位（拉取成功 / 用户驱动重试时）
  @protected
  void resetBootHeal() => _bootRetry = 0;

  /// 退避窗口是否已耗尽（3 轮后落终态，保持可手点重试）
  @protected
  bool get bootHealExhausted => _bootRetry >= 3;

  /// 该错误是否值得自愈重试（2026-10-15 真机实锤：dr3 源 homeVod 10s 超时
  /// 被当成「服务未就绪」退避重试 3 轮，界面白等 ~60s 才出错误）。
  ///
  /// 自愈只为「本地服务冷启动窗口」设计：连接被拒/服务未就绪/成功但全空
  ///（调用方抛 StateError 标记）。源执行超时、源 JS 报错、引擎错误是确定
  /// 性失败——重试同样结果，必须立即落错误态让用户看到。
  @protected
  bool isBootTransient(Object e) {
    if (e is StateError) return true; // 「home 空」等未就绪标记
    final s = e.toString();
    return s.contains('未就绪') ||
        s.contains('Connection refused') ||
        s.contains('SocketException') ||
        s.contains('connection error');
  }

  PagedController();

  /// 首屏前置校验：返回非 null 提示文案时直接显示为错误，不发起请求
  String? precheck() => null;

  /// 拉取第 [page] 页。page == 1 表示首屏/刷新。
  Future<PagedResult<T>> fetchPage(int page);

  /// 触发 onInit 时的首屏加载；子类可覆写（如先拉源信息再 reload）。
  @override
  void onInit() {
    super.onInit();
    loadFirst();
  }

  Future<void> loadFirst() => reload();

  /// 首屏补齐阈值：不足此数自动尝试翻页（一屏 3×3）
  static const int minFirstScreen = 9;

  /// 单次补齐最多自动翻的页数（防脏源每页仅 1 条且恒有 hasNext 的慢速放血）
  static const int _maxAutoFillPages = 6;

  /// 首屏补齐开关（子类可覆写关闭；测试控制器用）
  bool get autoFillOnFirstScreen => true;

  bool _autoFilling = false;

  /// 请求代数：切分类/筛选/换源触发新 reload 时自增，慢的旧响应回来
  /// 比对不匹配即丢弃——否则旧响应会覆盖新列表（快速连点分类竞态）
  int _reloadSeq = 0;

  /// 刷新到第 1 页；失败置 error（UI 显示重试）。
  Future<void> reload() async {
    final hint = precheck();
    if (hint != null) {
      loading.value = false;
      error.value = hint;
      return;
    }
    final seq = ++_reloadSeq;
    loading.value = true;
    error.value = '';
    loadMoreState.value = 0;
    try {
      final res = await fetchPage(1);
      if (seq != _reloadSeq) return;
      // 拷贝为可增长列表：RxList.value 持有传入列表本身，而空结果常用
      // `const PagedResult([])`（unmodifiable）——直接持有后任何 clear/add
      // 抛 "Cannot change the length of an unmodifiable list"（换源清场/
      // 翻页即炸，2026-10-15 真机实锤）。此处是 list 的唯一写入点，收口防呆
      list.value = List<T>.of(res.items);
      hasNext = res.hasNext;
      cardStyle.value = res.cardStyle;
      _page = 1;
      loading.value = false;
    } catch (e) {
      if (seq != _reloadSeq) return;
      loading.value = false;
      if (blankOnLoadFailure) {
        // 源坏了直接空白（2.1.30）：不置 error，列表清掉出空态，顶栏接口行
        // +「切换」留着用户自己切源；不自动切源、不拿别的内容顶替。
        error.value = '';
        list.clear();
      } else {
        error.value = '加载失败：$e';
      }
      return;
    }
    await _autoFillIfNeeded(seq);
  }

  /// 首屏补齐：结果不足一屏时自动连续翻页，直到凑满 [minFirstScreen] 或
  /// 真的没数据（no_data/空页/重复页判底）为止。设置中心等小分类源天然
  /// 只有几条，由 hasNext 终止自然停下。翻页失败即停（footer 可手动重试）。
  /// [seq] 为发起本次补齐的 reload 代数，期间再触发 reload 则中止补齐。
  Future<void> _autoFillIfNeeded(int seq) async {
    if (_autoFilling || !autoFillOnFirstScreen) return;
    _autoFilling = true;
    var pages = 0;
    try {
      while (!isClosed &&
          seq == _reloadSeq &&
          list.length < minFirstScreen &&
          hasNext &&
          pages < _maxAutoFillPages) {
        final before = list.length;
        await loadMore(expectedSeq: seq);
        // 失败（置 2）、代数过期或零进展：停止补齐，避免死循环请求
        if (seq != _reloadSeq ||
            loadMoreState.value == 2 ||
            list.length == before) {
          break;
        }
        pages++;
      }
    } finally {
      _autoFilling = false;
    }
  }

  /// 触底加载下一页。脏源自防御（docs/ui/VOD-PAGING-DESIGN.md）：
  /// - 空页 / 新页零新增（重复页、恒回第一页）→ 判定翻页到底；
  /// - 失败不再判死：置 [loadMoreState]=2，由 footer 重试恢复，已加载内容保持。
  /// [expectedSeq] 供补齐循环校验代数（null = 用户触底触发，不校验）。
  Future<void> loadMore({int? expectedSeq}) async {
    // 失败态（2）也拦：LoadMoreGate 在空/短列表恒触底（maxScrollExtent≈0），
    // 失败后放行自动触发就是无限循环（2026-09-25 真机搜索 932 连呼实锤）；
    // 恢复只走 [retryLoadMore] 显式复位
    if (_loadingMore ||
        !hasNext ||
        loading.value ||
        loadMoreState.value != 0) {
      return;
    }
    _loadingMore = true;
    loadMoreState.value = 1;
    try {
      final res = await fetchPage(_page + 1);
      // fetchPage await 期间可能已切分类/筛选（代数过期）：丢弃，不污染新列表
      if (expectedSeq != null && _reloadSeq != expectedSeq) return;
      if (res.items.isEmpty) {
        hasNext = false;
        loadMoreState.value = 0;
        return;
      }
      final known = list.map(keyOf).toSet();
      final fresh = res.items.where((e) => !known.contains(keyOf(e))).toList();
      if (fresh.isEmpty) {
        // 新页零新增 = 脏源重复页：视为翻页到底（不 _page++，保持位置可诊断）
        hasNext = false;
        loadMoreState.value = 0;
        return;
      }
      list.addAll(fresh);
      hasNext = res.hasNext;
      if (res.cardStyle != null) cardStyle.value = res.cardStyle;
      _page++;
      loadMoreState.value = 0;
    } catch (_) {
      if (expectedSeq != null && _reloadSeq != expectedSeq) return;
      loadMoreState.value = 2;
    } finally {
      _loadingMore = false;
    }
  }

  /// footer「加载失败，点击重试」入口：显式复位失败态后重试。
  /// [loadMore] 对失败态一律 no-op（防 gate 自动触发无限循环），恢复只走这里。
  Future<void> retryLoadMore() async {
    if (loadMoreState.value != 2) return;
    loadMoreState.value = 0;
    await loadMore();
  }

  /// 列表项去重键
  Object keyOf(T item) => item;
}

/// 底部越界提示：分页已尽（[atEnd] 返回 true）时用户在底部继续上滑，
/// toast「没有更多了」——footer 文案不明显，用提示明确告知（2026-09-10）。
/// Android Clamping 物理越界不产生 OverscrollNotification，用「接近底部 +
/// 上滑 delta」判定；3 秒节流防连续帧刷屏。
class ScrollEndHint {
  ScrollEndHint(this.atEnd);

  final bool Function() atEnd;
  DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);

  void check(ScrollNotification n) {
    final m = n.metrics;
    // 到底后继续拖/惯性越界：Clamping 物理把 pixels 钉在 max（scrollDelta=0），
    // 被拒绝的增量以 OverscrollNotification 报出（overscroll>0 = 尝试越过
    // 底部继续看更多，与 Android glow 光晕同源）；普通 ScrollUpdate 带
    // delta>0 触底作兜底（Bouncing 等物理）
    final double over;
    if (n is OverscrollNotification) {
      over = n.overscroll;
    } else if (n is ScrollUpdateNotification) {
      final d = n.scrollDelta;
      if (d == null || d <= 0) return;
      over = d;
    } else {
      return;
    }
    if (over <= 0 || m.maxScrollExtent <= 0) return;
    if (m.pixels < m.maxScrollExtent - 40) return;
    if (!atEnd()) return;
    final now = DateTime.now();
    if (now.difference(_last) < const Duration(seconds: 3)) return;
    _last = now;
    SmartDialog.showToast('没有更多了');
  }
}

/// 触底加载闸门：距底部 600px 内触发；滚动进行中（拖动/惯性）挂起，
/// 停稳 300ms 后再发（docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T17 滚动错峰：
/// 引擎 CPU 重活与图片解码错峰，请求只在停稳后出现）。
///
/// 用法：`NotificationListener(onNotification: gate.onNotification, child: …)`
class LoadMoreGate {
  LoadMoreGate(this.onLoadMore, {this.endHint});

  final Future<void> Function() onLoadMore;

  /// 分页已尽提示（null = 不提示）
  final ScrollEndHint? endHint;

  Timer? _timer;
  bool _pending = false;

  /// 手势授权（2026-09-25 定稿）：ScrollStart（用户拖动/惯性起手）置位，
  /// 触发翻页时消耗。没有授权的触底（布局更新/回弹/嵌套滚动等非手势
  /// 通知）一律不翻——一次手势最多触发一次翻页，这是防「翻页成功→列表
  /// 更新通知又触底→自续翻页」死循环的根闸（真机自动翻 50 页实锤）。
  /// 短结果列表（不满一屏）也走同一条授权链：用户在短列表里滑动同样
  /// 产生 ScrollStart，翻页能力不受列表长度影响。
  bool _armed = false;

  bool onNotification(ScrollNotification n) {
    // 只认竖直滚动：横向滚动视图（跑马灯等）的通知冒泡到闸门会以
    // 33ms 节奏持续满足触底+授权并无限重置 300ms 防抖 Timer，loadMore
    // 永不到期（2026-09-26 真机点播翻页死锁定案：跑马灯修复后每帧
    // jumpTo 三连通知洪流）。翻页语义只属于纵向列表。
    if (n.metrics.axis != Axis.vertical) return false;
    endHint?.check(n);
    if (n is ScrollEndNotification) {
      if (_pending && _armed) {
        _pending = false;
        _armed = false;
        _schedule();
      }
      return false;
    }
    if (n is ScrollStartNotification) {
      _armed = true;
    }
    if (n is ScrollStartNotification || n is ScrollUpdateNotification) {
      if (n.metrics.pixels > n.metrics.maxScrollExtent - 600) {
        _pending = true;
      }
    }
    return false;
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 300), onLoadMore);
  }

  void dispose() => _timer?.cancel();
}
