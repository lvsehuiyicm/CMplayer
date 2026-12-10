import 'package:ds_player/models/common/custom_tab.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/shared/category_filter.dart';
import 'package:ds_player/common/widgets/paged.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/py_plugin/py_result_cache.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:get/get.dart';

/// 点播页控制器：推荐（home 缓存）/ 分类（ac=category）+ 筛选 ext + 片内搜索 + 换源。
/// 分类/筛选/回顶/chips 映射机制由 [CategoryFilter] 基座承载（原逐字重复上提）
class VodController extends PagedController<T4Vod>
    with CategoryFilter<T4Vod> {

  static VodController get to => Get.find();

  /// [scope] 非空 = 特化 tab 实例（Get.put 带 tag `custom-tab:<id>`，互不
  /// 污染全局单例；docs/ui/CUSTOM-NAV-TAB-DESIGN.md §三）。null = 现状全局。
  VodController({this.scope});

  /// 特化 tab 作用域配置
  final CustomTabConfig? scope;

  /// 作用域当前源 Rx：null scope 走全局 current（现状）；特化走 tab 级
  /// 作用域（scopedRx，源列表变化时由 ShellController 驱动 revalidate 自愈）
  Rxn<T4Site> get _siteRx => scope == null
      ? SiteController.to.current
      : SiteController.to.scopedRx(scope!.id, cfg: scope);

  /// 当前生效源（全局或 tab 作用域）
  T4Site? get currentSite => _siteRx.value;

  /// 当前 tab：0=推荐，i>0 = classes[i-1]（响应式，驱动分类 chips 高亮）
  final tabIndex = 0.obs;

  /// 当前分类 tid（空 = 推荐模式）
  final currentTid = ''.obs;

  // 推荐缓存（home 接口结果），推荐 tab 以它打底，再叠加 category(tid='') 翻页
  final _homeList = <T4Vod>[];

  T4Client? _client;

  T4Client get client =>
      _client ??= T4Client(currentSite ?? T4Site(key: '', name: '', api: ''));

  @override
  String? precheck() {
    if (currentSite != null) return null;
    return scope == null
        ? '请先在「我的 → 源管理」配置 T4 站点'
        : '该标签页暂无命中源，可在「设置 → 外观 → 自定义标签页」调整条件';
  }

  @override
  void onInit() {
    super.onInit();
    ever<T4Site?>(_siteRx, (_) => _onSiteChanged());
  }

  @override
  Future<void> loadFirst() => _initFromSite();

  @override
  Future<void> reload() async {
    // 数据重置场景（切分类/切筛选/下拉刷新）强制 py/jar 结果缓存过期重拉
    // （docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T15 失效路径；jar 复用
    // 同一 PyResultCache）
    final cur = currentSite;
    if (cur != null && (cur.isPy || cur.isJar)) PyResultCache.invalidate(cur.key);
    await super.reload();
    // 分类重建补漏（2026-09-20 冷启动竞态实锤）：翻页链不重建 classes——
    // 首拉失败后用户下拉刷新，推荐数据（category(tid='')）能出来但分类
    // 永远空。classes 空（含全空态）就补拉 home 重建分类与推荐打底——
    // 条件不能限定 list.isNotEmpty：服务源启动竞态的全空态（分类/推荐
    // 双空）正是最需要补拉的场景（长按源名/下拉刷新此前因此无效）
    if (tabIndex.value == 0 && classes.isEmpty) {
      try {
        final res = await client.home();
        if (res == null) return;
        classes.value = res.classes;
        _homeList
          ..clear()
          ..addAll(res.list);
        filterCache.clear();
        for (final c in classes) {
          filterCache[c.typeId] = res.filters[c.typeId] ?? [];
        }
        resetBootHeal(); // 分类重建成功 = 服务已就绪，复位自愈计数
        error.value = ''; // 补拉成功清掉残留错误文案（空态自愈路径）
        // 补拉后分类仍空 = 源本就无分类（纯 home/action 源，如河南电视
        // 代理只出「复制代理地址」卡片）：「classes 空即补拉」条件此时恒
        // 真，再递归 reload 即与自身自激成无限循环（home+homeVod 30ms 级
        // 连呼、footer「没有更多了」高频闪动，2026-10-17 真机实锤）——
        // 只有分类真的重建出来才递归重载
        if (classes.isNotEmpty) {
          await reload();
        } else if (res.list.isNotEmpty) {
          // 无分类源兜底：补到的 home 列表即最终数据，直接铺上（不递归）。
          // 翻页无意义，hasNext 收口；补到空则保持现状不动（避免清空闪屏）
          T4ImageCache.prefetchPosters(res.list.map((v) => v.vodPic));
          list.value = List<T4Vod>.of(res.list);
          hasNext = false;
          loading.value = false;
        }
      } catch (_) {}
    }
  }

  Future<void> _onSiteChanged() async {
    _client = null;
    _homeList.clear();
    // 换源即进入整体加载态（home 拉取的 1-3 秒内）：
    // 网格立即出骨架、分类行走骨架胶囊、源名行小字亮「正在加载…」，
    // 杜绝「新源名 + 旧源卡片」的错位窗口
    loading.value = true;
    error.value = '';
    resetCategoryContext();
    await _initFromSite();
  }

  /// 加载代际号：换源/重载会使在飞旧链过期——多条加载链并发（loadFirst/
  /// ever(current) 触发/自愈递归）时旧链的空结果晚到会覆盖新链的成功数据
  /// （「换源再换回来还是坏」的实锤根因），所有写状态前必须校验。
  /// 冷启动自愈退避（原 2026-09-20 手写 3/6/12s）已收敛基座
  /// bootHealDelay/resetBootHeal（R3-1）
  int _siteSeq = 0;

  Future<void> _initFromSite() async {
    final hint = precheck();
    if (hint != null) {
      loading.value = false;
      error.value = hint;
      return;
    }
    final seq = ++_siteSeq;
    // 换源 = 放弃旧源：清 py 引擎繁忙标记（2026-10-17 用户实锤「切到新源报
    // 引擎繁忙、要等提示过去才敢重试」）——慢源超时会给该源打 2s 冷却，
    // 换源是明确意图，旧源过载不该妨碍用户立刻判断新源能否用/快不快。
    // PyPluginManager 是静态类（无 Get 注册），直接调
    PyPluginManager.clearBusy();
    // 换源 = 新语境：旧源的 tab/tid/筛选对新源无意义（拿旧 tid 请求新源
    // 只会空数据/错数据），一律重置回推荐模式
    tabIndex.value = 0;
    currentTid.value = '';
    filterSelection.clear();
    try {
      final res = await client.home();
      if (seq != _siteSeq) return; // 过期链：已有更新的加载接管，整体丢弃
      // drpyS 类服务源「TCP 就绪但源模块未加载」的窗口内 home 不抛错而是
      // 返回空（分类0·推荐0条，I 级日志实锤）——空结果与异常同权走自愈，
      // 否则空态固化且自愈链断裂（换源/刷新全救不回来的根因）
      if (res == null || (res.classes.isEmpty && res.list.isEmpty)) {
        throw StateError('服务未就绪（home 空）');
      }
      classes.value = res.classes;
      _homeList
        ..clear()
        ..addAll(res.list);
      filterCache.clear();
      for (final c in classes) {
        filterCache[c.typeId] = res.filters[c.typeId] ?? [];
      }
      resetBootHeal();
      error.value = '';
      await reload();
      if (seq != _siteSeq) return;
      // 推荐无内容兜底：部分源 home 推荐为空但分类可用 → 隐藏「推荐」chip
      // 并自动落第一个分类（仅在仍停留推荐 tab 时；推荐有内容则复位标记）
      if (tabIndex.value == 0) {
        // 推荐拉取失败（超时/源报错）≠ 推荐无内容：不再自动落第一个分类
        // 二次请求（同源同病再等一轮超时，玩物_dr3 实锤 10s→20s），直接
        // 展示错误态由用户重试或手点分类
        recommendHidden.value =
            list.isEmpty && classes.isNotEmpty && error.value.isEmpty;
        if (recommendHidden.value) await switchTab(1);
      }
    } catch (e) {
      if (seq != _siteSeq) return;
      // 冷启动竞态自愈：点播页常驻于 IndexedStack，loadFirst 在启动瞬间
      //（服务 autoStart 未完成）即失败并缓存错误态。后台静默退避重试
      // 3s/6s/12s，成功自动恢复。自愈在途保持加载态并清错（2026-09-29
      // 用户拍板骨架屏占位方案，覆盖 09-20「不为自愈拉长可见 loading」口径）：
      // 首屏骨架屏占位持续显示，错误页不抢镜；
      // 耗尽后落回下方错误态，保持可手点重试
      // 仅「服务未就绪」类错误自愈；超时/源报错立即落错误态（见 isBootTransient）
      if (!bootHealExhausted && isBootTransient(e)) {
        loading.value = true;
        error.value = '';
        final delay = bootHealDelay();
        await Future<void>.delayed(delay);
        if (seq == _siteSeq && classes.isEmpty) {
          await _initFromSite();
        }
        return;
      }
      loading.value = false;
      // 自愈耗尽：StateError 也给真实文案（此前故意置空，点播页只有
      // error.isNotEmpty 才画 ErrorRetry——空文案导致源头 + 分类 tab +
      // 全空白网格、无任何文字和按钮，只能靠隐藏的下拉刷新或切源逃出）
      error.value = e is StateError ? '源未返回内容，请重试或切换其他源' : '加载失败：$e';
      return;
    }
  }

  Future<void> switchTab(int index) async {
    // 推荐已隐藏（无内容）：不回到推荐（chips 也无此按钮，兜底 sheet/自动化）
    if (index == 0 && recommendHidden.value) return;
    // 同 tab 重复切换直接短路（防误触重复拉数据；回顶信号也不发）
    if (index == tabIndex.value && currentTid.value == (index == 0 ? '' : classes[index - 1].typeId)) {
      return;
    }
    tabIndex.value = index;
    currentTid.value = index == 0 ? '' : classes[index - 1].typeId;
    applyFiltersFor(currentTid.value);
    // tvbox 式干脆切换：立即清列表 → 网格区骨架屏，杜绝「B 分类显示 A 数据」
    // 的错位混淆期；数据到达后一次性渲染
    list.clear();
    scrollResetSignal.value++;
    await reload();
  }

  @override
  Future<PagedResult<T4Vod>> fetchPage(int page) async {
    if (page == 1) {
      // 推荐模式：home 内容打底时直接返回，不发 category——空 t= 对部分源
      // 是 500，会把换源/首屏误报成「加载失败」；翻页终止由空页/重复页兜底
      if (tabIndex.value == 0 && _homeList.isNotEmpty) {
        // 数据一到即预取首屏海报（2026-12-04 海报首屏慢）：前 12 张
        // 先下进磁盘缓存，网格挂载时直接命中，不等卡片上屏才开下
        T4ImageCache.prefetchPosters(_homeList.map((v) => v.vodPic));
        return PagedResult(
          List.of(_homeList),
          hasNext: true,
          cardStyle: _homeList.first.style,
        );
      }
      final res = await _fetch(1);
      T4ImageCache.prefetchPosters(res.list.map((v) => v.vodPic));
      return PagedResult(
        res.list,
        hasNext: res.hasNext && res.list.isNotEmpty,
        cardStyle: _styleOf(res),
      );
    }
    final res = await _fetch(page);
    return PagedResult(
      res.list,
      hasNext: res.hasNext,
      cardStyle: _styleOf(res),
    );
  }

  /// 本页生效卡片样式：结果级 > 首条 vod 级 > 当前分类级
  T4CardStyle? _styleOf(T4Page res) {
    final i = tabIndex.value - 1;
    return T4CardStyle.effective(
      page: res.style,
      firstVod: res.list.isEmpty ? null : res.list.first.style,
      category: i >= 0 && i < classes.length ? classes[i].style : null,
    );
  }

  Future<T4Page> _fetch(int pg) {
    return client.category(
      tid: currentTid.value,
      pg: pg,
      ext: filterSelection,
    );
  }

  @override
  Object keyOf(T4Vod item) => item.vodId;

  /// chips 下标 ↔ tabIndex 映射（推荐隐藏后 chips 无首项「推荐」，整体左移 1；
  /// tabIndex 语义不变：0=推荐，i>0=classes[i-1]）——偏移原语见基座
  int get chipIndex => chipFromSlot(tabIndex.value);
  int tabIndexFromChip(int chipIndex) => slotFromChip(chipIndex);
}
