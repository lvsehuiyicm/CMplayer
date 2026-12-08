import 'package:ds_player/utils/json_utils.dart';

/// 蜘蛛弹窗协议（FongMi `SpiderDialog` 的 Dart 侧镜像，2.2.23）。
///
/// 蜘蛛要弹框时调 `Runtime.dialog(options JSON, callback?)`，宿主按这份
/// options 把框画出来，用户点了按钮后把 `{"button": id, "values": {...}}`
/// 的 JSON 还给蜘蛛；带回调的按钮（`close: false`）按下后先把事件发给蜘蛛，
/// 蜘蛛回一个更新包（换二维码/改文字/标输入框报错），框不关、原地刷新。
///
/// 校验口径与 FongMi `SpiderDialog` 对齐（名字唯一、1~3 个按钮、选项值
/// 唯一、非关闭按钮必须有回调、数值上下限），蜘蛛发来的 JSON 不合规时
/// 整个弹窗失败（服务回 `error` 给原生，蜘蛛 `dialog()` 侧抛错，桥接住
/// 回 `JAR_FAILED`，不杀进程）。
///
/// 选盘列表那一屏（设计图场景①）的映射：协议里没有「行 + 状态药丸」的
/// 列表原语，最接近的是 `select` 下拉（10 个盘作选项）或按钮组（最多
/// 3 个，放不下 10 个盘），所以按 `select` 下拉实现；蜘蛛真发来的 JSON
/// 长什么样目前读不到（二阶段包在站上），以真机实测为准再调映射。
/// 二维码是 `qrcode` 字符串（扫码内容），图片是 `image` 的
/// `data:image/...;base64,...`，两者都按 FongMi 的规则校验。

class SpiderDialogException implements Exception {
  final String message;
  const SpiderDialogException(this.message);
  @override
  String toString() => 'SpiderDialogException: $message';
}

/// 下拉/多选的一个选项（FongMi `Choice`）
class SpiderDialogOption {
  final String value;
  final String label;
  const SpiderDialogOption({required this.value, required this.label});
}

/// 一个输入框（FongMi `Input` 的定义部分；运行态由弹窗 widget 自持）
class SpiderDialogInput {
  /// 输入类型：text / textarea / phone / number / password /
  /// select（下拉单选）/ multiselect（多选）
  final String type;
  final String name;
  final String label;
  final String helperText;
  final bool required;
  final int minLength;
  final int maxLength; // -1 = 不限
  final int minItems;
  final int maxItems; // -1 = 不限
  final List<SpiderDialogOption> options;
  final String initialValue; // 单值型初始值（select 为空 = 未选）
  final List<String> initialValues; // 多选型初始值
  final bool enabled;

  bool get isSelect => type == 'select';
  bool get isMultiselect => type == 'multiselect';
  bool get isMultiline => type == 'textarea';
  bool get isPassword => type == 'password';

  const SpiderDialogInput({
    required this.type,
    required this.name,
    required this.label,
    this.helperText = '',
    this.required = false,
    this.minLength = 0,
    this.maxLength = -1,
    this.minItems = 0,
    this.maxItems = -1,
    this.options = const [],
    this.initialValue = '',
    this.initialValues = const [],
    this.enabled = true,
  });
}

/// 一个按钮（FongMi `ButtonOptions`）
class SpiderDialogButton {
  final String id;
  final String label;

  /// 按下后是否关框（false = 走回调往返，框不关）
  final bool close;

  /// 按下时校验的输入名（空 = 全部输入）
  final Set<String> validate;
  final bool enabled;

  /// 合成按钮：默认「取消」——按下直接关框、不回结果 JSON
  final bool dismiss;

  const SpiderDialogButton({
    required this.id,
    required this.label,
    this.close = true,
    this.validate = const {},
    this.enabled = true,
    this.dismiss = false,
  });
}

/// 弹窗配置（FongMi `SpiderDialog` 的 options JSON）
class SpiderDialogConfig {
  final String title;
  final String message;

  /// 说明文字可复制（FongMi 会在说明下加一个「复制」按钮）
  final bool copyable;

  /// 二维码内容（扫码串；空 = 不显示）
  final String qrcode;

  /// 图片（`data:image/...;base64,...`；空 = 不显示）
  final String image;
  final List<SpiderDialogInput> inputs;
  final List<SpiderDialogButton> buttons;

  /// 可取消（false = 点框外/返回键不关）
  final bool cancelable;

  const SpiderDialogConfig({
    this.title = '',
    this.message = '',
    this.copyable = false,
    this.qrcode = '',
    this.image = '',
    this.inputs = const [],
    this.buttons = const [],
    this.cancelable = true,
  });

  /// options 是 JSON 字符串（原生通道发来的原串）
  factory SpiderDialogConfig.fromJsonString(
    String raw, {
    required bool hasCallback,
  }) {
    final decoded = JsonUtils.parseMap(raw);
    if (decoded == null) {
      throw const SpiderDialogException('弹窗配置不是合法 JSON');
    }
    return SpiderDialogConfig.fromJson(decoded, hasCallback: hasCallback);
  }

  factory SpiderDialogConfig.fromJson(
    Map<String, dynamic> json, {
    required bool hasCallback,
  }) {
    final inputs = _parseInputs(json['inputs']);
    final inputNames = inputs.map((e) => e.name).toSet();
    final buttons =
        _parseButtons(json['buttons'], inputNames, hasCallback: hasCallback);
    final qrcode = _s(json, 'qrcode');
    if (json.containsKey('qrcode') && qrcode.isEmpty) {
      throw const SpiderDialogException('弹窗二维码不能为空字符串');
    }
    final image = _s(json, 'image');
    if (image.isNotEmpty && !_isImageDataUri(image)) {
      throw const SpiderDialogException('弹窗图片必须是 base64 图片 data URI');
    }
    return SpiderDialogConfig(
      title: _s(json, 'title'),
      message: _s(json, 'message'),
      copyable: _b(json, 'copyable'),
      qrcode: qrcode,
      image: image,
      inputs: inputs,
      buttons: buttons,
      cancelable: _b(json, 'cancelable', true),
    );
  }

  static bool _isImageDataUri(String value) =>
      value.startsWith('data:image/') && value.contains(';base64,');
}

/// 蜘蛛的实时更新包（FongMi `applyUpdate` 的 patch JSON）
class SpiderDialogUpdate {
  final String? qrcode;
  final String? message;
  final String? image;

  /// 要改的输入值（名 → 新值；单值是字符串，多选是字符串数组）
  final Map<String, dynamic>? values;

  /// 输入框启用态（名 → 是否启用）
  final Map<String, bool> inputStates;

  /// 按钮启用态（id → 是否启用）
  final Map<String, bool> buttonStates;

  /// 输入框报错（名 → 报错文案，null/空 = 清掉报错）
  final Map<String, String?>? errors;

  /// 本次是否关框（null = 按按下那个按钮的 close 走）
  final bool? close;

  const SpiderDialogUpdate({
    this.qrcode,
    this.message,
    this.image,
    this.values,
    this.inputStates = const {},
    this.buttonStates = const {},
    this.errors,
    this.close,
  });

  /// 更新包里的名字必须都是配置里有的，否则整个更新包作废（FongMi 同款：
  /// 未知输入/按钮直接抛错，框按失败处理）
  factory SpiderDialogUpdate.fromJson(
    Map<String, dynamic> json,
    SpiderDialogConfig config,
  ) {
    final byName = {for (final i in config.inputs) i.name: i};
    final byId = {for (final b in config.buttons) b.id: b};
    final qrcode = json.containsKey('qrcode') ? json['qrcode'] : null;
    if (qrcode != null && qrcode is! String) {
      throw const SpiderDialogException('更新包二维码必须是字符串');
    }
    if (qrcode is String && qrcode.isEmpty) {
      throw const SpiderDialogException('更新包二维码不能为空字符串');
    }
    final image = json.containsKey('image') ? json['image'] : null;
    if (image != null && image is! String) {
      throw const SpiderDialogException('更新包图片必须是字符串');
    }
    if (image is String &&
        image.isNotEmpty &&
        !SpiderDialogConfig._isImageDataUri(image)) {
      throw const SpiderDialogException('更新包图片必须是 base64 图片 data URI');
    }
    Map<String, dynamic>? values;
    if (json.containsKey('values')) {
      final raw = json['values'];
      if (raw is! Map) {
        throw const SpiderDialogException('更新包 values 必须是对象');
      }
      values = {};
      for (final entry in raw.entries) {
        final name = entry.key.toString();
        final input = byName[name];
        if (input == null) {
          throw SpiderDialogException('更新包里有未知输入：$name');
        }
        values[name] = _checkValue(input, entry.value);
      }
    }
    Map<String, bool> readStates(String key, Map<String, dynamic> known) {
      final out = <String, bool>{};
      final raw = json[key];
      if (raw == null) return out;
      if (raw is! List) {
        throw SpiderDialogException('更新包 $key 必须是数组');
      }
      for (final item in raw) {
        if (item is! Map) {
          throw SpiderDialogException('更新包 $key 的项必须是对象');
        }
        final name = item['name']?.toString() ?? item['id']?.toString() ?? '';
        if (!known.containsKey(name)) {
          throw SpiderDialogException('更新包 $key 里有未知项：$name');
        }
        out[name] = _b(Map<String, dynamic>.from(item), 'enabled', true);
      }
      return out;
    }
    Map<String, String?>? errors;
    if (json.containsKey('errors')) {
      final raw = json['errors'];
      if (raw is! Map) {
        throw const SpiderDialogException('更新包 errors 必须是对象');
      }
      errors = {};
      for (final entry in raw.entries) {
        final name = entry.key.toString();
        if (!byName.containsKey(name)) {
          throw SpiderDialogException('更新包 errors 里有未知输入：$name');
        }
        final v = entry.value;
        errors[name] = v == null ? null : v.toString();
      }
    }
    return SpiderDialogUpdate(
      qrcode: qrcode as String?,
      message:
          json.containsKey('message') ? json['message']?.toString() : null,
      image: image as String?,
      values: values,
      inputStates: readStates('inputs', byName),
      buttonStates: readStates('buttons', byId),
      errors: errors,
      close: json.containsKey('close') && json['close'] != null
          ? _b(json, 'close', true)
          : null,
    );
  }
}

/// 组装还给蜘蛛的结果 JSON：`{"button": id, "values": {...}}`
/// （FongMi `inputEvent` 同款；多选的值是字符串数组）
String buildSpiderDialogResult(
  String buttonId,
  Map<String, dynamic> values,
) =>
    JsonUtils.encode({'button': buttonId, 'values': values});

// ============ 解析（校验口径与 FongMi SpiderDialog 对齐） ============

List<SpiderDialogInput> _parseInputs(dynamic raw) {
  if (raw == null) return const [];
  if (raw is! List) {
    throw const SpiderDialogException('弹窗 inputs 必须是数组');
  }
  final inputs = <SpiderDialogInput>[];
  final names = <String>{};
  for (final item in raw) {
    if (item is! Map) {
      throw const SpiderDialogException('弹窗输入项必须是对象');
    }
    final json = Map<String, dynamic>.from(item);
    final name = _s(json, 'name');
    if (name.isEmpty || !names.add(name)) {
      throw const SpiderDialogException('弹窗输入名必须非空且唯一');
    }
    final type = _s(json, 'type', 'text');
    if (!_kInputTypes.contains(type)) {
      throw SpiderDialogException('不支持的弹窗输入类型：$type');
    }
    final multiple = type == 'multiselect';
    final options = (multiple || type == 'select')
        ? _parseOptions(json['options'])
        : const <SpiderDialogOption>[];
    final min = _limit(json, multiple ? 'minItems' : 'minLength', 0);
    final max = _limit(
      json,
      multiple ? 'maxItems' : 'maxLength',
      -1,
    );
    if (max >= 0 && max < min) {
      throw const SpiderDialogException('弹窗输入上下限不合法');
    }
    final value = json['value'];
    String initialValue = '';
    var initialValues = const <String>[];
    if (multiple) {
      initialValues = _checkStringArray(value ?? const [], name);
      for (final v in initialValues) {
        if (!_isKnownOption(options, v)) {
          throw SpiderDialogException('多选初始值不在选项里：$v');
        }
      }
    } else if (value != null) {
      if (value is! String) {
        throw const SpiderDialogException('弹窗输入值必须是字符串');
      }
      initialValue = value;
      if (type == 'select' &&
          initialValue.isNotEmpty &&
          !_isKnownOption(options, initialValue)) {
        throw SpiderDialogException('下拉初始值不在选项里：$initialValue');
      }
    }
    inputs.add(SpiderDialogInput(
      type: type,
      name: name,
      label: _s(json, 'label', name),
      helperText: _s(json, 'helperText'),
      required: _b(json, 'required'),
      minLength: multiple ? 0 : min,
      maxLength: multiple ? -1 : max,
      minItems: multiple ? min : 0,
      maxItems: multiple ? max : -1,
      options: options,
      initialValue: initialValue,
      initialValues: initialValues,
      enabled: _b(json, 'enabled', true),
    ));
  }
  return inputs;
}

const _kInputTypes = {
  'text',
  'textarea',
  'phone',
  'number',
  'password',
  'select',
  'multiselect',
};

List<SpiderDialogOption> _parseOptions(dynamic raw) {
  if (raw is! List || raw.isEmpty) {
    throw const SpiderDialogException('下拉/多选至少要有一个选项');
  }
  final options = <SpiderDialogOption>[];
  final values = <String>{};
  for (final item in raw) {
    if (item is! Map) {
      throw const SpiderDialogException('弹窗选项必须是对象');
    }
    final json = Map<String, dynamic>.from(item);
    final value = json['value']?.toString() ?? '';
    if (value.isEmpty || !values.add(value)) {
      throw const SpiderDialogException('弹窗选项值必须非空且唯一');
    }
    final label = json.containsKey('label')
        ? json['label']?.toString() ?? ''
        : value;
    if (label.isEmpty) {
      throw const SpiderDialogException('弹窗选项文案必须非空');
    }
    options.add(SpiderDialogOption(value: value, label: label));
  }
  return options;
}

List<SpiderDialogButton> _parseButtons(
  dynamic raw,
  Set<String> inputNames, {
  required bool hasCallback,
}) {
  if (raw == null) {
    // 没给按钮 = 默认「确定 + 取消」（FongMi 同款；取消直接关框不回结果）
    return [
      SpiderDialogButton(
        id: 'ok',
        label: '确定',
        validate: inputNames,
      ),
      const SpiderDialogButton(id: '', label: '取消', dismiss: true),
    ];
  }
  if (raw is! List || raw.isEmpty || raw.length > 3) {
    throw const SpiderDialogException('弹窗按钮要 1~3 个');
  }
  final buttons = <SpiderDialogButton>[];
  final ids = <String>{};
  for (final item in raw) {
    if (item is! Map) {
      throw const SpiderDialogException('弹窗按钮必须是对象');
    }
    final json = Map<String, dynamic>.from(item);
    final id = _s(json, 'id');
    final label = _s(json, 'label');
    if (id.isEmpty || label.isEmpty || !ids.add(id)) {
      throw const SpiderDialogException('弹窗按钮 id/文案必须非空且唯一');
    }
    final close = _b(json, 'close', true);
    if (!close && !hasCallback) {
      throw const SpiderDialogException('不关闭的弹窗按钮需要蜘蛛回调');
    }
    final validate = <String>{};
    final rawValidate = json['validate'];
    if (rawValidate is List) {
      for (final name in rawValidate) {
        final n = name.toString();
        if (!inputNames.contains(n)) {
          throw SpiderDialogException('弹窗按钮校验了未知输入：$n');
        }
        validate.add(n);
      }
    } else {
      validate.addAll(inputNames);
    }
    buttons.add(SpiderDialogButton(
      id: id,
      label: label,
      close: close,
      validate: validate,
      enabled: _b(json, 'enabled', true),
    ));
  }
  return buttons;
}

/// 校验一个值合不合某输入的规矩（初始值与更新包共用）；返回原值
dynamic _checkValue(SpiderDialogInput input, dynamic value) {
  if (input.isMultiselect) {
    final list = _checkStringArray(value ?? const [], input.name);
    for (final v in list) {
      if (!_isKnownOption(input.options, v)) {
        throw SpiderDialogException('多选值不在选项里：$v');
      }
    }
    return list;
  }
  if (value is! String) {
    throw const SpiderDialogException('弹窗输入值必须是字符串');
  }
  if (input.isSelect && value.isNotEmpty && !_isKnownOption(input.options, value)) {
    throw SpiderDialogException('下拉值不在选项里：$value');
  }
  return value;
}

List<String> _checkStringArray(dynamic value, String name) {
  if (value is! List) {
    throw SpiderDialogException('弹窗多选值必须是字符串数组：$name');
  }
  final out = <String>[];
  final seen = <String>{};
  for (final item in value) {
    if (item is! String || item.isEmpty || !seen.add(item)) {
      throw SpiderDialogException('弹窗多选值必须是非空唯一字符串：$name');
    }
    out.add(item);
  }
  return out;
}

bool _isKnownOption(List<SpiderDialogOption> options, String value) =>
    options.any((e) => e.value == value);

int _limit(Map<String, dynamic> json, String key, int fallback) {
  if (!json.containsKey(key)) return fallback;
  final v = json[key];
  if (v is int) return v < 0 ? fallback : v;
  if (v is num) {
    final i = v.toInt();
    return (v.toDouble() == i.toDouble() && i >= 0) ? i : fallback;
  }
  if (v is String) return int.tryParse(v) ?? fallback;
  return fallback;
}

String _s(Map<String, dynamic> json, String key, [String def = '']) {
  final v = json[key];
  return v == null ? def : v.toString();
}

bool _b(Map<String, dynamic> json, String key, [bool def = false]) {
  final v = json[key];
  if (v is bool) return v;
  if (v is int) return v != 0;
  if (v is String) return v == '1' || v.toLowerCase() == 'true';
  return def;
}
