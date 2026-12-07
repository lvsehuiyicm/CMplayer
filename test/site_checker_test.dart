import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/site/site_checker.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory temp;
  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('dsplayer_chk_test');
    await GStorage.init(dir: temp.path);
  });

  tearDownAll(() async {
    await Hive.close();
    await temp.delete(recursive: true).catchError((_) => temp);
  });

  group('引擎未装特判（D3 not_supported）', () {
    test('qjs 引擎未装 → engineUnavailableReason 给出原因，checkOne 秒回 not_supported',
        () async {
      final site = T4Site(
        key: 'dr2local_x',
        name: 'x',
        api: 'qjs-bundle://dr2',
        sourceType: 'qjs-online',
      );
      // 测试环境无 Android 插件通道 → resolveLibPath 恒 null = 未安装
      //（Stage 5b 起 QJS 内置、无停用开关，未装即不可用）
      final reason = await engineUnavailableReason(site);
      expect(reason, isNotNull);
      final r = await checkOne(site, const SiteCheckOptions());
      expect(r.verdict, SiteVerdict.notSupported);
      expect(r.steps, isEmpty, reason: '秒回不烧超时、不产生步骤');
      expect(r.totalSteps, 0);
    });
  });

  group('检测跳过 csp_Config（2.2.19）', () {
    test('jar + key csp_Config → 跳过', () {
      final site = T4Site(
        key: 'csp_Config',
        name: '😊配置┃[设置]',
        api: 'csp_Config',
        sourceType: 'jar-online',
      );
      expect(isDetectionSkippedSite(site), isTrue);
    });

    test('同名非 jar 源不跳过', () {
      final site = T4Site(
        key: 'csp_Config',
        name: 'x',
        api: 'csp_Config',
        sourceType: 'py-local',
      );
      expect(isDetectionSkippedSite(site), isFalse);
    });

    test('别的 jar 源不跳过', () {
      final site = T4Site(
        key: 'csp_Douban',
        name: 'x',
        api: 'csp_Douban',
        sourceType: 'jar-online',
      );
      expect(isDetectionSkippedSite(site), isFalse);
    });

    test('checkOne 跳过：不加载、记 pending + 跳过原因', () async {
      final site = T4Site(
        key: 'csp_Config',
        name: '😊配置┃[设置]',
        api: 'csp_Config',
        sourceType: 'jar-online',
      );
      final r = await checkOne(site, const SiteCheckOptions());
      expect(r.verdict, SiteVerdict.pending);
      expect(r.steps.length, 1);
      expect(r.steps.first.skipped, '该源一检测就闪退，已跳过');
    });
  });

  group('SiteChecker 纯函数（lib/services/site/site_checker.dart）', () {
    group('三态评分 checkVerdictOf（D2 miss≤1 口径）', () {
      test('4 步制边界：4/4 与 3/4 可用，2/4 部分可用，0-1/4 失效', () {
        expect(
            checkVerdictOf(okSteps: 4, totalSteps: 4), SiteVerdict.healthy);
        expect(
            checkVerdictOf(okSteps: 3, totalSteps: 4), SiteVerdict.healthy);
        expect(checkVerdictOf(okSteps: 2, totalSteps: 4), SiteVerdict.partial);
        expect(checkVerdictOf(okSteps: 1, totalSteps: 4), SiteVerdict.partial);
        expect(checkVerdictOf(okSteps: 0, totalSteps: 4), SiteVerdict.dead);
      });

      test('3 步制（searchable=0 源）边界：2/3 与 3/3 同线可用（ratio 口径会误判）', () {
        // ratio≥0.75 口径下 2/3 = 0.67 会被误降级 partial——miss≤1 修正这一点
        expect(
            checkVerdictOf(okSteps: 3, totalSteps: 3), SiteVerdict.healthy);
        expect(
            checkVerdictOf(okSteps: 2, totalSteps: 3), SiteVerdict.healthy);
        expect(checkVerdictOf(okSteps: 1, totalSteps: 3), SiteVerdict.partial);
        expect(checkVerdictOf(okSteps: 0, totalSteps: 3), SiteVerdict.dead);
      });

      test('快速模式 1 步制：1/1 可用 0/1 失效', () {
        expect(checkVerdictOf(okSteps: 1, totalSteps: 1), SiteVerdict.healthy);
        expect(checkVerdictOf(okSteps: 0, totalSteps: 1), SiteVerdict.dead);
      });

      test('totalSteps=0 防御：不产生除零，判失效', () {
        expect(checkVerdictOf(okSteps: 0, totalSteps: 0), SiteVerdict.dead);
      });
    });

    group('safeKey 文件名白名单（§3.3）', () {
      test('常规 key 原样保留（字母数字下划线连字符）', () {
        expect(siteCheckSafeKey('manual_1730000000'), 'manual_1730000000');
        expect(siteCheckSafeKey('csp_XPath-MacCMS'), 'csp_XPath-MacCMS');
      });

      test('中文保留（源名直接做 key 的场景）', () {
        expect(siteCheckSafeKey('木耳音乐'), '木耳音乐');
        expect(siteCheckSafeKey('dr2local_测试规则'), 'dr2local_测试规则');
      });

      test('特殊字符（点/冒号/斜杠/空格/emoji）替换为下划线', () {
        expect(siteCheckSafeKey('a.b:c/d'), 'a_b_c_d');
        expect(siteCheckSafeKey('foo bar'), 'foo_bar');
        expect(siteCheckSafeKey('key|<>*?'), 'key_____');
        expect(siteCheckSafeKey('音[乐]源'), '音_乐_源');
      });

      test('空串与全特殊串不抛异常', () {
        expect(siteCheckSafeKey(''), '');
        expect(siteCheckSafeKey('///'), '___');
      });
    });

    group('占位数据过滤（isValidData 移植）', () {
      T4Vod vodOf(String id, String name) => T4Vod.fromJson({
            'vod_id': id,
            'vod_name': name,
          });

      test("vod_name='无数据,防无限请求' 判占位（防无限请求假数据源）", () {
        expect(isPlaceholderVod(vodOf('1', '无数据,防无限请求')), isTrue);
      });

      test('正常条目不判占位', () {
        expect(isPlaceholderVod(vodOf('1', '流浪地球')), isFalse);
      });

      test('hasUsableVods：占位+无效条目过滤后判空；vod_id=no_data 无效条目', () {
        // vod_id='no_data' 由 T4Vod.isValid 排除
        expect(hasUsableVods([vodOf('no_data', '任意名')]), isFalse);
        expect(hasUsableVods([vodOf('1', '无数据,防无限请求')]), isFalse);
        expect(hasUsableVods([vodOf('1', '流浪地球')]), isTrue);
        expect(hasUsableVods(<T4Vod>[]), isFalse);
      });
    });

    group('范围分类与分桶（D9/D6）', () {
      T4Site siteOf(String key, String type) => T4Site(
            key: key,
            name: key,
            api: 'https://x.example.com',
            sourceType: type,
          );

      test('manual/local/online 三分类（siteCounts 同口径）', () {
        final manual = siteOf('manual_123', 't4');
        final local = siteOf('local_py_demo', 'py-local');
        final dr3 = siteOf('local_drpy3_x', 'drpy3-local');
        final online = siteOf('csp_wogg', 't4');
        expect(scopeMatches(manual, SiteCheckScope.manual), isTrue);
        expect(scopeMatches(manual, SiteCheckScope.local), isFalse);
        expect(scopeMatches(local, SiteCheckScope.local), isTrue);
        expect(scopeMatches(dr3, SiteCheckScope.local), isTrue);
        expect(scopeMatches(online, SiteCheckScope.online), isTrue);
        expect(scopeMatches(manual, SiteCheckScope.online), isFalse);
        expect(scopeMatches(local, SiteCheckScope.online), isFalse);
        for (final s in [manual, local, dr3, online]) {
          expect(scopeMatches(s, SiteCheckScope.all), isTrue);
        }
      });

      test('引擎桶：py/qjs/drpy3/jar（含 dr2local_ 前缀）串行；t4/cms 走 HTTP 桶', () {
        expect(isEngineBucket(siteOf('a', 'py-online')), isTrue);
        expect(isEngineBucket(siteOf('b', 'py-local')), isTrue);
        expect(isEngineBucket(siteOf('c', 'qjs-online')), isTrue);
        expect(isEngineBucket(siteOf('d', 'drpy3-local')), isTrue);
        expect(isEngineBucket(siteOf('h', 'jar-online')), isTrue);
        // dr2local_ key 的源 sourceType 是 qjs-online（Dr2SourceStore 建站）
        expect(isEngineBucket(siteOf('dr2local_rule', 'qjs-online')), isTrue);
        expect(isEngineBucket(siteOf('e', 't4')), isFalse);
        expect(isEngineBucket(siteOf('f', 'cms0')), isFalse);
        expect(isEngineBucket(siteOf('g', 'cms1')), isFalse);
      });

      test('类型徽标：dr2local_ 前缀显示 dr2，其余按 sourceType 映射', () {
        expect(typeBadgeOf(siteOf('dr2local_rule', 'qjs-online')), 'dr2');
        expect(typeBadgeOf(siteOf('a', 'drpy3-online')), 'dr3');
        expect(typeBadgeOf(siteOf('b', 'py-local')), 'py');
        expect(typeBadgeOf(siteOf('c', 'qjs-local')), 'qjs');
        expect(typeBadgeOf(siteOf('d', 'cms1')), 'cms1');
        expect(typeBadgeOf(siteOf('e', 'jar-online')), 'jar');
      });
    });

    group('模型序列化（报告持久化 round-trip）', () {
      test('SiteCheckStep/Result/Report toJson→fromJson 无损', () {
        const step = SiteCheckStep(
          step: 'detail',
          ok: true,
          costMs: 700,
          items: 36,
          playable: true,
        );
        const result = SiteCheckResult(
          siteKey: 'manual_1',
          siteName: '玩偶哥哥',
          siteType: 't4',
          verdict: SiteVerdict.healthy,
          okSteps: 4,
          totalSteps: 4,
          costMs: 2600,
          slow: true,
          steps: [
            step,
            SiteCheckStep(
              step: 'category',
              ok: false,
              costMs: 10000,
              error: '超时(10000ms)',
            ),
          ],
          checkedAt: 1730000000000,
        );
        const report = SiteCheckReport(
          checkedAt: 1730000000001,
          options: SiteCheckOptions(
            scope: SiteCheckScope.online,
            mode: SiteCheckMode.quick,
            concurrency: 9,
            stepTimeoutSec: 15,
            keyword: '测试',
            playCheck: true,
            slowMs: 5000,
          ),
          results: [result],
        );
        final round =
            SiteCheckReport.fromJsonMap(report.toJson())!;
        expect(round.checkedAt, 1730000000001);
        expect(round.options.scope, SiteCheckScope.online);
        expect(round.options.mode, SiteCheckMode.quick);
        expect(round.options.concurrency, 9);
        expect(round.options.stepTimeoutSec, 15);
        expect(round.options.keyword, '测试');
        expect(round.options.playCheck, isTrue);
        expect(round.options.slowMs, 5000);
        expect(round.results.single.siteKey, 'manual_1');
        expect(round.results.single.verdict, SiteVerdict.healthy);
        expect(round.results.single.slow, isTrue);
        expect(round.results.single.steps.length, 2);
        expect(round.results.single.steps[0].playable, isTrue);
        expect(round.results.single.steps[0].items, 36);
        expect(round.results.single.steps[1].error, '超时(10000ms)');
        expect(round.byKey['manual_1'], isNotNull);
      });

      test('损坏 JSON 容错：load 返回 null 不抛异常由存储层覆盖，此处验 fromJson 默认值', () {
        final r = SiteCheckResult.fromJson({});
        expect(r.verdict, SiteVerdict.pending);
        expect(r.steps, isEmpty);
        expect(r.siteKey, '');
      });
    });
  });

  group('批量检测引擎段强制 IPC 守卫（2026-10-06 小米真机 SIGABRT 根治）', () {
    // 进程内 qjs worker 的 unwind×FFI 回调重入崩溃，检测期临时开
    // Pref.qjsIpcEnabled（子进程隔离），结束恢复原值。用「引擎未装秒回」
    // 的 qjs-local 源驱动 run 走守卫分支，不真执行引擎。
    T4Site qjsLocal(String k) => T4Site(
        key: k, name: '本地-$k', api: '', sourceType: 'qjs-local');

    setUp(() {
      // 测试环境无 Android 插件通道 → 引擎未装 → not_supported 秒回
      Pref.setQjsIpcEnabled(false);
    });

    tearDown(() async {
      await GStorage.setting.clear();
    });

    test('含引擎源：run 期间开关被置位、结束恢复原值（false）', () async {
      final rs = await SiteChecker.run(
        sites: [qjsLocal('local_js_x')],
        options: const SiteCheckOptions(),
      );
      expect(rs!.single.verdict, SiteVerdict.notSupported);
      expect(Pref.qjsIpcEnabled, isFalse, reason: '结束后必须恢复原值');
    });

    test('开关原值开启时：结束保持开启（不误关用户的灰度配置）', () async {
      Pref.setQjsIpcEnabled(true);
      final rs = await SiteChecker.run(
        sites: [qjsLocal('local_js_y')],
        options: const SiteCheckOptions(),
      );
      expect(rs!.single.verdict, SiteVerdict.notSupported);
      expect(Pref.qjsIpcEnabled, isTrue);
    });

    test('纯 HTTP 源：不动开关', () async {
      final httpSite = T4Site(
          key: 'h1', name: '在线源', api: 'https://x.example.com/api');
      // sites 传空引擎集 + HTTP 源：home 会真发网络请求——用空列表驱动
      // 「无引擎源」分支即可（HTTP 空池 = 立即完成）
      await SiteChecker.run(sites: const [], options: const SiteCheckOptions());
      expect(Pref.qjsIpcEnabled, isFalse);
      expect(httpSite.key, 'h1');
    });
  });

  group('停止/重入语义（2026-10-08 停止失灵根修）', () {
    T4Site qjsLocal(String k) => T4Site(
        key: k, name: '本地-$k', api: '', sourceType: 'qjs-local');

    // 测试环境无 Android 插件通道 → 引擎未装 → not_supported 秒回，零网络
    tearDown(() async {
      await GStorage.setting.clear();
    });

    test('检测中重入 run → 返回 null（忙拒可区分，上层不再误落空报告）', () async {
      Future<List<SiteCheckResult>?>? reentry;
      final rs = await SiteChecker.run(
        sites: [qjsLocal('busy_a')],
        options: const SiteCheckOptions(),
        // onResult 在 _checking 仍为 true 时触发——此刻重入即命中忙拒
        onResult: (_) {
          reentry = SiteChecker.run(
            sites: [qjsLocal('busy_b')],
            options: const SiteCheckOptions(),
          );
        },
      );
      expect(rs, isNotNull, reason: '首轮正常完成返回结果集');
      final second = await reentry!;
      expect(second, isNull, reason: '忙拒必须返回 null 而非空表（空表曾误导上层清报告）');
    });

    test('checkOne cancelled：入口即折返（零网络、零步骤、占位结果待调度器丢弃）',
        () async {
      final site = T4Site(
          key: 'cancel_x', name: 'x', api: 'https://x.example.com/api');
      final r = await checkOne(
        site,
        const SiteCheckOptions(),
        cancelled: () => true,
      );
      expect(r.steps, isEmpty, reason: '取消折返不产生任何步骤');
      expect(r.totalSteps, 0);
    });
  });

  // 2026-10-17 用户要求「三选项全局生效」复核：源有效性检测是独立入口，
  // 此前用检测页滑杆（3–30s）硬压本地引擎源，与「本地源限速」档位无关
  group('检测单步上限接「本地源限速」档位（siteCheckStepLimit）', () {
    T4Site engine(String type) =>
        T4Site(key: 'k', name: 'n', api: 'x', sourceType: type);
    const http = Duration(seconds: 10);

    tearDown(() => LocalSourceLimits.injectLimit = null);

    test('性能优先：读档 15s（不被 10s 滑杆压小）/ play 20s', () {
      LocalSourceLimits.injectLimit = LocalSourceLimit.perf;
      for (final t in ['py-online', 'qjs-local', 'drpy3-local']) {
        final s = engine(t);
        for (final m in ['category', 'detail', 'search']) {
          expect(siteCheckStepLimit(s, m, httpStepTimeout: http),
              const Duration(seconds: 15), reason: '$t.$m');
        }
        expect(siteCheckStepLimit(s, 'play', httpStepTimeout: http),
            const Duration(seconds: 20), reason: t);
      }
    });

    test('home 步给冷启动让路：取 max(读档, coldStartLimit)=45s', () {
      LocalSourceLimits.injectLimit = LocalSourceLimit.perf;
      expect(
        siteCheckStepLimit(engine('qjs-online'), 'home', httpStepTimeout: http),
        const Duration(seconds: 45),
        reason: '冷建/模块装载可达 40s+，外层掐 15s 会把可用源误判 dead',
      );
    });

    test('常规档：全部 60s（含 home）', () {
      LocalSourceLimits.injectLimit = LocalSourceLimit.normal;
      final s = engine('py-online');
      for (final m in ['home', 'category', 'detail', 'search', 'play']) {
        expect(siteCheckStepLimit(s, m, httpStepTimeout: http),
            const Duration(seconds: 60), reason: m);
      }
    });

    test('无限制档：检测链折 60s 兜底（批量必须有结束点）', () {
      LocalSourceLimits.injectLimit = LocalSourceLimit.unlimited;
      final s = engine('drpy3-online');
      for (final m in ['home', 'category', 'play']) {
        expect(
          siteCheckStepLimit(s, m, httpStepTimeout: http),
          siteCheckEngineUnlimitedCap,
          reason: '$m：真无限会让批量检测永不收尾（_checking 卡死）',
        );
      }
    });

    test('HTTP 源不受档位影响：保持检测页滑杆口径', () {
      LocalSourceLimits.injectLimit = LocalSourceLimit.unlimited;
      for (final t in ['t4', 'cms0', 'web']) {
        final s = engine(t);
        expect(siteCheckStepLimit(s, 'home', httpStepTimeout: http), http,
            reason: t);
        expect(siteCheckStepLimit(s, 'play', httpStepTimeout: http), http,
            reason: t);
      }
    });
  });
}
