// MCP 工具面结构守护（docs/agent/MCP-CAPABILITY-DESIGN.md §十一）。
//
// 守护三件事：
// ① 工具声明合法性——名字唯一/小写下划线、schema 恒为合法 object、
//    control 与 readOnly 语义不打架（MCP 客户端会照 annotations 判风险）；
// ② 域覆盖——用户基线「自动化动作支持的功能，MCP 都要能提供」：
//    actionCatalog 里的关键动作必须在工具描述里可发现（app_action 全量
//    目录已覆盖，额外核验高频产品能力有专属结构化工具）；
// ③ 纯函数投影口径——filters/lines/vodList 的 JSON 形态是 AI 消费契约，
//    改字段必须同步改这里（防静默丢字段）。
import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/automation/automation_core.dart';
import 'package:ds_player/services/gateway/mcp_jobs.dart';
import 'package:ds_player/services/gateway/mcp_tool_registry.dart';
import 'package:ds_player/services/gateway/mcp_tools/mcp_shared.dart';
import 'package:ds_player/services/gateway/mcp_tools/system_tools.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

void main() {
  setUpAll(initTestEnv);

  group('工具声明合法性', () {
    test('名字唯一且为 snake_case', () {
      final names = McpToolRegistry.tools.map((t) => t.name).toList();
      expect(names.toSet().length, names.length, reason: '工具名重复');
      final bad = names.where((n) => !RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(n));
      expect(bad, isEmpty, reason: '工具名不合规: $bad');
    });

    test('每个工具都有描述与合法 inputSchema', () {
      for (final t in McpToolRegistry.tools) {
        expect(t.desc.trim(), isNotEmpty, reason: '${t.name} 缺描述');
        expect(t.inputSchema['type'], 'object', reason: '${t.name} schema 非 object');
        expect(t.inputSchema['properties'], isA<Map>(),
            reason: '${t.name} 缺 properties');
        final required = t.inputSchema['required'];
        if (required != null) {
          expect(required, isA<List>(), reason: '${t.name} required 非数组');
          final props = (t.inputSchema['properties'] as Map).keys.toSet();
          for (final r in required as List) {
            expect(props.contains(r), isTrue,
                reason: '${t.name} required 含未声明参数: $r');
          }
        }
      }
    });

    test('annotations：只读工具不得标 destructive，控制工具必须有 readOnlyHint=false', () {
      for (final t in McpToolRegistry.tools) {
        final decl = t.toDeclaration();
        final ann = decl['annotations'] as Map<String, dynamic>;
        expect(ann['readOnlyHint'], isA<bool>(), reason: '${t.name} 缺 readOnlyHint');
        if (t.readOnly) {
          expect(ann['destructiveHint'], isNull,
              reason: '${t.name} 只读却标了 destructive');
        } else {
          expect(ann['readOnlyHint'], isFalse);
        }
        // 默认只读派生：control=false 的工具必须是只读（写工具必须显式 control）
        if (!t.control) {
          expect(t.readOnly, isTrue,
              reason: '${t.name} 非 control 却是写工具（会被无门控调用）');
        }
      }
    });

    test('可见工具受 mcpControlEnabled 门控（默认开：全量可见）', () {
      final visible = McpToolRegistry.visibleTools;
      final controls = McpToolRegistry.tools.where((t) => t.control).length;
      expect(controls, greaterThan(0), reason: '控制工具应存在');
      expect(visible.length, McpToolRegistry.tools.length);
    });

    test('工具面规模与只读/控制划分', () {
      final all = McpToolRegistry.tools;
      expect(all.length, greaterThanOrEqualTo(70), reason: '工具面应成规模');
      final readOnly = McpToolRegistry.readOnlyTools.length;
      expect(readOnly, greaterThan(30), reason: '只读面应足够宽（AI 能看）');
      // 高频只读工具必须存在
      const mustHave = [
        'list_sites',
        'site_home',
        'site_filters',
        'site_category',
        'site_detail',
        'site_search',
        'site_play',
        'fav_list',
        'history_list',
        'playing_now',
        'live_list',
        'music_status',
        'shelf_list',
        'plugins_list',
        'services_list',
        'market_entries',
        'settings_get',
        'logs_read',
        'backup_list',
        'job_list',
        'app_dump',
        'app_status',
      ];
      for (final n in mustHave) {
        final t = McpToolRegistry.byName(n);
        expect(t, isNotNull, reason: '缺高频工具: $n');
      }
      const mustHaveControl = [
        'site_check',
        'site_toggle',
        'site_web_fullscreen',
        'site_add',
        'site_remove',
        'trash_restore',
        'settings_set',
        'service_logs',
        'backup_now',
        'sandbox_exec',
        'write_source',
        'dr3_run',
        'app_action',
        'ui_tap',
      ];
      for (final n in mustHaveControl) {
        final t = McpToolRegistry.byName(n);
        expect(t, isNotNull, reason: '缺工具: $n');
      }
    });
  });

  group('用户基线：自动化能力在 MCP 可发现', () {
    test('app_action 描述含全量动作目录（catalog 直接内嵌）', () {
      final t = McpToolRegistry.byName('app_action')!;
      // 目录逐行 `- name` 形态：抽首词，全部应出现在描述里
      final catalogNames = RegExp(r'^- ([a-z_0-9]+)', multiLine: true)
          .allMatches(AutomationCore.actionCatalog)
          .map((m) => m.group(1)!)
          .toSet();
      expect(catalogNames, isNotEmpty);
      for (final n in catalogNames) {
        expect(t.desc.contains('- $n'), isTrue,
            reason: 'app_action 描述漏动作: $n');
      }
    });

    test('筛选元数据有专属工具（用户明确诉求的缺口）', () {
      final t = McpToolRegistry.byName('site_filters')!;
      expect(t.readOnly, isTrue, reason: '筛选读取是只读能力');
      final props = t.inputSchema['properties'] as Map;
      expect(props.containsKey('siteKey'), isTrue);
      expect(props.containsKey('tid'), isTrue, reason: '应支持按分类只取一组');
      // site_home 也回 filters（两处入口都可用）
      final home = McpToolRegistry.byName('site_home')!;
      expect(home.desc.contains('filters'), isTrue);
      // site_category 支持 ext（筛选取值真正生效的地方）
      final cat = McpToolRegistry.byName('site_category')!;
      expect((cat.inputSchema['properties'] as Map).containsKey('ext'), isTrue);
    });

    test('settings_set 白名单 ⊆ settings_get 可读清单', () {
      final readable = settingsSchema.keys.toSet();
      for (final k in writableSettingKeys) {
        expect(readable.contains(k), isTrue,
            reason: 'settings_set 可写但不可读（无法回读确认）: $k');
      }
      expect(writableSettingKeys.length, greaterThan(10));
    });

    test('adb 语义控件 id 与 MCP ui_tap 同源（新增 id 自动被 MCP 覆盖）', () {
      // 用户铁律（2026-10-20）：新增自动化能力必须 adb 与 MCP 双通道同时具备。
      // UiActions 是唯一注册表——adb 的 `action tap <id>` 与 MCP 的
      // `ui_tap` 都走 UiActions.invoke，因此「页面注册的 id 集合」与
      // 「MCP 能点的 id 集合」天然同一。此用例钉死这条同源契约：
      // 一旦有人给 MCP 另起一套控件注册表，或 adb 侧绕过 UiActions，
      // 双向查表就会不一致而红灯。
      final tap = McpToolRegistry.byName('ui_tap')!;
      final list = McpToolRegistry.byName('ui_list')!;
      expect(tap.control, isTrue, reason: 'ui_tap 是控制工具');
      // ui_list 只是查注册表，但它归 control 组：暴露「当前可点控件」本身
      // 即操作面情报，整套控制面统一受 Pref.mcpControlEnabled 门控。
      // McpToolDef 的 readOnly 由 `!control` 自动派生（不显式传），
      // 故这里是 false——MCP 客户端按「有控制面接触」对待，属既有口径。
      expect(list.control, isTrue, reason: 'ui_list 属控制面组（受同一门控）');
      expect(list.readOnly, isFalse,
          reason: 'readOnly 由 !control 派生；ui_list 归控制组故为 false');
      // ui_tap 只吃 id（不接受坐标）——坐标盲点在 MCP 面同样被禁止
      final tapProps = tap.inputSchema['properties'] as Map;
      expect(tapProps.keys.toSet(), {'id'},
          reason: 'ui_tap 只按语义 id 派发，不得引入 x/y 坐标参数');
      // 两工具描述必须指向同一注册表语义（改实现时提示词也得跟着改）
      expect('${tap.desc}${list.desc}', contains('语义 id'));
      // 源码层对账：control_tools 里两个工具都必须调 UiActions（不得绕过）
      final src = File('lib/services/gateway/mcp_tools/control_tools.dart')
          .readAsStringSync();
      expect(src.contains('UiActions.invoke'), isTrue,
          reason: 'ui_tap 必须经 UiActions.invoke 派发（与 adb action tap 同源）');
      expect(src.contains('UiActions.ids'), isTrue,
          reason: 'ui_list 必须读 UiActions.ids（与 adb action list 同源）');
      // app_action 同理：必须经 AutomationCore（与 adb 广播同一实现）
      expect(src.contains('AutomationCore.handle'), isTrue,
          reason: 'app_action 必须经 AutomationCore.handle 派发');
    });
  });

  group('纯函数投影口径（AI 消费契约）', () {
    test('filtersJson：分类 → 组 → 选项三层完整', () {
      final json = filtersJson({
        '1': const [
          T4FilterGroup(key: 'year', name: '年份', options: [
            T4FilterOption(value: '2024', label: '2024'),
            T4FilterOption(value: '', label: '全部'),
          ]),
        ],
      });
      final groups = (json['1'] as List);
      expect(groups.length, 1);
      final g = groups.first as Map;
      expect(g['key'], 'year');
      expect(g['name'], '年份');
      final opts = g['options'] as List;
      expect(opts.length, 2);
      expect((opts.first as Map)['value'], '2024');
      expect((opts.first as Map)['label'], '2024');
      expect(json.isEmpty, isFalse);
      expect(filtersJson(const {}), isEmpty, reason: '空表恒 {}');
    });

    test('linesJson：线路/选集带下标与 URL', () {
      final lines = linesJson(const [
        T4PlayLine(name: '线路A', episodes: [
          T4Episode(name: '第1集', url: 'http://x/1.m3u8'),
        ]),
        T4PlayLine(name: '线路B', episodes: []),
      ]);
      expect(lines.length, 2);
      expect(lines[0]['index'], 0);
      expect(lines[0]['name'], '线路A');
      final eps = lines[0]['episodes'] as List;
      expect((eps.first as Map)['name'], '第1集');
      expect((eps.first as Map)['url'], 'http://x/1.m3u8');
      expect((lines[1]['episodes'] as List), isEmpty);
    });

    test('vodListJson：id/名/备注（备注空则省略）', () {
      final list = vodListJson([
        T4Vod(vodId: '1', vodName: '甲', vodRemarks: '更新至3'),
        T4Vod(vodId: '2', vodName: '乙'),
      ]);
      expect(list[0]['vod_id'], '1');
      expect(list[0]['vod_remarks'], '更新至3');
      expect(list[1].containsKey('vod_remarks'), isFalse);
    });

    test('spider 路径沙箱：穿越/隐藏/反斜杠一律拒绝，正常段可解析', () {
      expect(McpSourcePaths.resolve('dr3/a.js'), endsWith('/dr3/a.js'));
      for (final bad in ['../x', 'dr3/../../x', 'dr3/.hidden', r'dr3\a.js']) {
        expect(() => McpSourcePaths.resolve(bad), throwsA(isA<StateError>()),
            reason: '应拒绝: $bad');
      }
    });
  });

  group('通用作业表', () {
    setUp(McpJobs.clear);

    test('runWithJobWait：窗口内完成 → done+result，作业表同步落 done', () async {
      final r = await runWithJobWait(
        kind: 'backup',
        waitSec: 3,
        label: 't',
        body: () async => {'bytes': 42},
      );
      expect(r['done'], isTrue);
      expect((r['result'] as Map)['bytes'], 42);
      final job = McpJobs.get(r['jobId'] as String)!;
      expect(job.status, 'done');
      expect(job.result['bytes'], 42);
    });

    test('runWithJobWait：超窗 → done=false + jobId，任务仍在跑并最终落 done', () async {
      final r = await runWithJobWait(
        kind: 'backup',
        waitSec: 1,
        label: 't',
        body: () async {
          await Future<void>.delayed(const Duration(milliseconds: 1600));
          return {'ok': 1};
        },
      );
      expect(r['done'], isFalse);
      expect(r['status'], 'running');
      expect(r['hint'], contains('job_status'));
      final job = McpJobs.get(r['jobId'] as String)!;
      expect(job.isRunning, isTrue, reason: '超窗不取消执行');
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(job.status, 'done', reason: '后台继续跑完');
      expect(job.result['ok'], 1);
    });

    test('runWithJobWait：抛错 → 作业表 failed（异常继续上抛）', () async {
      await expectLater(
        runWithJobWait(
          kind: 'backup',
          waitSec: 2,
          label: 't',
          body: () async => throw StateError('boom'),
        ),
        throwsA(isA<StateError>()),
      );
      final failed = McpJobs.list().where((j) => j.status == 'failed');
      expect(failed, isNotEmpty);
      expect(failed.first.error, contains('boom'));
    });

    test('状态机：running → done（带 result）/ failed / canceled 终态', () {
      final j = McpJobs.create('site_check', 'x');
      expect(j.status, 'running');
      McpJobs.finish(j, result: {'checked': 3});
      expect(j.status, 'done');
      expect(j.progress, 1.0);
      expect(j.result['checked'], 3);
      // 终态不被后写覆盖
      McpJobs.fail(j, 'x');
      expect(j.status, 'done');

      final f = McpJobs.create('backup', 'y');
      McpJobs.fail(f, 'boom');
      expect(f.status, 'failed');
      expect(f.error, 'boom');

      final c = McpJobs.create('site_check', 'z');
      var cancelCalled = false;
      c.onCancel = () => cancelCalled = true;
      expect(McpJobs.cancel(c), isTrue);
      expect(c.status, 'canceled');
      expect(cancelCalled, isTrue);
      // 已完成取消无效
      expect(McpJobs.cancel(j), isFalse);
    });

    test('输出环形缓冲：超上限丢最旧行', () {
      final j = McpJobs.create('exec', 'out');
      for (var i = 0; i < 100; i++) {
        j.append('line-$i-${'x' * 2000}');
      }
      final total = j.output.fold<int>(0, (a, s) => a + s.length);
      expect(total, lessThanOrEqualTo(McpJobs.maxOutputBytes));
      expect(j.output.last, startsWith('line-99-'));
      expect(j.output.first, isNot(startsWith('line-0-')));
    });

    test('LRU：超上限只逐已完成作业，running 保留', () {
      final running = McpJobs.create('exec', 'keep');
      for (var i = 0; i < McpJobs.maxJobs + 4; i++) {
        final j = McpJobs.create('exec', 'j$i');
        McpJobs.finish(j);
      }
      expect(McpJobs.get(running.id), isNotNull, reason: 'running 不得被逐出');
      expect(McpJobs.list().length, lessThanOrEqualTo(McpJobs.maxJobs));
    });
  });
}
