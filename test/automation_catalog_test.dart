// AutomationCore 对账单测（docs/agent/AICHAT-REMOTE-DESIGN.md §4.1/§八 P4）
//
// actionCatalog 是「给 LLM 看的动作文档」，本测试保证它不与
// debug_automation.dart 的实际 case 集漂移：catalog 声明的每个顶层
// action 必须能在源码 switch 里找到同名 case——新增动作漏登记、或
// catalog 写了不存在的动作都会红灯。
import 'dart:io';

import 'package:ds_player/services/automation/automation_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('actionCatalog 与 debug_automation.dart 的 case 集对账（双向）', () {
    final src = File('lib/services/automation/debug_automation.dart').readAsStringSync();
    // M1 注册表化（2026-10-02）：顶层 action 从 switch case 变 map key
    //（四空格缩进的 '<name>': 行）；双标签别名的 m['x'] = m['y']! 行同样
    // 是合法顶层 action；内嵌子命令 switch 的 case 不参与对账
    final keyEntry = RegExp(r"^    '([a-z_0-9]+)':", multiLine: true);
    final aliasEntry = RegExp(r"^    m\['([a-z_0-9]+)'\] = m\[", multiLine: true);
    final cases = <String>{
      ...keyEntry.allMatches(src).map((m) => m.group(1)!),
      ...aliasEntry.allMatches(src).map((m) => m.group(1)!),
    };

    // catalog 里 `- name ...` 形态的动作行（每行只写一个动作名——
    // 合并行只解析首词，会漏登记）
    final catalogActions = RegExp(r'^- ([a-z_0-9]+)', multiLine: true)
        .allMatches(AutomationCore.actionCatalog)
        .map((m) => m.group(1)!)
        .toSet();

    expect(catalogActions, isNotEmpty);
    // 正向：catalog 里每个动作都必须真实存在（写错名/动作被删未同步 → 红灯）
    final unknown = catalogActions.difference(cases);
    expect(unknown, isEmpty,
        reason: 'actionCatalog 声明了不存在的动作: $unknown');
    // 反向（B1/M1：把注释声称的守护变成真守护）：实际动作集漏登记 → 红灯
    final missing = cases.difference(catalogActions);
    expect(missing, isEmpty,
        reason: 'debug_automation 有 ${cases.length} 个动作未进 actionCatalog: $missing');
    // 集合完全互含（量级对账：catalog 覆盖全部实际动作）
    expect(catalogActions.length, cases.length);
  });

  test('catalog 覆盖关键自动化面（防大面漏登记）', () {
    const mustHave = [
      'tab', 'site', 'sitecfg', 'live', 'theme', 'kernel', 'play', 'category',
      'ep', 'lastep', 'line', 'quality', 'speed', 'repeat', 'fs', 'pip',
      'danmu', 'fav', 'controls', 'channel', 'source', 'back', 'exit',
      'dump', 'tap', 'nav', 'logpull', 'svc',
      // B1/M1：产品能力全量补入后的关键面抽检
      'search', 'vodopen', 'install', 'mktinstall', 'sourcecheck', 'sandbox',
      'services', 'pystate', 'pydeps', 'qjs', 'webeval', 'childlock', 'fixad',
      'local_scan', 'binplug', 'srcaction',
      // 服务端托管 Pro 页面（WebView DOM，唯一自动化入口）
      'prowebeval',
    ];
    for (final a in mustHave) {
      expect(AutomationCore.actionCatalog.contains('- $a'), isTrue,
          reason: 'actionCatalog 缺少关键动作: $a');
    }
  });

  test('ActionResult.toJson 形态稳定（MCP/agent 消费契约）', () {
    expect(const ActionResult(true, 'ok').toJson(), {'ok': true, 'message': 'ok'});
    expect(const ActionResult(false, 'x').toJson(),
        {'ok': false, 'message': 'x'});
    // B4/M4：data 可选扩展——null 省略（上两行已验），非 null 带出
    expect(const ActionResult(true, 'ok', data: {'a': 1}).toJson(),
        {'ok': true, 'message': 'ok', 'data': {'a': 1}});
  });

  test('release 动作白名单：高危动作必须不在放行集（外部评估 P0）', () {
    // 2026-10-21 外部安全评估实锤：2.0.2/2.1.1 release 包上 sandbox /
    // factoryreset / agent_cfg / install 全部可经 adb 广播执行。
    // 这里锁住「高危动作绝不在 release 白名单」这一不变式——新增动作若
    // 误入白名单会立刻红灯。
    final src = File('lib/services/automation/debug_automation.dart').readAsStringSync();
    final block = RegExp(
      r'static const Set<String> _releaseAllowed = \{(.*?)\};',
      dotAll: true,
    ).firstMatch(src);
    expect(block, isNotNull, reason: '必须存在 _releaseAllowed 白名单');

    final allowed = RegExp(r"'([a-z_0-9]+)'")
        .allMatches(block!.group(1)!)
        .map((m) => m.group(1)!)
        .toSet();

    // 高危动作清单（外部报告 H-02 列出的集合 + 我方补充）
    const dangerous = {
      'sandbox', 'install', 'plugininstall', 'binplug', 'pywrite', 'pyseed',
      'lock', 'agent_cfg', 'agent_send', 'agent_eval', 'webeval', 'wineval',
      'factoryreset', 'svc', 'marketadd', 'marketdel', 'sitecfg', 'pydeps',
      'pydepsui', 'pykeepalive', 'pysync', 'qjsstress', 'qjsipc', 'actiontest',
      'srcaction', 'safdoc', 'parseseed', 'webapi', 'webautofs',
    };
    final leaked = allowed.intersection(dangerous);
    expect(leaked, isEmpty,
        reason: 'release 白名单里出现了高危动作：$leaked');
  });

  test('release 动作白名单：只含只读诊断动作（白名单总量受控）', () {
    final src = File('lib/services/automation/debug_automation.dart').readAsStringSync();
    final block = RegExp(
      r'static const Set<String> _releaseAllowed = \{(.*?)\};',
      dotAll: true,
    ).firstMatch(src)!.group(1)!;
    final allowed = RegExp(r"'([a-z_0-9]+)'")
        .allMatches(block)
        .map((m) => m.group(1)!)
        .toSet();
    // 白名单必须「小而可审」——超过 20 个就要重新审视每一项的副作用
    expect(allowed.length, lessThanOrEqualTo(20),
        reason: '白名单过大就失去意义，当前 ${allowed.length} 项：$allowed');
    expect(allowed, isNotEmpty);
  });
}