import 'dart:convert' show JsonEncoder, utf8;
import 'dart:io';

import 'package:archive/archive.dart' as archive;

import 'package:crypto/crypto.dart' as crypto;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint;
import 'package:path_provider/path_provider.dart';

import 'package:ds_player/services/agent/agent_ui_manager.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/binary_plugin/service_model.dart';
import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/services/plugin_center.dart';
import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:ds_player/services/plugin_market/market_model.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/site_backup.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';

/// 插件市场管理（docs/plugin/PLUGIN-MARKET-DESIGN.md §三·五·六）：
/// 市场来源持久化 / 索引拉取与缓存 / 多市场归并择优 / 本地安装判定 /
/// 在线安装（import 静默导入 / apk 系统安装器）。纯 UI 无关，可单测。
abstract final class MarketManager {
  /// 官方市场（P4 建仓 hjdhnx/dsplayer-plugin 后预置；raw 不可达时切
  /// jsdelivr 同仓镜像，常量单点）。首启 seed 用，用户可删可禁用。
  static const officialMarketUrl =
      'https://raw.githubusercontent.com/lvsehuiyicm/OpenDsPlayer/master/market/market.json';
  static const officialMarketName = 'DsPlayer 官方市场';

  static const _repoKey = 'marketList';
  static const _cachePrefix = 'marketCache:';

  /// GitHub 加速代理内置候选（§十二；2026-09-17 七代理实测：gh-proxy.com
  /// 索引 0.78s / 图标 0.54s / zip 完整 961KB/s 最快最稳定，定为默认；
  /// playdreamer 稳定次之；catvod 偶发 502/截断备选。ghfast.top 大文件截断、
  /// ghproxy.cc 超时、ghps.cc 404、gh.ddlc.top 429 实测不可用未内置）。
  /// key = 代理前缀（拼在原始 GitHub URL 之前），value = 展示名。
  /// 排序即推荐序，第一项须与 [kDefaultGithubProxy] 一致。
  static const List<(String, String)> githubProxies = [
    ('https://gh-proxy.com/', 'gh-proxy.com'),
    ('https://gh-proxy.playdreamer.cn/', 'playdreamer'),
    ('https://github.catvod.com/', 'catvod'),
  ];

  /// GitHub 域名判定：命中才会被代理重写（自建服务器等直链不受影响）
  static bool isGithubUrl(String url) =>
      url.contains('github.com/') || url.contains('githubusercontent.com/');

  /// 已带加速前缀的 URL 形态判定（`https://代理域/https://github.com/...`
  /// 嵌套双 scheme）：用户自填市场地址可能本身就是加速直链，再拼一层 =
  /// 代理挂代理必然 404，刷新与安装链路全靠这层守卫，禁二次拼接。
  static final RegExp _alreadyProxied = RegExp(r'^https?://[^/]+/https?://');

  /// 按 [proxy]（'' = 直连）重写 URL：GitHub 域直链 → `<proxy><url>` 前缀拼接；
  /// 代理前缀缺尾斜杠自动补。非 GitHub 域名原样返回；已带加速前缀的 URL
  /// （[_alreadyProxied]，代理域不限于内置候选）原样返回不重拼。
  static String applyGithubProxy(String url, String proxy) {
    if (proxy.isEmpty || !isGithubUrl(url)) return url;
    if (_alreadyProxied.hasMatch(url)) return url;
    return proxy.endsWith('/') ? '$proxy$url' : '$proxy/$url';
  }

  /// 来源市场 logo 最终地址（§十三）：来源已拉取索引且声明顶层 `logo`
  /// 时，相对索引目录解析 + GitHub 代理重写；否则 ''（UI 回落首字符占位）。
  /// 每次调用现算，切换代理即时生效。
  static String sourceLogoUrl(MarketSource s) {
    final logo = indexes[s.id]?.logo;
    if (logo == null || logo.isEmpty) return '';
    return applyGithubProxy(resolveMarketUrl(logo, s.url), activeGithubProxy);
  }

  /// 当前生效代理（Pref），供 UI 单选态与请求重写共用
  static String get activeGithubProxy => Pref.marketGithubProxy;

  static set activeGithubProxy(String v) => Pref.marketGithubProxy = v;

  static final List<MarketSource> sources = [];
  static bool _loaded = false;

  /// 本次拉取结果（sourceId → 索引；失败回落缓存解析结果，无缓存 = null）
  static final Map<String, MarketIndex?> indexes = {};

  /// 最后一次成功拉取时间（缓存时间，UI「缓存于 HH:mm」）
  static final Map<String, DateTime> fetchTimes = {};

  static JsonEncoder get _enc => const JsonEncoder();

  // ============ 来源仓库 ============

  static Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = GStorage.setting.get(_repoKey)?.toString();
      if (raw != null && raw.isNotEmpty) {
        final v = JsonUtils.parseList(raw);
        if (v != null) {
          sources
            ..clear()
            ..addAll([
              for (final e in v)
                if (e is Map) MarketSource.fromJson(e.cast<String, dynamic>()),
            ]);
        }
      }
    } catch (e) {
      debugPrint('[market] repo load failed: $e');
    }
    // 缓存索引回填（上次成功的原文 → 离线可看）
    for (final s in sources) {
      final cached = await loadCache(s.id);
      if (cached != null) {
        indexes[s.id] = cached.$1;
        fetchTimes[s.id] = cached.$2;
      }
    }
    // 官方市场 seed：仓库为空时预置（删后不复活）。PC-PLUGIN-DESIGN §4.3：
    // 与 probeLocal 门同口径放开 Windows（桌面插件中心上线）
    if (sources.isEmpty && (Platform.isAndroid || Platform.isWindows)) {
      sources.add(
        MarketSource(
          id: 'official',
          url: officialMarketUrl,
          name: officialMarketName,
          addedAt: DateTime.now(),
        ),
      );
      save();
    }
    cacheSignal.value++; // 缓存回填完成，插件卡片「有更新」hints 重建
  }

  /// 还原备份后重载来源仓库（BACKUP-AUDIT-2026-10-15 链 A 同型根修）：
  /// 一次性 `_loaded` 守卫会把还原写入 box 的新来源挡在内存外，后续 save
  /// 用旧内存覆盖 box。复位守卫 → 清内存态 → 重跑 ensureLoaded（缓存
  /// 回填 + official seed + 信号通知）
  static Future<void> reloadFromBox() async {
    _loaded = false;
    sources.clear();
    indexes.clear();
    fetchTimes.clear();
    await ensureLoaded();
  }

  static void save() {
    try {
      GStorage.setting.put(
        _repoKey,
        _enc.convert([for (final s in sources) s.toJson()]),
      );
    } catch (e) {
      debugPrint('[market] repo save failed: $e');
    }
  }

  /// 添加市场：去重（同 url 视为同一市场）；成功后立即拉取回填名字。
  /// [name] 选填自定义名（留空 = 自动取索引名，refreshOne 回填逻辑兼容）。
  /// 返回错误提示（null = 成功）。
  static Future<String?> addSource(String url, {String name = ''}) async {
    final u = url.trim();
    if (u.isEmpty) return '地址为空';
    if (sources.any((s) => s.url == u)) return '该市场已存在';
    final s = MarketSource(
      id: 'm${DateTime.now().millisecondsSinceEpoch}',
      url: u,
      name: name.trim(),
      addedAt: DateTime.now(),
    );
    sources.add(s);
    save();
    final err = await refreshOne(s);
    if (err != null && indexes[s.id] == null) {
      // 拉取失败且无缓存：回滚（避免留下一个怎么都拉不到的死市场）
      sources.removeWhere((x) => x.id == s.id);
      save();
      return err;
    }
    cacheSignal.value++; // 通知市场 Tab/插件卡片重建（来源与归并已变化）
    return null;
  }

  static void removeSource(String id) {
    sources.removeWhere((s) => s.id == id);
    indexes.remove(id);
    fetchTimes.remove(id);
    GStorage.setting.delete('$_cachePrefix$id');
    save();
  }

  /// 编辑市场（名称/地址原位修改，§7.3 增补）：地址变更时清缓存重拉，
  /// 拉取失败且无缓存则回滚旧地址。名称留空 = 回退自动命名（下次拉取
  /// 成功后取索引 name）。返回错误提示（null = 成功）。
  static Future<String?> updateSource(
    String id, {
    required String name,
    required String url,
  }) async {
    final u = url.trim();
    if (u.isEmpty) return '地址为空';
    final i = sources.indexWhere((s) => s.id == id);
    if (i < 0) return '市场不存在';
    if (sources.any((s) => s.id != id && s.url == u)) return '该地址已存在';
    final old = sources[i];
    final next = old.withUrl(u).withName(name.trim());
    sources[i] = next;
    save();
    if (u != old.url) {
      indexes.remove(id);
      fetchTimes.remove(id);
      GStorage.setting.delete('$_cachePrefix$id');
      final err = await refreshOne(next);
      if (err != null && indexes[id] == null) {
        sources[i] = old;
        save();
        return err;
      }
    }
    cacheSignal.value++; // 通知市场 Tab/插件卡片重建
    return null;
  }

  static void setEnabled(String id, bool v) {
    final i = sources.indexWhere((s) => s.id == id);
    if (i < 0) return;
    sources[i] = sources[i].withEnabled(v);
    if (!v) indexes.remove(id); // 停用市场退出归并（不删缓存，重启用即恢复）
    save();
  }

  // ============ 索引拉取与缓存 ============

  static final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      responseType: ResponseType.plain,
    ),
  );

  /// 拉取单个市场索引（远端 dio / 本地 File）。成功回填来源名（未命名时）
  /// 并写缓存；失败返回错误文案，indexes 回落缓存。
  static Future<String?> refreshOne(MarketSource s) async {
    if (!s.enabled) return null;
    String raw;
    try {
      if (s.isRemote) {
        // 索引拉取同样走 GitHub 代理（§十二；漏了会直连 GitHub 超时回落
        // 缓存——真机网络下表现为「手动刷新永远刷不动」，2026-09-16 实锤）
        final res = await _dio.get<String>(
          applyGithubProxy(s.url, activeGithubProxy),
        );
        raw = res.data ?? '';
      } else {
        raw = await File(s.url).readAsString();
      }
    } catch (e) {
      // 失败回落：保留现有 indexes[id]（ensureLoaded 回填的缓存或上次成功结果）
      return '拉取失败：${e is DioException ? e.message ?? e.type.name : e}';
    }
    final idx = MarketIndex.parse(raw);
    if (idx == null) {
      return '索引解析失败：不是有效的市场 JSON';
    }
    // 拉取结果可观测性（代理多节点缓存不一致时排查用：索引 updatedAt
    // 与条目数是代理缓存是否已刷新的唯一判据）
    debugPrint(
      '[market] ${s.url} → updatedAt=${idx.updatedAt} '
      'entries=${idx.plugins.length} raw=${raw.length}B',
    );
    indexes[s.id] = idx;
    fetchTimes[s.id] = DateTime.now();
    await storeCache(s.id, raw, fetchTimes[s.id]!);
    if (s.name.isEmpty && idx.name.isNotEmpty) {
      final i = sources.indexWhere((x) => x.id == s.id);
      if (i >= 0) {
        sources[i] = sources[i].withName(idx.name);
        save();
      }
    }
    return null;
  }

  /// 并行刷新全部启用市场；返回失败条数
  static Future<int> refreshAll() async {
    final active = sources.where((s) => s.enabled).toList();
    final errs = await Future.wait([for (final s in active) refreshOne(s)]);
    final fails = errs.where((e) => e != null).length;
    cacheSignal.value++;
    return fails;
  }

  /// 拉取并解析索引（不落任何状态；添加市场「拉取验证」用）。
  /// 返回 (索引, null) 或 (null, 错误文案)。
  static Future<(MarketIndex?, String?)> probeIndex(String url) async {
    final u = url.trim();
    if (u.isEmpty) return (null, '地址为空');
    String raw;
    try {
      if (u.startsWith('http://') || u.startsWith('https://')) {
        final res = await _dio.get<String>(
          applyGithubProxy(u, activeGithubProxy),
        );
        raw = res.data ?? '';
      } else {
        raw = await File(u).readAsString();
      }
    } catch (e) {
      return (null, '拉取失败：${e is DioException ? e.message ?? e.type.name : e}');
    }
    final idx = MarketIndex.parse(raw);
    if (idx == null) return (null, '索引解析失败：不是有效的市场 JSON');
    return (idx, null);
  }

  static Future<(MarketIndex, DateTime)?> loadCache(String id) async {
    try {
      final raw = GStorage.setting.get('$_cachePrefix$id')?.toString();
      if (raw == null || raw.isEmpty) return null;
      final v = JsonUtils.parseMap(raw);
      if (v == null) return null;
      final idx = MarketIndex.parse(v['raw']?.toString() ?? '');
      if (idx == null) return null;
      final t = DateTime.fromMillisecondsSinceEpoch(
        int.tryParse(v['fetchedAt']?.toString() ?? '') ?? 0,
      );
      return (idx, t);
    } catch (_) {
      return null;
    }
  }

  static Future<void> storeCache(String id, String raw, DateTime at) async {
    try {
      GStorage.setting.put(
        '$_cachePrefix$id',
        _enc.convert({'raw': raw, 'fetchedAt': at.millisecondsSinceEpoch}),
      );
    } catch (e) {
      debugPrint('[market] cache store failed: $e');
    }
  }

  // ============ 归并（§四）============

  /// 全部启用市场的索引归并：同 id 版本取最高，详情可切换来源。
  /// 未命名来源显示 url 尾段。
  static List<MergedMarketEntry> merged() {
    final offers = <MarketOffer>[];
    for (final s in sources) {
      if (!s.enabled) continue;
      final idx = indexes[s.id];
      if (idx == null) continue;
      final sName = s.name.isNotEmpty ? s.name : s.url;
      for (final e in idx.plugins) {
        // 下架条目排除（2026-10-17 下架机制）：市场列表/来源归并/更新
        // 检查全走 merged()，此处单点过滤即全壳一致；条目与包仍保留在
        // 仓库（已装用户的本地记录/徽标匹配不受影响）
        if (e.delisted) continue;
        // 图标最终地址：相对索引目录解析 + GitHub 代理重写（每次 merged()
        // 现算，切换代理即时生效）；icon 未声明为 ''
        final iconRaw = e.icon;
        final iconUrl = (iconRaw == null || iconRaw.isEmpty)
            ? ''
            : applyGithubProxy(
                resolveMarketUrl(iconRaw, s.url),
                activeGithubProxy,
              );
        offers.add(
          MarketOffer(
            entry: e,
            sourceId: s.id,
            sourceName: sName,
            sourceEnabled: true,
            resolvedUrl: resolveMarketUrl(e.url, s.url),
            resolvedIconUrl: iconUrl,
          ),
        );
      }
    }
    return MergedMarketEntry.merge(offers);
  }

  // ============ 本地安装判定（§三）============

  /// 本地插件状态（id → 已装 + 本地版本；'' = 版本未知）
  static final Map<String, (bool, String)> local = {};

  /// ABI 不支持集合（内置插件在当前进程 ABI 外；条目按钮置灰用）
  static final Set<String> abiBlocked = {};

  /// 条目是否架构受阻——列表隐藏 / 卡片置灰 / install 与 _installOffer
  /// 守卫的**唯一判定出口**（MARKET-ABI-ADAPT-DESIGN §四，防止各消费点
  /// 各判一套漂移）：① 内置插件 descriptor 矩阵（[abiBlocked]，probeLocal
  /// 按 DeviceAbis 进程 ABI 填充，与插件中心卡同源）；② 条目自身 `abis`
  /// 声明（缺省 arm64-v8a，三方条目与 32 位补位包靠这一条）。
  static bool abiBlockedFor(MarketEntry e) =>
      abiBlocked.contains(e.id) || e.abiBlockedOn(DeviceAbis.processAbi());

  /// 安装完成信号（插件中心监听触发 _query 刷新卡片）
  static final ValueNotifier<int> installedSignal = ValueNotifier<int>(0);

  /// 索引/本地探测更新信号（refreshAll、probeLocal 后触发，插件卡片
  /// 「有更新」hints 据此重建；安装信号另行触发 _query）
  static final ValueNotifier<int> cacheSignal = ValueNotifier<int>(0);

  /// apk 条目安装记录键（setting box）。apk 条目装完后无本地可探测实体时
  /// （三方条目未声明 pkg 字段——官方 market.json 的 apk 条目自己也不声明，
  /// 三方作者照抄即踩），安装态以本记录兜底判定
  /// （ponytail: 无 pkg 无法感知系统侧卸载，「已安装」可能滞后；声明了
  /// pkg 的条目仍以包探测为准，可感知卸载）。
  static String apkInstallKey(String entryId) => 'market_apk_$entryId';

  /// apk 条目已装版本（null = 无记录）。更新判定：市场版本 > 记录版本
  static String? apkInstalledVersion(String id) {
    final v = GStorage.setting.get(apkInstallKey(id))?.toString();
    return (v == null || v.isEmpty) ? null : v;
  }

  /// import（binary 服务）条目安装记录键：`market_<type>_<id>` 模式与
  /// market_apk_/market_source_ 统一。记录 = 包内 plugin.json 的 name+version，
  /// probeLocal 兜底按 name 反查本地实体——条目 id 与包 name 完全无关时
  ///（三方作者随意起 id）凭记录对上；仅分隔符/大小写差异由归一化匹配覆盖
  ///（marketIdMatchKey），记录是第二层
  static String importInstallKey(String entryId) => 'market_import_$entryId';

  /// 写 import 条目安装记录（name 空 = 非 binary 包，不写）
  static void recordImportInstall(String entryId, String name, String version) {
    if (name.isEmpty) return;
    GStorage.setting.put(
      importInstallKey(entryId),
      _enc.convert({'name': name, 'version': version}),
    );
  }

  /// import 条目安装记录的包 name（null = 无记录）
  static String? importInstallRecordName(String id) {
    final v = JsonUtils.parseMap(
      GStorage.setting.get(importInstallKey(id))?.toString() ?? '',
    );
    final n = v?['name']?.toString() ?? '';
    return n.isEmpty ? null : n;
  }

  /// 探测本地已装插件：内置五插件走 PluginDescriptors 双通道（取
  /// files/apk 两来源版本大者），binary/运行时按 BinaryPluginManager 扫描名。
  static Future<void> probeLocal() async {
    final next = <String, (bool, String)>{};
    final blocked = <String>{};
    if (Platform.isAndroid || Platform.isWindows) {
      for (final d in PluginDescriptors.all) {
        if (d is BinaryPluginDescriptor) continue; // 类别身份，逐包见下
        final id = _descriptorId(d);
        if (!DeviceAbis.supported(d.supportedAbis)) {
          blocked.add(id); // 已装与否都置灰（装了也用不了）
          continue;
        }
        try {
          final st = await d.probe();
          if (!st.installed) continue;
          final files = st.filesMeta.pluginVersion;
          final apk = st.apkMeta?['pluginVersion']?.toString() ?? '';
          var v = files;
          if (apk.isNotEmpty &&
              (v.isEmpty || PluginCenter.compareVersions(apk, v) > 0)) {
            v = apk;
          }
          next[id] = (true, v);
        } catch (_) {}
      }
      var scanned = const <BinaryPluginInfo>[];
      try {
        scanned = await BinaryPluginManager.scan();
        for (final info in scanned) {
          next[info.name] = (true, info.version);
        }
      } catch (_) {}
      // 第三方 apk 条目兜底（插件生态开放：不进内置 PluginDescriptors.all 的
      // 插件零壳子改动接入——条目声明 pkg 字段即走通用包探测判定已安装，
      // 可感知系统侧卸载；未声明 pkg 的条目回落安装记录，2026-09-29 实锤
      // 「三方市场插件已装、市场恒显示未安装」即无 pkg 又无记录可判）
      for (final e in merged()) {
        if (next.containsKey(e.id)) continue;
        final entry = e.best.entry;
        if (entry.isApk) {
          final pkg = entry.pkg;
          if (pkg == null || pkg.isEmpty) {
            final rec = apkInstalledVersion(e.id);
            if (rec != null) next[e.id] = (true, rec);
            continue;
          }
          try {
            final v = await KernelPluginManager.queryPackageVersion(pkg);
            if (v != null) next[e.id] = (true, v);
          } catch (_) {}
        } else if (!entry.isLive && !entry.isServerApp && !entry.isSourceApp) {
          // import（binary 服务）条目兜底（2026-10-03 实锤：三方市场条目
          // id 用下划线、包内 plugin.json name 用连字符，本地实体按 name
          // 键控恒判「未安装」）：① id 归一化匹配实体（存量已装零重装恢复
          // 识别）；② 安装记录反查（id 与 name 完全无关的兜底）。live/
          // server/source 各有安装态特判（_localState），不进此分支
          final v = matchBinaryEntity(
            entryId: e.id,
            recordName: importInstallRecordName(e.id),
            entities: [for (final i in scanned) (i.name, i.version)],
          );
          if (v != null) next[e.id] = (true, v);
        }
      }
    }
    local
      ..clear()
      ..addAll(next);
    abiBlocked
      ..clear()
      ..addAll(blocked);
    cacheSignal.value++;
  }

  /// Descriptor → 市场 id（单一事实源 = [PluginIdentity.marketId]，新增
  /// 内置插件在 Descriptor 的 id 声明里填一次即可，本函数不再逐个硬编码；
  /// 未声明（无市场条目）回退返回完整包名——probeLocal 的 next 键随之取
  /// 包名，与市场条目 id 天然不会冲突）。公开供插件卡片「有更新」提示反查
  static String descriptorIdOf(PluginDescriptor d) =>
      d.identity.marketId ?? d.package;

  static String _descriptorId(PluginDescriptor d) => descriptorIdOf(d);

  // ============ 安装（§六）============

  static final Set<String> _installing = {};
  static bool isInstalling(String id) => _installing.contains(id);

  /// 安装/更新一条市场条目。[offer] 决定下载地址与类型。
  /// [onProgress] (received, total) 回调下载进度（total 可能为 -1）。
  static Future<void> install(
    MarketOffer offer, {
    void Function(int, int)? onProgress,
  }) async {
    final e = offer.entry;
    if (_installing.contains(e.id)) throw Exception('该插件正在安装中');
    // 平台守卫（MARKET-PLATFORM-ADAPT-DESIGN §五 安装拦截链的第四层前置）：
    // UI 三层（列表徽标/详情 footer/_installOffer toast 拒）之外的一切直调
    // 通道（debug_automation mktinstall / 未来新入口）统一在此拒绝——
    // 流量不发生；validatePackage 平台键终判仍是防错包/篡改的最后防线
    final mismatch = e.platformMismatchLabel();
    if (mismatch != null) {
      throw Exception('「${e.name}」$mismatch，当前设备不支持安装');
    }
    // 架构守卫（与平台守卫同层，MARKET-ABI-ADAPT-DESIGN §四）：进程 ABI 不在
    // 内置矩阵（[abiBlocked]）或条目 abis 声明内（32 位壳 → arm64-only 条目）
    // → 与列表默认隐藏（marketEntryVisible 架构维）同口径，直调通道统一在此
    // 拒绝，防「看不到了却还能装进去」的半挡状态
    if (abiBlockedFor(e)) {
      throw Exception('「${e.name}」当前设备架构不支持，无法安装');
    }
    _installing.add(e.id);
    try {
      final tmpDir = await getTemporaryDirectory();
      final suffix = offer.resolvedUrl.contains('.')
          ? offer.resolvedUrl.substring(offer.resolvedUrl.lastIndexOf('.'))
          : (e.isApk ? '.apk' : '.zip');
      final tmp = File('${tmpDir.path}/market_${e.id}$suffix');
      try {
        if (offer.resolvedUrl.startsWith('http://') ||
            offer.resolvedUrl.startsWith('https://')) {
          await _dio.download(
            applyGithubProxy(offer.resolvedUrl, activeGithubProxy),
            tmp.path,
            onReceiveProgress: onProgress,
          );
        } else {
          // 本地市场包：直接拷贝（同盘复制，免网络）
          final src = File(offer.resolvedUrl);
          if (!src.existsSync()) {
            throw Exception('包文件不存在：${offer.resolvedUrl}');
          }
          await src.copy(tmp.path);
          onProgress?.call(1, 1);
        }
        // md5 校验（声明即强制，§6.3；官方仓库全量声明，防篡改）
        if (e.md5 != null) {
          final digest = crypto.md5.convert(await tmp.readAsBytes()).toString();
          if (digest != e.md5!.toLowerCase()) {
            throw Exception('包校验失败（md5 不符，文件可能被篡改），已放弃安装');
          }
        }
        if (e.isLive) {
          await installLivePackage(e, await tmp.readAsString());
        } else if (e.isServerApp) {
          await installServerPackage(e, tmp.path);
        } else if (e.isSourceApp) {
          await installSourcePackage(e, tmp.path);
        } else if (e.isApk) {
          // 桌面 apk 防御已前移到 install() 入口的平台守卫（统一覆盖一切
          // 直调通道，不再单独判 Platform.isAndroid）
          final err = await installApkFromCache(tmp.path);
          if (err != null) throw Exception(err);
          // 落安装记录（无 pkg 三方条目的安装态唯一判据；有 pkg 条目无害）
          GStorage.setting.put(apkInstallKey(e.id), e.version);
          // 跳系统安装器后用户手动确认；回来 AppLifecycle resume 刷新
        } else {
          final r = await PluginCenter.installFromFile(tmp.path);
          await invalidateAll();
          // binary 服务包写按条目 id 的安装记录（id↔name 兜底判定用；
          // 非 binary 包 name='' 不写）
          recordImportInstall(e.id, r.name, r.version);
          debugPrint(
            '[market] installed ${e.id} v${e.version}'
            '（${r.installed} 个组件）',
          );
          installedSignal.value++; // 通知插件中心刷新卡片（P3 联动）
          await probeLocal(); // 本条目状态即时更新
        }
      } finally {
        // APK 分支跳过删除：installApkFromCache 仅发起安装 Intent 即返回，
        // 系统安装器冷启动数秒后才读 content URI，先删文件必报「解析包出
        // 现问题」（py/bundle 市场安装实测全挂）。文件名固定 market_<id>，
        // 下次安装覆盖，不泄漏增长；zip 分支同步导入完成，照删
        if (!e.isApk && tmp.existsSync()) tmp.deleteSync();
      }
    } finally {
      _installing.remove(e.id);
    }
  }

  /// 安装后的探测缓存失效（对齐手动导入 `_import` 的失效面）
  static Future<void> invalidateAll() async {
    KernelPluginManager.invalidateInfo();
    QjsPluginManager.instance.invalidateInfo();
    await AgentUiManager.instance.invalidate();
    BinaryPluginManager.invalidateScan();
  }

  // ============ 电视源包（todo4#19，type=live 应用类插件）============

  /// 安装电视源包：包体 JSON `{"lives":[{"name","url","ua","epg"}]}`。
  /// 写入 liveProfiles（结构契约见 site_manage_tab._liveProfiles：本条目
  /// 额外携带 marketId/marketVer 供安装态判定与更新覆盖），重复安装按
  /// marketId 整包替换，其他来源条目不动；首个地址写 customLiveUrl 启用
  /// （通知电视页刷新由 UI 层完成——service 层不 import 页面）。
  static Future<void> installLivePackage(MarketEntry e, String raw) async {
    final data = JsonUtils.parse(raw);
    final lives = data is Map && data['lives'] is List
        ? data['lives'] as List
        : null;
    if (lives == null || lives.isEmpty) {
      throw Exception('电视源包格式错误（缺 lives 数组或为空）');
    }
    final entries = <Map<String, dynamic>>[];
    for (final l in lives) {
      if (l is! Map) continue;
      final url = (l['url'] ?? '').toString().trim();
      if (url.isEmpty) continue;
      entries.add({
        'name': (l['name'] ?? e.name).toString(),
        'url': url,
        'ua': (l['ua'] ?? '').toString(),
        'epg': (l['epg'] ?? '').toString(),
        'marketId': e.id,
        'marketVer': e.version,
      });
    }
    if (entries.isEmpty) throw Exception('电视源包内无有效地址');
    // 双维度去重（2026-10-14 叠加根修第二层，见 liveKeepExisting 注释）
    final kept = liveKeepExisting(
      GStorage.site.get('liveProfiles') as List? ?? const [],
      e.id,
      entries.map((m) => m['url'].toString()).toSet(),
    );
    GStorage.site.put('liveProfiles', [...kept, ...entries]);
    SiteBackup.save(); // site box 直写点进 JSON 快照（崩溃兜底，勿漏）
    GStorage.setting.put(SettingBoxKey.customLiveUrl, entries.first['url']);
    debugPrint(
      '[market] live package ${e.id} installed: '
      '${entries.length} profiles (v${e.version})',
    );
  }

  /// live 条目已装版本（liveProfiles 内 marketId 匹配；null = 未装）。
  /// 更新判定：包版本 > 已装版本。
  static String? liveInstalledVersion(String id) {
    for (final p in (GStorage.site.get('liveProfiles') as List? ?? const [])) {
      if (p is Map && p['marketId'].toString() == id) {
        return p['marketVer']?.toString();
      }
    }
    return null;
  }

  /// 电视源包安装的存量保留过滤（纯函数，单测锁定）：双维度去重——
  /// ①marketId：同条目整包替换；②URL：2026-10-14 叠加根修——历史上源
  /// 管理编辑整表重写会剥离 marketId（旧版 _saveLiveProfiles 只写 4 字段），
  /// 剥离后市场重装按 id 匹配不到旧条目 → 每装一次 append 一份同址条目
  /// 无限叠加（用户实锤）；按包内 URL 剔除同址旧条目，自愈已叠加存量
  static List<Map<String, dynamic>> liveKeepExisting(
    List<dynamic> existing,
    String marketId,
    Set<String> incomingUrls,
  ) =>
      existing
          .whereType<Map>()
          .map(Map<String, dynamic>.from)
          .where((m) =>
              m['marketId'] != marketId &&
              !incomingUrls.contains(m['url']?.toString() ?? ''))
          .toList();

  // ============ 服务包（type=server，应用类条目）============

  /// 市场条目对应的服务配置 id（安装态判定与 tab 侧推算的公共约定）
  static String serverServiceId(String entryId) => 'svc-mkt-$entryId';

  /// 安装服务包：zip（含包内 `dsplayer-server.json` manifest）解压到
  /// sdcard/dsplayer/server/node/（覆盖式，代码文件更新、数据目录保留），
  /// 再按 manifest 自动创建服务配置（由 nodejs 运行时插件启动；已存在
  /// 跳过——更新场景服务配置不变，重装即生效）。
  static Future<void> installServerPackage(
    MarketEntry e,
    String zipPath,
  ) async {
    final bytes = await File(zipPath).readAsBytes();
    final arch = archive.ZipDecoder().decodeBytes(bytes);
    // manifest：zip 根部 server.json（2026-09-20 用户定名，唯一形态）
    Map<String, dynamic>? manifest;
    for (final f in arch) {
      if (f.isFile && f.name == 'server.json') {
        final m = JsonUtils.parse(utf8.decode(f.content as List<int>));
        if (m is Map) manifest = Map<String, dynamic>.from(m);
        break;
      }
    }
    if (manifest == null) {
      throw Exception('服务包缺根部 server.json manifest');
    }
    final workDir = (manifest['workDir'] ?? '').toString();
    final entry = (manifest['entry'] ?? 'index.js').toString();
    if (workDir.isEmpty) throw Exception('manifest 缺 workDir');
    final port = int.tryParse(manifest['port']?.toString() ?? '') ?? 0;
    // runtime 分叉（2026-10-16 EPG-SERVICE 批次）：'php' = php -S 内置
    // 服务器形态（入口 router.php，_SERVER 语义完整、PHP_BINARY 可用）；
    // 缺省 'node' 维持原语义（node24 直跑入口）
    final runtime =
        (manifest['runtime'] ?? 'node').toString().toLowerCase().trim();
    final isPhp = runtime == 'php';
    // autoStart 可选声明（缺省 false 维持原语义；EPG 服务类低频后端适合
    // 自启——用户装完即可用，无需每次手动拉起）
    final autoStart = manifest['autoStart'] == true;

    // 解压到 server/node 或 server/php（覆盖式；server.json 过滤不落盘）
    final roots = await ServiceManager.resolveRoots();
    final subDir = isPhp ? 'php' : 'node';
    final dest = Directory('${roots.sdcard}/dsplayer/server/$subDir');
    await dest.create(recursive: true);
    for (final f in arch) {
      if (!f.isFile) continue;
      final rel = f.name;
      // 路径穿越防呆；根部 server.json 是安装指令不入盘——服务目录里
      // 留着只会误导用户手改
      if (rel.contains('..') || rel == 'server.json') continue;
      final out = File('${dest.path}/$rel');
      await out.parent.create(recursive: true);
      await out.writeAsBytes(f.content as List<int>, flush: true);
    }

    // 自动创建服务配置（已存在跳过：更新场景服务配置保持用户编辑）
    final svcId = serverServiceId(e.id);
    if (ServiceManager.byId(svcId) != null) {
      debugPrint('[market] server ${e.id}: service $svcId exists, skip');
      return;
    }
    if (isPhp) {
      if (port <= 0) throw Exception('runtime=php 的服务包必须声明 port');
      // 入口 = router（相对路径；ServiceManager 以 workDir 为 CWD 启动，
      // php -S 的 router 参数按 CWD 解析）。docroot 缺省即 CWD。
      ServiceManager.add(
        ServiceConfig(
          id: svcId,
          name: (manifest['serviceName'] ?? e.name).toString(),
          executable: '__plugin:php__/bin/php',
          params: '-S 0.0.0.0:$port $entry',
          workDir: '__sdcard__dsplayer/server/$subDir/$workDir',
          env: const {},
          pidFile: '__filesDir__/services/$svcId.pid',
          autoStart: autoStart,
          keepAlive: false,
          healthType: 'tcp',
          healthPort: port,
          desc: (manifest['desc'] ?? '').toString(),
        ),
      );
      debugPrint(
          '[market] server package ${e.id} installed (php -S :$port) → $svcId');
      return;
    }
    // executable 按平台键分叉（PC-PLUGIN-DESIGN §4.3-5）：win32 布局是
    // bin/node.exe（nodejs-win 独立条目与实体名）；Android 维持 musl ELF
    // 名。manifest 可声明 executable 显式覆盖，与 binaries 声明同口径
    // 归一（兼容 bin/ 前缀双布局，防拼出 bin/bin 死路径）。占位符指实体
    // 真实目录名（win 包 nodejs-win，2026-10-09 实锤）
    var manifestExec = (manifest['executable'] ?? '')
        .toString()
        .replaceAll('\\', '/');
    if (manifestExec.startsWith('bin/')) {
      manifestExec = manifestExec.substring('bin/'.length);
    }
    final isWin = BinaryPluginInfo.platformKey() == 'win32';
    final nodeBinRel = manifestExec.isNotEmpty
        ? manifestExec
        : isWin
        ? 'node.exe'
        : 'node24-arm64';
    final nodePlugin = isWin ? 'nodejs-win' : 'nodejs';
    ServiceManager.add(
      ServiceConfig(
        id: svcId,
        name: (manifest['serviceName'] ?? e.name).toString(),
        executable: '__plugin:${nodePlugin}__/bin/$nodeBinRel',
        params: '__sdcard__dsplayer/server/node/$workDir/$entry',
        workDir: '__sdcard__dsplayer/server/node/$workDir',
        env: const {},
        pidFile: '__filesDir__/services/$svcId.pid',
        autoStart: autoStart,
        keepAlive: false,
        healthType: port > 0 ? 'tcp' : null,
        healthPort: port > 0 ? port : null,
        desc: (manifest['desc'] ?? '').toString(),
      ),
    );
    debugPrint('[market] server package ${e.id} installed → $svcId');
  }

  /// 服务包本地导入入口（非市场，2026-09-28 全类型本地导入）：服务 id 按
  /// server.json 内容 md5 定——同包重复导入幂等（已存在跳过、保用户编辑），
  /// 不同包各建服务互不干扰；与市场条目（svc-mkt-<条目id>）空间隔离
  static Future<void> installServerPackageLocal(
    String zipPath, {
    String? name,
  }) async {
    final bytes = await File(zipPath).readAsBytes();
    final arch = archive.ZipDecoder().decodeBytes(bytes);
    String? serverJson;
    for (final f in arch) {
      if (f.isFile && f.name == 'server.json') {
        serverJson = utf8.decode(f.content as List<int>);
        break;
      }
    }
    if (serverJson == null) {
      throw Exception('服务包缺根部 server.json manifest');
    }
    final id =
        'local-server-${crypto.md5.convert(utf8.encode(serverJson)).toString().substring(0, 8)}';
    await installServerPackage(
      MarketEntry(
        id: id,
        name: name ?? '本地服务包',
        version: '',
        type: kMarketTypeServer,
        url: zipPath,
      ),
      zipPath,
    );
  }

  /// 电视源包本地导入入口（非市场）：固定 id `local-live`——重复导入整包
  /// 替换本通道旧条目（与市场条目互不干扰），首个地址启用
  static Future<void> installLivePackageLocal(
    String raw, {
    String? name,
  }) async {
    await installLivePackage(
      MarketEntry(
        id: 'local-live',
        name: name ?? '本地电视源包',
        version: '',
        type: kMarketTypeLive,
        url: '',
      ),
      raw,
    );
  }

  // ============ 源码包（type=source，应用类条目，2026-09-28）============

  /// source 条目安装记录键（setting box；sourceInstalledVersion 消费）。
  /// 源码包无本地插件实体/服务配置可探测，安装态以记录为准
  static String sourceInstallKey(String entryId) => 'market_source_$entryId';

  /// source 条目已装版本（null = 未装）。更新判定：市场版本 > 已装版本
  static String? sourceInstalledVersion(String id) {
    final v = GStorage.setting.get(sourceInstallKey(id))?.toString();
    return (v == null || v.isEmpty) ? null : v;
  }

  /// 安装源码包：解压到 sdcard/dsplayer/spider/（覆盖式，更新语义；包根
  /// source.json 声明 `"target":"dsplayer"` 时按包内路径落 dsplayer 树，
  /// 可含 server/ 等配套目录）+ 写安装记录。返回落盘文件数（日志/排查用）。
  /// 本地源引擎进入对应页面时扫描目录自动入库，此处无需通知刷新。
  static Future<int> installSourcePackage(MarketEntry e, String zipPath) async {
    final roots = await ServiceManager.resolveRoots();
    final n = await extractSourcePackage(
      zipPath,
      Directory('${roots.sdcard}/dsplayer/spider'),
    );
    GStorage.setting.put(sourceInstallKey(e.id), e.version);
    debugPrint(
      '[market] source package ${e.id} installed: $n files (v${e.version})',
    );
    return n;
  }

  /// 源码包解压核心（dest 可注入，离线可单测）：缺省包内顶层目录平铺落位
  /// （dr2/dr3/hipy/js 与四个本地源引擎的扫描目录天然同名）。包根
  /// `source.json` 为可选 manifest（对齐 server.json 惯例）：
  /// - `{"dirs":["dr3","js"]}` = 只解压白名单顶层目录；缺省全解压。
  /// - `{"target":"dsplayer"}` = 包内路径即 dsplayer 目录树（`spider/dr3/…`
  ///   → dsplayer/spider/dr3/、`server/…` → dsplayer/server/），源包可同时
  ///   携带 server 侧配套文件；缺省 target=spider（顶层平铺进 spider）。
  static Future<int> extractSourcePackage(
    String zipPath,
    Directory destRoot,
  ) async {
    final bytes = await File(zipPath).readAsBytes();
    final arch = archive.ZipDecoder().decodeBytes(bytes);
    Set<String>? allow;
    var target = 'spider';
    for (final f in arch) {
      if (f.isFile && f.name == 'source.json') {
        final m = JsonUtils.parse(utf8.decode(f.content as List<int>));
        if (m is Map) {
          if (m['dirs'] is List) {
            allow = {for (final d in m['dirs'] as List) d.toString()};
          }
          if (m['target'] is String) target = m['target'] as String;
        }
        break;
      }
    }
    // target=dsplayer 时 destRoot 按约定传 …/dsplayer/spider，落盘根上提一级；
    // 两种形态下 dirs 白名单都按包内顶层目录过滤
    final root = target == 'dsplayer' ? destRoot.parent : destRoot;
    var count = 0;
    for (final f in arch) {
      if (!f.isFile) continue;
      final rel = f.name;
      // 路径穿越防呆；manifest 本身是安装指令不入盘（留着只会误导手改）
      if (rel.contains('..') || rel == 'source.json') continue;
      final top = rel.contains('/') ? rel.split('/').first : '';
      if (allow != null && (top.isEmpty || !allow.contains(top))) continue;
      final out = File('${root.path}/$rel');
      await out.parent.create(recursive: true);
      await out.writeAsBytes(f.content as List<int>, flush: true);
      count++;
    }
    return count;
  }

  // ============ APK 直装原生通道（§6.2，Android 专属，通道归口
  // KernelPluginManager）============

  static Future<String?> installApkFromCache(String path) =>
      KernelPluginManager.installApkFromCache(path);

  static Future<bool> canInstallUnknownApps() =>
      KernelPluginManager.canInstallUnknownApps();

  static Future<bool> openUnknownAppSettings() =>
      KernelPluginManager.openUnknownAppSettings();
}
