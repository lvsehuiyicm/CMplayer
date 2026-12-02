import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show PlatformDispatcher;

import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode, visibleForTesting;

/// 匿名使用统计上报（百度统计 hm.gif 打点，协议依据 DISCLAIMER.md §9.1）。
/// 2026-12-03 用户决定拿掉：`enabled` 恒 false，上报不再发出。
///
/// 机制（2026-10-15 用户拍板，多轮收敛后的最终形态）：
/// - **触发**：零调度埋点式（无定时器、无轮询、无后台任务）——由功能埋点
///   [onFeatureUse] 搭车真实使用路径（进详情页/起播/进电视 tab/切台/进
///   阅读器/音乐起播），命中时做一次整数比较，绝大多数情况立即返回；
/// - **两条一组（真实行为映射，2026-10-15 用户确认）**：每次「打卡」配一条
///   「推进」事件——① 第 1 条（打卡 PV）：距上次打卡满 [minInterval]（10
///   小时）时发出，承担 UV 计数；② 第 2 条（推进 PV）：本组打卡后、发生新
///   的真实行为且距打卡满 [advanceMinInterval]（2 分钟）时发出（每组至多
///   1 条）——让该会话在第三方统计里呈现 2 个真实页面（非跳出）且时长 =
///   两次真实行为的间隔。两条都只对应用户真实操作，不做任何凑数补发；
/// - **失败语义**：异常全吞、不重试——打卡无论成败均记录时间（间隔硬约束），
///   推进事件不重复补发，等下一个周期随埋点自然再试；
/// - **访客身份（hca/HMACCOUNT）**：百度统计的 UV 去重凭据，由服务端分配
///   （响应 Set-Cookie 下发），本地持久化并在后续请求以 `hca` 参数 + Cookie
///   头回带；首访无值省略（hm.js 同款时序）。不采集任何设备标识，清数据/
///   重装即新访客（与浏览器清 cookie 同口径）；
/// - **协议对齐**（2026-10-15 源码级核实）：参数集对齐官方 hm.js(1.3.2) 的
///   上报协议（脚本内 `ra` 合法参数清单：hca cc cf ci ck cl cm cp cu cw ds
///   vl ep et ja ln lo lt rnd si su v cv lv api sn r ww p u tt）；`v` 为脚本
///   版本，`et=0` 页面浏览事件伴随 `tt`（标题位），`lv` = 1 首访 / 2 回访，
///   `u` = 页面 URL（本应用用锚点区分页面：#detail/#play/#live/#reader/#music）；
/// - **静默**：独立 HttpClient（不挂 T4/dio 拦截器链、不进业务日志），超时
///   5s、异常全吞，绝不影响功能与 UI；
/// - [siteId] 为空 = 整功能 no-op。
abstract final class TrafficStat {
  /// 百度统计站点 ID（tongji.baidu.com 添加站点后「获取代码」的 hm.js? 后缀）
  static const String siteId = 'df18b9dbb18079d95d8666b7e4498251';

  /// 统计开关的**有效值**（2026-12-03 用户决定拿掉匿名统计：恒关，
  /// 调用点留作 no-op）。
  static bool get enabled => false;

  /// 页面 URL 基址（u 参数与 Referer 头；实际页面以锚点区分，见 [onFeatureUse]）
  static const String pageUrl = 'https://github.com/hjdhnx';

  /// 打卡最小间隔：距上次打卡满 10 小时才可再打卡（活跃设备每天最多 2~3 组，
  /// 每组两条，比自然日口径采样更细，且间隔天然把请求打散）。
  static const Duration minInterval = Duration(hours: 10);

  /// 推进事件与打卡的最小间隔：兼顾「真实时长下限」与「两条不成对紧贴出现」
  /// （间隔不足视为单行为会话，如实记跳出，不补发）。
  static const Duration advanceMinInterval = Duration(minutes: 2);

  static bool _reporting = false; // 上报执行中（防并发重入；完成即复位）
  static bool _advancePending = false; // 本组推进名额（打卡发出后置真）
  static int _groupAtMs = 0; // 本组打卡发出时刻（推进间隔基准）

  /// 功能埋点入口（挂真实使用路径，见各调用点注释）。
  /// [page] 为页面锚点（如 `#detail`）——合并进 u 参数区分页面维度。
  /// 命中时只做整数比较与本地状态判断，绝大多数情况立即返回。
  static void onFeatureUse(String page) {
    // 用户开关优先（已授权可关）；未授权恒开（见 [enabled]）
    if (!enabled) return;
    if (siteId.isEmpty || _reporting) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    // 第 2 条（推进 PV）：本组名额未用且距本组打卡满最小间隔
    if (shouldAdvance(
      pending: _advancePending,
      nowMs: now,
      groupAtMs: _groupAtMs,
    )) {
      _advancePending = false; // 先消费名额（防重复）
      unawaited(_report(page, advance: true));
      return;
    }
    // 第 1 条（打卡 PV）：距上次打卡满 10 小时
    if (!shouldReport(nowMs: now, lastMs: Pref.statLastReportMs)) return;
    _advancePending = true; // 本组配一个推进名额
    _groupAtMs = now;
    unawaited(_report(page, advance: false));
  }

  /// 打卡间隔判定（纯函数便于单测）：从未打卡过（≤0）或距上次已达 [minInterval]。
  @visibleForTesting
  static bool shouldReport({required int nowMs, required int lastMs}) =>
      lastMs <= 0 || nowMs - lastMs >= minInterval.inMilliseconds;

  /// 推进事件判定（纯函数便于单测）：本组名额未用且距打卡满 [advanceMinInterval]。
  @visibleForTesting
  static bool shouldAdvance({
    required bool pending,
    required int nowMs,
    required int groupAtMs,
  }) =>
      pending && nowMs - groupAtMs >= advanceMinInterval.inMilliseconds;

  /// [advance] = true 为推进事件（不更新打卡时间、不影响 10 小时门）。
  static Future<void> _report(String page, {required bool advance}) async {
    // 双保险：进入上报前再查一次（埋点与上报之间可能被用户关闭）
    if (!enabled) return;
    if (_reporting) return;
    _reporting = true;
    HttpClient? client;
    try {
      final cookie = Pref.statVisitCookie;
      final (w, h) = _screenSize();
      final uri = Uri.https(
        'hm.baidu.com',
        '/hm.gif',
        buildParams(
          page: page,
          rnd: Random().nextInt(1 << 31),
          sn: Random().nextInt(1 << 31),
          screenW: w,
          screenH: h,
          hca: cookie,
          firstVisit: Pref.statLastReportMs <= 0,
        ),
      );
      client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 5));
      req.headers.set(HttpHeaders.userAgentHeader, _userAgent());
      req.headers.set(HttpHeaders.refererHeader, '$pageUrl$page');
      if (cookie.isNotEmpty) {
        req.headers.set(HttpHeaders.cookieHeader, 'HMACCOUNT=$cookie');
      }
      final resp = await req.close().timeout(const Duration(seconds: 5));
      for (final sc
          in resp.headers[HttpHeaders.setCookieHeader] ?? const <String>[]) {
        final m = RegExp(r'HMACCOUNT=([0-9A-Fa-f]{8,32})').firstMatch(sc);
        if (m != null) {
          Pref.setStatVisitCookie(m.group(1)!);
          break;
        }
      }
      await resp.drain<void>();
      if (kDebugMode) {
        debugPrint(
          '[TrafficStat] reported ${advance ? 'advance' : 'visit'} $page, '
          'first=${cookie.isEmpty}',
        );
      }
    } catch (e) {
      // 统计失败绝不能影响任何功能：网络/解析异常全吞（离线用户零感知）
      if (kDebugMode) debugPrint('[TrafficStat] skipped: $e');
    } finally {
      client?.close(force: true);
      // 仅打卡更新「上次打卡时间」（10 小时门只跟打卡走；推进事件不干扰）；
      // 无论成败均记录：失败不立即重试，等下个周期随埋点自然再试
      if (!advance) {
        try {
          Pref.setStatLastReportMs(DateTime.now().millisecondsSinceEpoch);
        } catch (_) {}
      }
      _reporting = false;
    }
  }

  /// 上报参数集（纯函数便于单测）。键集 = 对外采集面，勿擅自增减——
  /// 「最小采集面」由 test/traffic_stat_test.dart 的键集断言守卫；
  /// 参数名须落在 hm.js 的合法清单内（见类注释），空值省略（hm.js 同款
  /// 序列化：空值不拼进 URL）。
  @visibleForTesting
  static Map<String, String> buildParams({
    required String page,
    required int rnd,
    required int sn,
    required int screenW,
    required int screenH,
    required String hca,
    required bool firstVisit,
  }) {
    final size = '${screenW}x$screenH';
    return {
      if (hca.isNotEmpty) 'hca': hca, // 访客身份（HMACCOUNT；首访由服务端分配）
      'si': siteId, // 站点 ID
      'u': '$pageUrl$page', // 当前页 URL（锚点区分页面维度）
      'ds': size, // 屏幕尺寸
      'vl': '$screenH', // 视口高度（应用全屏场景取屏幕高）
      'ww': '$screenW', // 视口宽度
      'cc': '1', // cookie 校验结果（hm.js 实测形态值）
      'ck': '1', // cookie 启用
      'cl': '24-bit', // 色彩深度
      'ln': 'zh-cn', // 语言
      'ja': '0', // java 支持（无）
      'lo': '0', // 页面帧探测标记（非帧场景恒 0）
      'r': '0', // 来源类型（0=直接访问）
      'v': '1.3.2', // 脚本版本（hm.js 当前版本）
      'sn': '$sn', // 会话标识
      'et': '0', // 事件类型：0=页面浏览
      'rnd': '$rnd', // 随机数（服务端防重放过滤）
      'tt': 'DsPlayer', // 页面标题位（et=0 伴随字段）
      'lv': firstVisit ? '1' : '2', // 访客等级：1=首访 / 2=回访
    };
  }

  /// 逻辑像素屏幕尺寸；异常环境兜底固定值。
  static (int, int) _screenSize() {
    try {
      final views = PlatformDispatcher.instance.views;
      if (views.isNotEmpty) {
        final v = views.first;
        final dpr = v.devicePixelRatio;
        if (dpr > 0 && !v.physicalSize.isEmpty) {
          return (
            (v.physicalSize.width / dpr).round(),
            (v.physicalSize.height / dpr).round(),
          );
        }
      }
    } catch (_) {}
    return (1080, 2400);
  }

  /// 常规浏览器 UA（第三方统计只面向浏览器请求；也让后台设备维度可归类）。
  static String _userAgent() {
    if (Platform.isAndroid) {
      return 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
    }
    return 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  }
}
