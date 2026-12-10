import 'dart:async' show unawaited;

import 'package:flutter/widgets.dart' show WidgetsBinding;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/action/self_search_page.dart';
import 'package:ds_player/pages/shared/category_filter.dart';
import 'package:ds_player/pages/shared/home_site_feed.dart';
import 'package:ds_player/common/widgets/paged.dart';
import 'package:ds_player/pages/shared/vod_entry.dart';
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/site/boot_guard.dart';
import 'package:ds_player/services/site/engine_prewarmer.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/utils/storage_pref.dart' show Pref;
import 'package:get/get.dart';

/// chips 下标 ↔ 分类映射（首页语义纯函数，单测直测）：slot = classes 纯下标、
/// 不含推荐头位；点播 tabIndex 恒含推荐头，与基座 ±1 原语语义不同不可复用——
/// 0047795 曾误统一致 chips/实际分类/右上角三方错位
int homeChipIndexOf(
  T4Category? cat,
  List<T4Category> classes,
  bool recHidden,
) {
  if (cat == null) return 0; // 推荐 chip（可见时恒居首）
  final i = classes.indexWhere((e) => e.typeId == cat.typeId);
  if (i < 0) return 0;
  return recHidden ? i : i + 1;
}

/// chips 下标 → classes 下标（推荐 chip 由调用方 `_onChipTap` 先行短路）
int homeClassIndexFromChip(int chipIndex, bool recHidden) =>
    recHidden ? chipIndex : chipIndex - 1;

/// vod 是否属于当前首页列表（同一对象，2.2.44 纯函数单测直测）：
/// 焦点预取的跨源守卫——换源后新列表落地前，屏上残留的旧源卡片
/// 焦点事件仍会到达；按对象身份判归属（T4Vod 无 == 重写），
/// 不属于当前列表的卡不预取，避免拿新源蜘蛛调旧卡 id。
bool homeVodBelongsToList(T4Vod vod, Iterable<T4Vod> list) =>
    list.contains(vod);

/// 首页控制器：home 接口（class/filters/推荐）+ 推荐翻页 + 站内分类浏览。
/// 完全独立于点播：数据源用独立配置的首页源（未配置则跟随点播当前源），
/// 条目跳详情显式携带首页源 key（裸 T4Vod 会被详情页按点播源解析，源不同进不去）。
/// 分类/筛选/回顶/chips 映射机制由 [CategoryFilter] 基座承载（原逐字重复上提）
class HomeController extends PagedController<T4Vod>
    with CategoryFilter<T4Vod> {
  /// 当前浏览的分类；null = 推荐流（轮播/热播/推荐网格）
  final selectedCat = Rxn<T4Category>();

  /// 首页当前生效的模式（含授权回落，见 [ProCatalog.homeSourceModeEffective]）
  String get sourceMode =>
      ProCatalog.homeSourceModeEffective(Pref.homeSourceMode);

  /// 首页加载失败直接空白、不整页报错（2.1.30）：源坏了（文件丢了/蜘蛛报
  /// 错）整页报错会把顶栏接口行 +「切换」一起盖掉，用户没法自己切源；直接
  /// 空白出空态，顶栏留着他自己切源，不自动切源、不拿别的内容顶替。
  @override
  bool get blankOnLoadFailure => true;

  T4Client? _clientOf() {
    // 首页用独立配置的首页源（设置-源管理），点播换源不影响首页
    final site = SiteController.to.homeSite;
    if (site == null) return null;
    return T4Client(site);
  }

  /// 推荐流 home 快照链的语境代际：换源联动使在途链的 classes/filterCache
  /// 写入失效（点播 _siteSeq 同款哲学——fetchPage 内部直接写这两样共享态，
  /// 基座 _reloadSeq 只保 list 写入，保不住它们；旧源快照晚到会以旧源分类
  /// 污染新语境 → chips 错位/列表空白）
  int _homeSeq = 0;

  /// 当前 list/classes 所属源 key（2.2.44 预取跨源配对修复）：换源后
  /// 新列表落地前，屏上仍是旧源的卡——焦点预取/点卡详情若按当前
  /// homeSite 配对，会拿新源的蜘蛛调旧卡的 id（2026-12-10 07:50
  /// 实锤：配置中心 login 卡被豆瓣蜘蛛调了 detailContent）。fetchPage
  /// 成功落地时记下产出这批数据的源 key，配对一律用它；换源瞬间
  /// 不清（旧卡还归旧源），新列表落地才更新。
  String? _listSiteKey;

  /// 列表所属源（[_listSiteKey] 解析；解析不到回落 homeSite）。
  T4Site? get listSite {
    final key = _listSiteKey;
    if (key != null) {
      final s = SiteController.to.byKey(key);
      if (s != null) return s;
    }
    return SiteController.to.homeSite;
  }

  /// vod 是否属于当前列表（同一对象）：焦点预取只预取列表内的卡，
  /// 换源后残留的旧卡焦点不触发预取（见 [_listSiteKey]）。
  bool ownsVod(T4Vod vod) => homeVodBelongsToList(vod, list);

  /// 无首页源时的空态文案（precheck 与冷启动自愈共用同一份，避免两处 literal 漂移）
  static const _noSourceHint = '请先在「我的 → 源管理」配置接口';

  @override
  String? precheck() {
    return SiteController.to.homeSite == null
        ? _noSourceHint
        : null;
  }

  @override
  void onInit() {
    super.onInit();
    // 未指定首页源（跟随模式）时，点播换源联动刷新；指定了首页源则只听首页源。
    // 换源 = 新语境：旧源分类/筛选无意义，清列表出骨架防「新源名+旧源卡片」
    // （ever 监听统一走 HomeSiteFeed，AUDIT §N2）
    HomeSiteFeed.instance.listen(_onHomeSiteChanged);
    // 冷启动自愈（2.1.1）：首屏 precheck 失败后空态挂起——视图经本地同步
    // 入库填满、homeSiteKey 指向的源进视图（byKey 按视图查）时才就绪，
    // current/homeSiteKey 的 ever 听不到这种变化；视图变化时若正停在
    // precheck 空态且 homeSite 已就绪，自动重拉。只在 precheck 空态触发，
    // 加载失败态不动，不会循环。
    ever<List<T4Site>>(
      SiteController.to.sites,
      (_) => _maybeHealPrecheckEmpty(),
    );
    // 引擎预热（2.1.2）：首帧画出后，后台把当前源的引擎热好（Python 起床 /
    // QJS worker 拉起 / jar 装载），点播时直接用热的；失败静默。
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _prewarmCurrentEngine(),
    );
  }

  /// 当前源引擎后台预热（2.1.2，MarcoMovie 机制 2）：只预热当前点播源
  /// （无则退首页源），只做该源需要的引擎；失败静默（调用方正常拉取时
  /// 会再初始化一次）。每源只预热一次。
  final _prewarmedKeys = <String>{};

  void _prewarmCurrentEngine() {
    final site = SiteController.to.current.value ?? SiteController.to.homeSite;
    if (site == null) return;
    if (!_prewarmedKeys.add(site.key)) return;
    unawaited(SiteEnginePrewarmer.prewarm(site));
  }

  /// 撤掉已画的磁盘快照（拉取失败 / 语境切换时）：恢复「彻底空」，
  /// 让既有失败链（错误态 + 自愈退避）按原样工作。
  void _clearDiskApplied() {
    list.clear();
    classes.clear();
    filterCache.clear();
  }

  /// precheck 空态自愈（2.1.1）：仅当界面正停在 precheck 空态文案且现在
  /// precheck 已通过（homeSite 就绪）时重拉。
  void _maybeHealPrecheckEmpty() {
    if (error.value != _noSourceHint) return;
    if (precheck() != null) return;
    reload();
    // 源刚就绪（冷启动竞态）：onReady 时 current 还为空没预热上，这里补一次
    _prewarmCurrentEngine();
  }

  Future<void> _onHomeSiteChanged() async {
    filterCache.clear();
    resetCategoryContext();
    // 换源清分类上下文（对齐点播 tabIndex=0 语义）：selectedCat 残留时
    // reload 直接走 category 分支——旧源 tid 传给新源（qjs 源直接
    // stack overflow），且自愈条件 selectedCat==null 永不满足 → 空态
    // 固化（荣耀真机「首页换源动不动出不来分类/列表」实锤 2026-09-26：
    // 仅分类态换源坏、推荐流换源正常，「动不动」即此）
    selectedCat.value = null;
    _homeSeq++; // 语境切换：在途旧源快照链的 classes/filterCache 写入失效
    // 新源引擎后台预热（2.1.2）：与首页拉取并行跑，浏览新源时引擎已热
    _prewarmCurrentEngine();
    await reload();
  }

  @override
  Future<PagedResult<T4Vod>> fetchPage(int page) async {
    final client = _clientOf();
    if (client == null) {
      // 换源/清源瞬间的竞态防御：不再抛「Null check operator used on a
      // null value」到错误页，按无数据收场（precheck 通过后 current 被清）
      return const PagedResult([]);
    }
    // 2.2.44：记下本次拉取的源 key，成功落地时写入 _listSiteKey
    // （中途换源则不写，见各返回点守卫）。
    final fetchSiteKey = SiteController.to.homeSite?.key;
    final cat = selectedCat.value;
    if (cat != null) {
      // 分类浏览模式：按分类 tid + 筛选翻页（classes 保持不动）
      final res = await client.category(
        tid: cat.typeId,
        pg: page,
        ext: filterSelection,
      );
      // 首屏数据一到即预取前 12 张海报（2026-12-04 海报首屏慢）：
      // 先下进磁盘缓存，网格挂载时直接命中，不等卡片上屏才开下
      if (page == 1) {
        T4ImageCache.prefetchPosters(res.list.map((v) => v.vodPic));
      }
      if (SiteController.to.homeSite?.key == fetchSiteKey) {
        _listSiteKey = fetchSiteKey;
      }
      return PagedResult(
        res.list,
        hasNext: res.hasNext,
        cardStyle: T4CardStyle.effective(
          page: res.style,
          firstVod: res.list.isEmpty ? null : res.list.first.style,
          category: cat.style,
        ),
      );
    }
    if (page == 1) {
      final site = SiteController.to.homeSite;
      if (site == null) return const PagedResult([]);
      final seq = _homeSeq;
      // 磁盘快照先行（2.1.2）：冷启动（推荐流 + 列表/分类双空）时若有
      // 5 分钟内的快照，先画上次的首页，真实拉取随后覆盖；快照与源 key
      // 绑定，换源不串。拉取失败或语境切换时撤掉快照，走既有失败链
      // （错误态 + 自愈退避），不让旧快照把「空态」伪装成「有内容」。
      var appliedDisk = false;
      if (list.isEmpty && classes.isEmpty) {
        final disk = await HomeSiteFeed.instance.readDiskSnapshot(site);
        if (disk != null &&
            seq == _homeSeq &&
            SiteController.to.homeSite?.key == site.key) {
          classes.value = disk.classes;
          filterCache
            ..clear()
            ..addAll(disk.filters);
          // 快照数据直接上屏：海报多半还是冷的，顺手预取首屏 12 张
          T4ImageCache.prefetchPosters(disk.list.map((v) => v.vodPic));
          list.value = List<T4Vod>.of(disk.list);
          cardStyle.value =
              disk.list.isEmpty ? null : disk.list.first.style;
          _listSiteKey = site.key;
          appliedDisk = true;
        }
      }
      // force：首屏/下拉刷新不吃 TTL 快照（快照复用让给搜索热搜）
      // 启动崩溃守卫（2.1.4）：在途标记——进程死在本次拉取中途，下次启动
      // 跳过该源。只覆盖真实拉取（磁盘快照读取是本地毫秒级，不纳入窗口）。
      BootGuard.markLoading(site);
      try {
        final res = await HomeSiteFeed.instance.snapshot(site, force: true);
        // 快照期间语境已切换（换源联动）：旧源分类/筛选不得污染新语境
        if (seq != _homeSeq) {
          if (appliedDisk) _clearDiskApplied();
          return const PagedResult([]);
        }
        classes.value = res?.classes ?? [];
        filterCache
          ..clear()
          ..addAll(res?.filters ?? {});
        final items = res?.list ?? <T4Vod>[];
        _listSiteKey = site.key;
        T4ImageCache.prefetchPosters(items.map((v) => v.vodPic));
        // 首页推荐多数源支持 ac=category 同参数翻页；不可翻页时由空页终止
        return PagedResult(
          items,
          hasNext: items.isNotEmpty,
          cardStyle: items.isEmpty ? null : items.first.style,
        );
      } catch (_) {
        if (appliedDisk) _clearDiskApplied();
        rethrow;
      } finally {
        BootGuard.clearMark(site);
      }
    }
    final res = await client.category(tid: '', pg: page);
    if (SiteController.to.homeSite?.key == fetchSiteKey) {
      _listSiteKey = fetchSiteKey;
    }
    return PagedResult(
      res.list,
      hasNext: res.hasNext,
      cardStyle: T4CardStyle.effective(
        page: res.style,
        firstVod: res.list.isEmpty ? null : res.list.first.style,
      ),
    );
  }

  @override
  Object keyOf(T4Vod item) => item.vodId;

  /// chips 下标 ↔ 分类映射（薄委托 [homeChipIndexOf]，语义见其注释）
  int chipIndexOf(T4Category? cat) =>
      homeChipIndexOf(cat, classes, recommendHidden.value);

  int classIndexFromChip(int chipIndex) =>
      homeClassIndexFromChip(chipIndex, recommendHidden.value);

  // 冷启动竞态自愈的退避计数/延迟已收敛基座 bootHealDelay/
  // resetBootHeal（R3-1，见 reload 尾部）

  @override
  Future<void> reload() async {
    await super.reload();
    // 推荐无内容兜底：home 接口列表空但分类可用 → 隐藏「推荐」chip 并自动
    // 落第一个分类（仅推荐流态求值；selectCategory 内部 reload 终止递归）
    if (selectedCat.value == null &&
        list.isEmpty &&
        classes.isNotEmpty &&
        !recommendHidden.value) {
      recommendHidden.value = true;
      await selectCategory(classes.first);
      return;
    }
    // 冷启动本地服务源竞态自愈（2026-09-20 首版；2026-09-23 真机加长）：
    // 首页首拉早于 drpys 等本地服务 autoStart 完成（Connection refused），
    // HomeSiteFeed 吞错返回空 → 空态挂着等手刷。**窗口必须覆盖服务冷启动**：
    // 2026-09-23 真机实测 drpy-node 冷启动 ≈10.5s（app 启动 → 5757 health OK），
    // 原 3s×2=6s 窗口不够——自愈耗尽后永久空态（用户实锤：首页空而点播页
    // 正常，因后者用 3/6/12s）。对齐点播页：3/6/12s 退避（总 21s），
    // 「成功但全空」与异常同权，成功即复位计数。
    final emptyBoot = selectedCat.value == null &&
        list.isEmpty &&
        classes.isEmpty;
    if (!emptyBoot) {
      resetBootHeal();
      return;
    }
    if (bootHealExhausted) return;
    // 自愈等待与后续重试期间保持加载态：首屏骨架屏占位（home_page
    // loadingPlaceholder）不被轮次间隙拆装重挂
    // （2026-09-29 用户实锤）。三次耗尽后 super.reload 已落 false → 空态。
    loading.value = true;
    final delay = bootHealDelay();
    await Future<void>.delayed(delay);
    // 延迟期间用户可能已手动刷新出数据或切了分类：重查再拉
    if (selectedCat.value == null && list.isEmpty && classes.isEmpty) {
      await reload();
    }
  }

  /// 切回首页 tab 时空态补拉（tv34 reverse 断链实锤）：自愈窗口耗尽后空态
  /// 永久挂起等手刷/重启，且 action reload 只救点播——用户切 tab 回首页是
  /// 最自然的恢复入口。仅「彻底空」（推荐流 + 无分类无列表）时补拉，重置
  /// 自愈计数给满 3/6/12s 窗口（tab 切换是用户驱动，无重试风暴风险）。
  Future<void> ensureOnShow() async {
    if (selectedCat.value != null || list.isNotEmpty || classes.isNotEmpty) {
      return;
    }
    if (loading.value) return; // 首拉在途：交给在途链 + 自愈
    resetBootHeal();
    await reload();
  }

  /// 首页条目跳详情：显式携带列表所属源 key（2.2.44：不用当前
  /// homeSite——换源后旧卡未刷掉时点卡，会拿新源解析旧卡 id）。
  void openDetail(T4Vod vod) {
    final site = listSite;
    if (site == null) return;
    // mergeList 源合并上下文（docs/t4/MERGE-LIST-DESIGN.md）：与点播页同款——
    // 分类态透传分类 tid，推荐流传 ''（推荐流合并），详情页把整流并表
    // 「合并播放」选集；不传则退化普通单集详情
    final cat = selectedCat.value;
    openVod(Get.context!, site, vod,
        categoryTid: cat?.typeId ?? '',
        categoryName: cat?.name ?? '推荐',
        onAction: (signal) {
      if (signal.refresh) reload();
      final ss = signal.selfSearch;
      if (ss != null) {
        Get.toNamed(Routes.actionSearch,
            arguments: SelfSearchPageArgs(
                site: site, keyword: ss.keyword, tid: ss.tid));
      }
    });
  }

  /// 点击分类：首页内刷新列表（不跳点播）；点「推荐」chip 回推荐流。
  /// tvbox 式干脆切换：清列表 → 网格区骨架屏（分类栏常驻不闪，对齐点播）
  Future<void> selectCategory(T4Category c) async {
    if (selectedCat.value?.typeId == c.typeId) return;
    selectedCat.value = c;
    applyFiltersFor(c.typeId);
    list.clear();
    scrollResetSignal.value++;
    await reload();
  }

  /// 回推荐流（「推荐」chip）
  Future<void> backToRecommend() async {
    // 推荐已隐藏（home 无内容）：不回推荐（chips 也无此按钮）
    if (recommendHidden.value) return;
    if (selectedCat.value == null) return;
    selectedCat.value = null;
    filters.clear();
    filterSelection.clear();
    list.clear();
    scrollResetSignal.value++;
    await reload();
  }
}
