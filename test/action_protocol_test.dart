import 'dart:convert' show jsonEncode;

import 'package:ds_player/models/t4/action_config.dart';
import 'package:ds_player/services/t4/action_result.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // ===== dispatchActionResult：§2.4 状态机全分支 =====
  group('dispatchActionResult', () {
    test('null → 静默关闭', () {
      expect(dispatchActionResult(null), isA<CloseResult>());
    });

    test('纯字符串 → toast 关闭', () {
      final r = dispatchActionResult('设置成功');
      expect(r, isA<ToastResult>());
      expect((r as ToastResult).text, '设置成功');
    });

    test('纯字符串含孤立代理 → toast 文案洗干净（2.2.22 配置中心闪退）', () {
      // 蜘蛛 action 回纯文本（非 JSON）时 _parseMaybeJson 原样透传，
      // 孤立代理进 toast 的 Text 排版直接抛 string is not well-formed
      // UTF-16；合法代理对原样保留
      final r = dispatchActionResult('设置成功\uD83D');
      expect(r, isA<ToastResult>());
      expect((r as ToastResult).text, '设置成功\uFFFD');
      final ok = dispatchActionResult('ok\uD83D\uDE00');
      expect((ok as ToastResult).text, 'ok\uD83D\uDE00');
    });

    test('空字符串 → 关闭', () {
      expect(dispatchActionResult(''), isA<CloseResult>());
    });

    test('.error → 错误不关闭', () {
      final r = dispatchActionResult({'error': '授权码错误'});
      expect(r, isA<ErrorResult>());
      expect((r as ErrorResult).text, '授权码错误');
    });

    test('.action 对象 → 链式新 action', () {
      final r = dispatchActionResult({
        'action': {
          'actionId': 'next_step',
          'type': 'input',
          'title': '下一步',
        },
      });
      expect(r, isA<NextActionResult>());
      expect((r as NextActionResult).config.actionId, 'next_step');
    });

    test('.action JSON 串 → 解析后链式', () {
      final r = dispatchActionResult({
        'action': jsonEncode({'actionId': 'a2', 'type': 'msgbox'}),
      });
      expect(r, isA<NextActionResult>());
      expect((r as NextActionResult).config.type, 'msgbox');
    });

    test('__keep__ → 保留弹窗（msg/reset）', () {
      final r = dispatchActionResult({
        'actionId': '__keep__',
        'msg': '设置成功，可继续修改',
        'reset': 1,
      });
      expect(r, isA<KeepResult>());
      final keep = r as KeepResult;
      expect(keep.msg, '设置成功，可继续修改');
      expect(keep.reset, isTrue);
    });

    test('__copy__ → 专项', () {
      final r = dispatchActionResult({
        'actionId': '__copy__',
        'content': 'https://example.com',
      });
      expect(r, isA<SpecialResult>());
      expect((r as SpecialResult).actionId, '__copy__');
    });

    test('code=200 + data.action → 链式', () {
      final r = dispatchActionResult({
        'code': 200,
        'data': {
          'action': {'actionId': 'x', 'type': 'input'},
        },
      });
      expect(r, isA<NextActionResult>());
    });

    test('code=400 → 错误', () {
      final r = dispatchActionResult({'code': 400, 'message': '参数错误'});
      expect(r, isA<ErrorResult>());
    });

    test('仅 toast 的对象 → toast 关闭', () {
      final r = dispatchActionResult({'toast': '已保存'});
      expect(r, isA<ToastResult>());
      expect((r as ToastResult).text, '已保存');
    });

    test('未知对象 → 关闭', () {
      expect(dispatchActionResult({'foo': 1}), isA<CloseResult>());
    });

    test('整包 JSON 串响应 → 先解包再分发', () {
      final r = dispatchActionResult(jsonEncode('来自源侧的文本'));
      expect(r, isA<ToastResult>());
    });
  });

  // ===== ActionConfig 容错解析 =====
  group('ActionConfig.fromJson', () {
    test('完整 input 配置', () {
      final c = ActionConfig.fromJson({
        'actionId': 'push',
        'type': 'input',
        'title': '推送视频',
        'id': 'push',
        'keep': true,
        'button': 4,
        'selectData': '腾讯:=https://v.qq.com,爱奇艺:=https://iqiyi.com',
      });
      expect(c.actionId, 'push');
      expect(c.keep, isTrue);
      expect(c.button, 4);
      expect(c.quickOptions.length, 2);
      expect(c.quickOptions[0].name, '腾讯');
      expect(c.quickOptions[0].value, 'https://v.qq.com');
      expect(c.inputKey, 'push');
    });

    test('字段缺省全容错', () {
      final c = ActionConfig.fromJson({'actionId': 'x', 'type': 'input'});
      expect(c.title, isEmpty);
      expect(c.button, 0);
      expect(c.quickOptions, isEmpty);
    });

    test('字段类型漂移（int 用字符串表示）', () {
      final c = ActionConfig.fromJson({
        'actionId': 'x',
        'type': 'input',
        'timeout': '30000',
        'imageHeight': 1.5,
      });
      expect(c.timeout, 30000);
      expect(c.imageHeight, 1);
    });

    test('未知 type 构造成功（UI 层容错渲染）', () {
      final c = ActionConfig.fromJson({
        'actionId': 'weird',
        'type': 'future_type',
        'customField': 'whatever',
      });
      expect(c.isKnownType, isFalse);
      expect(c.raw['customField'], 'whatever');
    });

    test('非法 JSON 串 → 动作名 fallback', () {
      final c = ActionConfig.fromJson('like');
      expect(c.actionId, 'like');
      expect(c.type, isEmpty);
    });

    test('multiInput 输入项解析 + 提交键回退', () {
      final c = ActionConfig.fromJson({
        'actionId': 'thread',
        'type': 'multiInput',
        'input': [
          {'name': '线程数', 'value': '1', 'inputType': 2},
          {'id': 'pwd', 'name': '密码', 'inputType': 1},
        ],
      });
      expect(c.input.length, 2);
      expect(c.input[0].key, '线程数'); // 无 id 回退 name
      expect(c.input[0].kind, InputKind.number);
      expect(c.input[1].key, 'pwd');
      expect(c.input[1].isPassword, isTrue);
    });

    test('isSpecial：__ 包裹且无 type', () {
      expect(
        ActionConfig.fromJson({'actionId': '__copy__', 'content': 'x'})
            .isSpecial,
        isTrue,
      );
      expect(
        ActionConfig.fromJson({'actionId': '__keep__', 'type': 'input'})
            .isSpecial,
        isFalse,
      );
    });
  });

  // ===== parseSelectData 四种格式 =====
  group('parseSelectData', () {
    test('名:=值 逗号格式（主流）', () {
      final r = parseSelectData('a:=1, b:=2');
      expect(r.map((e) => (e.name, e.value)),
          [('a', '1'), ('b', '2')]);
    });

    test('JSON 数组格式', () {
      final r = parseSelectData(
          jsonEncode([{'name': 'n1', 'value': 'v1'}]));
      expect(r.length, 1);
      expect(r[0].value, 'v1');
    });

    test('特殊选择器占位', () {
      final r = parseSelectData('[folder]');
      expect(r.length, 1);
      expect(r[0].name, contains('文件夹'));
    });

    test('旧格式 名=值|名=值', () {
      final r = parseSelectData('a=1|b=2');
      expect(r.map((e) => (e.name, e.value)),
          [('a', '1'), ('b', '2')]);
    });

    test('空串', () {
      expect(parseSelectData(''), isEmpty);
    });
  });
}
