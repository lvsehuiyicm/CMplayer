import 'dart:convert' show base64;
import 'dart:typed_data' show Uint8List;

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/services/jar_plugin/spider_dialog.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// 蜘蛛弹窗 UI（FongMi `SpiderDialog` 的 Flutter 实现，2.2.23）。
///
/// 宿主按蜘蛛发来的 options 把框画出来：标题 / 说明（可复制）/ 二维码 /
/// 图片 / 输入框（text·textarea·phone·number·password·下拉单选·多选）/
/// 1~3 个按钮。用户点按钮后：有关闭的按钮直接回结果 JSON；带回调的按钮
/// （`close: false`，或蜘蛛传了回调时所有按钮）先把事件发给蜘蛛，等蜘蛛
/// 回更新包再原地刷新（换二维码/改文字/标输入框报错/改启用态），更新包说
/// 关才关——与 FongMi `SpiderDialog.onButton/startAction/applyUpdate`
/// 同款状态机。
///
/// 样式按设计图（`spider-dialog-mockup.png` 三场景）：森野晨绿主题色走
/// 当前主题（`AppColors.primary`，不写死 #11998E）、浅色底、大圆角白卡。
/// 弹窗宽走主题定宽 420（`theme_utils.dart` 的 dialogTheme）。
class SpiderDialogView extends StatefulWidget {
  const SpiderDialogView({
    super.key,
    required this.config,
    required this.hasCallback,
    required this.onEvent,
  });

  final SpiderDialogConfig config;
  final bool hasCallback;

  /// 非关闭按钮（或蜘蛛传了回调时任何按钮）按下后发给蜘蛛的事件往返；
  /// 返回蜘蛛的更新 JSON（null/空 = 无更新，按按钮的 close 走）
  final Future<String?> Function(String event) onEvent;

  @override
  State<SpiderDialogView> createState() => _SpiderDialogViewState();
}

class _SpiderDialogViewState extends State<SpiderDialogView> {
  // 输入框运行态（模型只存定义，值/报错/启用态由这里自持）
  final _controllers = <String, TextEditingController>{};
  final _focusNodes = <String, FocusNode>{};
  final _selected = <String, String>{};
  final _checked = <String, Set<String>>{};
  final _errors = <String, String?>{};
  final _inputEnabled = <String, bool>{};
  final _buttonEnabled = <String, bool>{};

  // 实时更新可改的三样（初始值取配置）
  late String _qrcode;
  late String _message;
  late String _image;

  // 回调往返进行中：全部输入/按钮禁用，按下的按钮显示「处理中」
  bool _busy = false;
  String? _busyButtonId;

  @override
  void initState() {
    super.initState();
    _qrcode = widget.config.qrcode;
    _message = widget.config.message;
    _image = widget.config.image;
    for (final input in widget.config.inputs) {
      _inputEnabled[input.name] = input.enabled;
      _errors[input.name] = null;
      _focusNodes[input.name] = FocusNode();
      if (input.isMultiselect) {
        _checked[input.name] = Set.of(input.initialValues);
        _controllers[input.name] =
            TextEditingController(text: _joinLabels(input, _checked[input.name]!));
      } else if (input.isSelect) {
        _selected[input.name] = input.initialValue;
      } else {
        _controllers[input.name] =
            TextEditingController(text: input.initialValue);
      }
    }
    for (final button in widget.config.buttons) {
      _buttonEnabled[button.id] = button.enabled;
    }
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    for (final n in _focusNodes.values) {
      n.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    final primary = AppColors.primary;
    return AlertDialog(
      title: config.title.isEmpty ? null : Text(config.title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_message.isNotEmpty) ...[
              Text(_message, style: TextStyle(color: AppColors.text1)),
              if (config.copyable)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _busy ? null : _copyMessage,
                    child: const Text('复制'),
                  ),
                ),
            ],
            if (_qrcode.isNotEmpty) ...[
              const SizedBox(height: 8),
              Center(child: _qrView(_qrcode)),
              const SizedBox(height: 8),
            ],
            if (_image.isNotEmpty) ...[
              const SizedBox(height: 8),
              Center(child: _imageView(_image)),
              const SizedBox(height: 8),
            ],
            for (final input in config.inputs) ...[
              const SizedBox(height: 8),
              _inputField(input),
            ],
          ],
        ),
      ),
      actions: [
        dialogActionRow([
          for (final button in config.buttons)
            TextButton(
              onPressed: _isButtonActive(button)
                  ? () => _onButton(button)
                  : null,
              style: TextButton.styleFrom(
                foregroundColor: button.dismiss
                    ? AppColors.text2
                    : button.id == config.buttons.first.id
                        ? primary
                        : AppColors.text1,
              ),
              child: Text(
                _busy && _busyButtonId == button.id ? '处理中' : button.label,
              ),
            ),
        ]),
      ],
    );
  }

  bool _isButtonActive(SpiderDialogButton button) =>
      !_busy && (_buttonEnabled[button.id] ?? button.enabled);

  Widget _qrView(String data) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: const BorderRadius.all(Radius.circular(12)),
      ),
      child: QrImageView(data: data, size: 220, backgroundColor: Colors.white),
    );
  }

  Widget _imageView(String dataUri) {
    final bytes = _decodeImage(dataUri);
    if (bytes == null) return const SizedBox.shrink();
    return Image.memory(bytes, height: 220, fit: BoxFit.contain);
  }

  static Uint8List? _decodeImage(String dataUri) {
    try {
      final comma = dataUri.indexOf(',');
      if (comma < 0) return null;
      return base64.decode(dataUri.substring(comma + 1));
    } catch (_) {
      return null;
    }
  }

  void _copyMessage() {
    Clipboard.setData(ClipboardData(text: _message));
    SmartDialog.showToast('已复制');
  }

  Widget _inputField(SpiderDialogInput input) {
    final enabled = (_inputEnabled[input.name] ?? input.enabled) && !_busy;
    final error = _errors[input.name];
    final decoration = InputDecoration(
      labelText: input.label,
      helperText: input.helperText.isEmpty ? null : input.helperText,
      errorText: error,
    );
    if (input.isSelect) {
      return DropdownButtonFormField<String>(
        decoration: decoration,
        initialValue: (_selected[input.name] ?? '').isEmpty
            ? null
            : _selected[input.name],
        items: [
          for (final option in input.options)
            DropdownMenuItem(value: option.value, child: Text(option.label)),
        ],
        onChanged: enabled
            ? (value) {
                setState(() {
                  _selected[input.name] = value ?? '';
                  _errors[input.name] = null;
                });
              }
            : null,
      );
    }
    if (input.isMultiselect) {
      // 只读展示框 + 点开多选弹窗：ClearableTextField 没有 onTap，
      // 用 GestureDetector 接点击、AbsorbPointer 拦住字段本身获焦
      return GestureDetector(
        onTap: enabled ? () => _showMultiChoices(input) : null,
        child: AbsorbPointer(
          child: ClearableTextField(
            controller: _controllers[input.name],
            clearable: false,
            readOnly: true,
            enabled: enabled,
            focusNode: _focusNodes[input.name],
            decoration: decoration.copyWith(
              suffixIcon: const Icon(Icons.arrow_drop_down),
            ),
          ),
        ),
      );
    }
    return ClearableTextField(
      controller: _controllers[input.name],
      focusNode: _focusNodes[input.name],
      decoration: decoration,
      obscureText: input.isPassword,
      maxLines: input.isMultiline ? null : 1,
      minLines: input.isMultiline ? 3 : null,
      keyboardType: switch (input.type) {
        'phone' => TextInputType.phone,
        'number' => TextInputType.number,
        'textarea' => TextInputType.multiline,
        _ => TextInputType.text,
      },
      enabled: enabled,
      autofocus: _isFirstTextInput(input),
      onChanged: (_) {
        if (_errors[input.name] != null) {
          setState(() => _errors[input.name] = null);
        }
      },
    );
  }

  /// 第一个启用的文本型输入框自动获焦（FongMi `focusInput` 同款：
  /// 下拉/多选不获焦，禁用的跳过）
  bool _isFirstTextInput(SpiderDialogInput input) {
    if (input.isSelect || input.isMultiselect) return false;
    if (!(_inputEnabled[input.name] ?? input.enabled)) return false;
    for (final other in widget.config.inputs) {
      if (other.isSelect || other.isMultiselect) continue;
      if (!(_inputEnabled[other.name] ?? other.enabled)) continue;
      return other.name == input.name;
    }
    return false;
  }

  Future<void> _showMultiChoices(SpiderDialogInput input) async {
    final checked = Set<String>.of(_checked[input.name] ?? {});
    final picked = await showDialog<Set<String>?>(
      context: context,
      builder: (dialogContext) {
        final local = Set<String>.of(checked);
        return StatefulBuilder(
          builder: (context, setLocalState) {
            return AlertDialog(
              title: Text(input.label),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final option in input.options)
                      CheckboxListTile(
                        title: Text(option.label),
                        value: local.contains(option.value),
                        onChanged: (value) {
                          setLocalState(() {
                            if (value == true) {
                              local.add(option.value);
                            } else {
                              local.remove(option.value);
                            }
                          });
                        },
                      ),
                  ],
                ),
              ),
              actions: [
                dialogActionRow([
                  TextButton(
                    onPressed: () => Navigator.of(dialogContext).pop(null),
                    child: const Text('取消'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(dialogContext).pop(local),
                    child: const Text('确定'),
                  ),
                ]),
              ],
            );
          },
        );
      },
    );
    if (picked == null || !mounted) return;
    setState(() {
      _checked[input.name] = picked;
      _controllers[input.name]?.text = _joinLabels(input, picked);
      _errors[input.name] = null;
    });
  }

  String _joinLabels(SpiderDialogInput input, Set<String> values) {
    return input.options
        .where((o) => values.contains(o.value))
        .map((o) => o.label)
        .join('、');
  }

  Future<void> _onButton(SpiderDialogButton button) async {
    if (_busy || !(_buttonEnabled[button.id] ?? button.enabled)) return;
    if (button.dismiss) {
      if (mounted) Navigator.of(context).pop(null);
      return;
    }
    // 先校验该按钮要校验的输入（默认全部），有错就停在框里、聚焦第一个错项
    final firstInvalid = _validate(button);
    if (firstInvalid != null) {
      _focusNodes[firstInvalid]?.requestFocus();
      return;
    }
    final event = buildSpiderDialogResult(button.id, _collectValues());
    // 蜘蛛没传回调 = 直接回结果关框；传了回调 = 所有按钮都走往返，
    // 等蜘蛛回更新包再定关不关（FongMi onButton/startAction 同款）
    if (!widget.hasCallback) {
      if (mounted) Navigator.of(context).pop(event);
      return;
    }
    setState(() {
      _busy = true;
      _busyButtonId = button.id;
    });
    String? updateRaw;
    try {
      updateRaw = await widget.onEvent(event);
    } catch (_) {
      // 往返失败 = 蜘蛛回调炸了，按「用户关框」收尾（FongMi 是
      // completeExceptionally，本壳这里取关框不断连，见 NOTES）
      if (mounted) Navigator.of(context).pop(null);
      return;
    }
    if (!mounted) return;
    if (updateRaw == null || updateRaw.isEmpty) {
      // 蜘蛛没回更新包：按按钮的 close 走
      if (button.close) {
        Navigator.of(context).pop(event);
      } else {
        setState(() {
          _busy = false;
          _busyButtonId = null;
        });
      }
      return;
    }
    _applyUpdate(button, updateRaw);
  }

  void _applyUpdate(SpiderDialogButton button, String updateRaw) {
    final parsed = JsonUtils.parseMap(updateRaw);
    if (parsed == null) {
      // 更新包不是 JSON：当无更新处理
      if (button.close) {
        Navigator.of(context).pop(buildSpiderDialogResult(button.id, _collectValues()));
      } else {
        setState(() {
          _busy = false;
          _busyButtonId = null;
        });
      }
      return;
    }
    late final SpiderDialogUpdate update;
    try {
      update = SpiderDialogUpdate.fromJson(parsed, widget.config);
    } on SpiderDialogException {
      // 更新包不合规：当无更新处理（同上）
      if (button.close) {
        Navigator.of(context).pop(buildSpiderDialogResult(button.id, _collectValues()));
      } else {
        setState(() {
          _busy = false;
          _busyButtonId = null;
        });
      }
      return;
    }
    setState(() {
      if (update.qrcode != null) _qrcode = update.qrcode!;
      if (update.message != null) _message = update.message!;
      if (update.image != null) _image = update.image!;
      if (update.values != null) {
        for (final entry in update.values!.entries) {
          final input = widget.config.inputs
              .firstWhere((e) => e.name == entry.key);
          if (input.isMultiselect) {
            final list = (entry.value as List).map((e) => e.toString()).toSet();
            _checked[input.name] = list;
            _controllers[input.name]?.text = _joinLabels(input, list);
          } else if (input.isSelect) {
            _selected[input.name] = entry.value.toString();
          } else {
            _controllers[input.name]?.text = entry.value.toString();
          }
          _errors[input.name] = null;
        }
      }
      for (final entry in update.inputStates.entries) {
        _inputEnabled[entry.key] = entry.value;
      }
      for (final entry in update.buttonStates.entries) {
        _buttonEnabled[entry.key] = entry.value;
      }
      if (update.errors != null) {
        for (final entry in update.errors!.entries) {
          _errors[entry.key] = entry.value;
        }
      }
      _busy = false;
      _busyButtonId = null;
    });
    final hasError =
        update.errors?.values.any((e) => e != null && e.isNotEmpty) ?? false;
    final close = update.close ?? button.close;
    if (close && !hasError) {
      Navigator.of(context).pop(buildSpiderDialogResult(button.id, _collectValues()));
      return;
    }
    if (hasError) {
      // 有报错就停在框里、聚焦第一个报错项（FongMi applyErrors 同款）
      for (final input in widget.config.inputs) {
        final error = update.errors?[input.name];
        if (error != null && error.isNotEmpty) {
          _focusNodes[input.name]?.requestFocus();
          break;
        }
      }
    }
  }

  /// 校验该按钮要校验的输入；返回第一个不合格的输入名，没有则 null。
  /// 口径与 FongMi `Input.validate` 对齐：必填 → 非空；长度按码点数；
  /// 多选按项数；空值只在必填时报错（min>0 且未必填时空值不报错）。
  String? _validate(SpiderDialogButton button) {
    String? firstInvalid;
    setState(() {
      for (final input in widget.config.inputs) {
        if (!button.validate.contains(input.name)) continue;
        final error = _errorOf(input);
        _errors[input.name] = error;
        if (error != null && firstInvalid == null) firstInvalid = input.name;
      }
    });
    return firstInvalid;
  }

  String? _errorOf(SpiderDialogInput input) {
    if (!(_inputEnabled[input.name] ?? input.enabled)) return null;
    if (input.isMultiselect) {
      final count = _checked[input.name]?.length ?? 0;
      if (input.required && count == 0) return '必填';
      if (count > 0 && count < input.minItems) return '至少选 ${input.minItems} 项';
      if (input.maxItems >= 0 && count > input.maxItems) {
        return '最多选 ${input.maxItems} 项';
      }
      return null;
    }
    final value = input.isSelect
        ? (_selected[input.name] ?? '')
        : (_controllers[input.name]?.text ?? '');
    final length = value.runes.length;
    if (input.required && value.trim().isEmpty) return '必填';
    if (length > 0 && length < input.minLength) return '至少 ${input.minLength} 个字';
    if (input.maxLength >= 0 && length > input.maxLength) {
      return '最多 ${input.maxLength} 个字';
    }
    return null;
  }

  Map<String, dynamic> _collectValues() {
    final values = <String, dynamic>{};
    for (final input in widget.config.inputs) {
      if (input.isMultiselect) {
        values[input.name] = _checked[input.name]?.toList() ?? [];
      } else if (input.isSelect) {
        values[input.name] = _selected[input.name] ?? '';
      } else {
        values[input.name] = _controllers[input.name]?.text ?? '';
      }
    }
    return values;
  }
}
