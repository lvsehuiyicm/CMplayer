import 'package:ds_player/services/jar_plugin/spider_dialog.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // ===== SpiderDialogConfig：解析与默认值 =====
  group('SpiderDialogConfig 解析', () {
    test('完整 options 解析', () {
      const raw = '''
{
  "title": "网盘登录",
  "message": "选择要登录的网盘",
  "copyable": true,
  "cancelable": false,
  "qrcode": "https://pan.quark.cn/s/abc",
  "image": "data:image/png;base64,iVBORw0KGgo=",
  "inputs": [
    {"name": "cookie", "type": "textarea", "label": "Cookie",
     "helperText": "粘贴完整 Cookie", "required": true, "minLength": 10},
    {"name": "disk", "type": "select", "label": "网盘",
     "options": [{"value": "quark", "label": "夸克网盘"},
                 {"value": "uc", "label": "优沙网盘"}],
     "value": "quark"}
  ],
  "buttons": [
    {"id": "ok", "label": "确定", "close": true},
    {"id": "back", "label": "返回", "close": true}
  ]
}
''';
      final config = SpiderDialogConfig.fromJsonString(
        raw,
        hasCallback: false,
      );
      expect(config.title, '网盘登录');
      expect(config.message, '选择要登录的网盘');
      expect(config.copyable, isTrue);
      expect(config.cancelable, isFalse);
      expect(config.qrcode, 'https://pan.quark.cn/s/abc');
      expect(config.image, startsWith('data:image/png;base64,'));
      expect(config.inputs.length, 2);
      final cookie = config.inputs.first;
      expect(cookie.type, 'textarea');
      expect(cookie.required, isTrue);
      expect(cookie.minLength, 10);
      expect(cookie.maxLength, -1);
      final disk = config.inputs.last;
      expect(disk.isSelect, isTrue);
      expect(disk.options.length, 2);
      expect(disk.initialValue, 'quark');
      expect(config.buttons.length, 2);
      expect(config.buttons.first.id, 'ok');
      expect(config.buttons.last.id, 'back');
    });

    test('缺省值：无按钮 → 确定+取消；cancelable 默认 true；类型默认 text', () {
      final config = SpiderDialogConfig.fromJsonString(
        '{"title": "提示", "inputs": [{"name": "v", "label": "值"}]}',
        hasCallback: false,
      );
      expect(config.buttons.length, 2);
      expect(config.buttons.first.id, 'ok');
      expect(config.buttons.first.label, '确定');
      expect(config.buttons.first.dismiss, isFalse);
      expect(config.buttons.last.dismiss, isTrue);
      expect(config.buttons.last.label, '取消');
      expect(config.cancelable, isTrue);
      expect(config.copyable, isFalse);
      expect(config.inputs.single.type, 'text');
      expect(config.inputs.single.label, '值');
    });

    test('非 JSON 串 → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '这不是 JSON',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });
  });

  // ===== 校验（与 FongMi SpiderDialog 对齐） =====
  group('SpiderDialogConfig 校验', () {
    test('输入名重复 → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"inputs": [{"name": "a"}, {"name": "a"}]}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('未知输入类型 → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"inputs": [{"name": "a", "type": "date"}]}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('下拉无选项 → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"inputs": [{"name": "a", "type": "select"}]}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('选项值重复 → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"inputs": [{"name": "a", "type": "select", "options": '
          '[{"value": "x", "label": "甲"}, {"value": "x", "label": "乙"}]}]}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('按钮超过 3 个 → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"buttons": [{"id": "1", "label": "一"}, {"id": "2", "label": "二"},'
          ' {"id": "3", "label": "三"}, {"id": "4", "label": "四"}]}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('不关闭按钮无回调 → 抛错；有回调 → 通过', () {
      const raw =
          '{"buttons": [{"id": "scan", "label": "扫码输入", "close": false}]}';
      expect(
        () => SpiderDialogConfig.fromJsonString(raw, hasCallback: false),
        throwsA(isA<SpiderDialogException>()),
      );
      final config =
          SpiderDialogConfig.fromJsonString(raw, hasCallback: true);
      expect(config.buttons.single.close, isFalse);
    });

    test('按钮校验未知输入 → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"inputs": [{"name": "a"}], "buttons": '
          '[{"id": "ok", "label": "确定", "validate": ["nope"]}]}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('空二维码串 → 抛错；图片非 data URI → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"qrcode": ""}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"image": "https://example.com/a.png"}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('下拉/多选初始值不在选项里 → 抛错', () {
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"inputs": [{"name": "a", "type": "select", "value": "z",'
          ' "options": [{"value": "x", "label": "甲"}]}]}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
      expect(
        () => SpiderDialogConfig.fromJsonString(
          '{"inputs": [{"name": "a", "type": "multiselect",'
          ' "value": ["x", "z"],'
          ' "options": [{"value": "x", "label": "甲"}]}]}',
          hasCallback: false,
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('多选初始值解析', () {
      final config = SpiderDialogConfig.fromJsonString(
        '{"inputs": [{"name": "a", "type": "multiselect",'
        ' "value": ["x"],'
        ' "options": [{"value": "x", "label": "甲"},'
        ' {"value": "y", "label": "乙"}]}]}',
        hasCallback: false,
      );
      final input = config.inputs.single;
      expect(input.isMultiselect, isTrue);
      expect(input.initialValues, ['x']);
      expect(input.minItems, 0);
      expect(input.maxItems, -1);
    });
  });

  // ===== 结果 JSON =====
  group('buildSpiderDialogResult', () {
    test('按钮 + 值组装成 JSON（多选是数组）', () {
      final raw = buildSpiderDialogResult('ok', {
        'cookie': 'abc=123',
        'disks': ['quark', 'uc'],
      });
      final decoded = JsonUtils.parseMap(raw)!;
      expect(decoded['button'], 'ok');
      final values = decoded['values'] as Map;
      expect(values['cookie'], 'abc=123');
      expect(values['disks'], ['quark', 'uc']);
    });
  });

  // ===== 更新包 =====
  group('SpiderDialogUpdate', () {
    SpiderDialogConfig config() => SpiderDialogConfig.fromJsonString(
          '{"title": "扫码登录", "qrcode": "old",'
          ' "inputs": [{"name": "cookie", "type": "text"}],'
          ' "buttons": [{"id": "ok", "label": "确定"},'
          ' {"id": "back", "label": "返回"}]}',
          hasCallback: true,
        );

    test('换二维码 + 改值 + 报错 + 关框', () {
      final update = SpiderDialogUpdate.fromJson(
        {
          'qrcode': 'https://pan.quark.cn/s/new',
          'values': {'cookie': 'new-cookie'},
          'errors': {'cookie': 'Cookie 已过期'},
          'close': false,
        },
        config(),
      );
      expect(update.qrcode, 'https://pan.quark.cn/s/new');
      expect(update.values?['cookie'], 'new-cookie');
      expect(update.errors?['cookie'], 'Cookie 已过期');
      expect(update.close, isFalse);
    });

    test('更新包里有未知输入/按钮 → 抛错', () {
      expect(
        () => SpiderDialogUpdate.fromJson(
          {
            'values': {'nope': 'x'},
          },
          config(),
        ),
        throwsA(isA<SpiderDialogException>()),
      );
      expect(
        () => SpiderDialogUpdate.fromJson(
          {
            'buttons': [
              {'id': 'nope', 'enabled': false},
            ],
          },
          config(),
        ),
        throwsA(isA<SpiderDialogException>()),
      );
    });

    test('启用态更新解析', () {
      final update = SpiderDialogUpdate.fromJson(
        {
          'inputs': [
            {'name': 'cookie', 'enabled': false},
          ],
          'buttons': [
            {'id': 'ok', 'enabled': false},
          ],
        },
        config(),
      );
      expect(update.inputStates, {'cookie': false});
      expect(update.buttonStates, {'ok': false});
      expect(update.close, isNull);
    });
  });
}
