import 'dart:io' show File;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/http/basic_auth_url.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/cms_client.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/utils/wide_layout.dart' show isTvKeyboardSemantics;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;
import 'package:material_ui/material_ui.dart';

/// 手动源 添加/编辑 双模式弹窗（docs/ui/SITE-MANUAL-SPLIT-DESIGN.md §五）。
///
/// 从 Settings「源管理」页抽取为公共函数后，被两处消费：
/// - [SiteManageTab]（原本地方法 `_showManualDialog`）
/// - 全局内嵌网页页 `AppWebviewPage` 右上角三点菜单「添加 WEB 源」
///   （`web://<当前网址>` → Web 网页源）
///
/// [editing] 为空 = 添加（测试/取消/添加/添加并关闭）；非空 = 编辑（预填
/// 字段，key 不变保存，收藏/历史不断链）。本地扫描源不进编辑（sync 覆盖）。
/// [presetUrl]/[presetName] 预填新增表单（如「添加 WEB 源」带入当前网址）。
/// [forceWeb] = true 时**忽略表单类型，固定按 Web 网页源提交**——用于
/// 「把当前网页一键存为 Web 源」场景（调用方已确认待存的是网页形态，不让
/// 用户再选类型；同时保留填名机会）。
Future<bool?> showManualSourceDialog(
  BuildContext context, {
  T4Site? editing,
  String? presetName,
  String? presetUrl,
  bool forceWeb = false,
}) async {
  await _showManualDialog(context, editing, presetName, presetUrl, forceWeb);
  return true;
}

Future<void> _showManualDialog(
  BuildContext context,
  T4Site? editing,
  String? presetName,
  String? presetUrl,
  bool forceWeb,
) async {
  final cs = Theme.of(context).colorScheme;
  final isEdit = editing != null;
  // forceWeb（「添加 WEB 源」）：表单无条件落 Web 档且不可改——类型下拉隐藏
  final webLocked = isEdit ? false : forceWeb;
  final nameCtrl = TextEditingController(
    text: editing?.name ?? presetName ?? '',
  );
  final apiCtrl = TextEditingController(
    text: editing?.api ?? presetUrl ?? '',
  );
  final extCtrl = TextEditingController(text: editing?.ext ?? '');
  String type = isEdit ? editing.sourceType : (webLocked ? 'web' : 't4');
  // 三开关（T4Site 默认：可搜 / 不可快搜 / 可筛选），下发给 T4Client 的
  // searchable/quickSearch/filterable 与接口配置同源
  var searchable = (editing?.searchable ?? 1) != 0;
  var quickSearch = (editing?.quickSearch ?? 0) != 0;
  var filterable = (editing?.filterable ?? 1) != 0;
  // 编辑防御：本地扫描源等非表单类型退回 t4（本地源本就不该进编辑入口）
  // 类型下拉（2026-10-11 重构）：原四卡触摸点不响应实锤——DsFocusable
  // 只挂 TV OK 无 InkWell；且类型渐多卡片摆不下，改下拉 sheet
  final typeOptions = <String, (String, String)>{
    't4': ('T4 接口', '服务端规则源'),
    'web': ('Web 网页源', 'HTML 页面即源（web:// 或本地）'),
    't3': ('T3 爬虫源', '.py / .js 脚本（在线或本地）'),
    'cms0': ('CMS XML', 'XML 采集（type=0）'),
    'cms1': ('CMS JSON', 'JSON 采集（type=1）'),
  };
  if (!typeOptions.containsKey(type)) type = 't4';
  // 生效类型（表单内单点）：显式档位；t4 档下 api 形态命中 isWebApi
  // 自动升 web（归一化后再判——file:// 目录形态归一后才有 .html 后缀）
  String effectiveType(String api) {
    if (webLocked || type == 'web' || type == 't3') return webLocked ? 'web' : type;
    if (type == 't4' && SiteController.isWebApi(api)) return 'web';
    return type;
  }

  /// 出口解析（归一化 + sourceType 反解）：web 档 api 过 normalizeWebApi；
  /// t3 档 api 原样（脚本地址不归一）并按 .py/.js 反解 sourceType。
  /// 返回 null = t3 档地址不含 .py/.js（表单层拦截提示）
  ({String api, String sourceType})? resolveEntry() {
    final api = apiCtrl.text.trim();
    final effType = effectiveType(api);
    if (effType == 'web') {
      return (api: SiteController.normalizeWebApi(api), sourceType: 'web');
    }
    if (effType == 't3') {
      final t3 = SiteController.t3SourceTypeOf(api);
      if (t3 == null) return null;
      return (api: api, sourceType: t3);
    }
    return (api: api, sourceType: effType);
  }

  String apiLabel(String t) => switch (t) {
        't4' => 'T4 接口地址（完整 URL）',
        'web' => '网页地址（web://网址 / http(s)…x.html / 本地路径）',
        't3' => '爬虫脚本地址（.py / .js，在线 URL 或本地路径）',
        _ => 'CMS 接口地址（type=${t == 'cms0' ? 0 : 1}）',
      };
  // 各档本地文件选择文案（null = 该档无本地语义不显示）
  (String, String)? pickLabelOf(String t) => switch (t) {
        'web' => ('从 sdcard 选本地网页', '.html'),
        't3' => ('从 sdcard 选爬虫脚本', '.py/.js'),
        _ => null,
      };

  /// 弹层入口统一先释放输入框焦点（2026-10-11 用户实锤「IME 没完没了
  /// 弹」）：TextField 焦点不主动抢走——点下拉/选文件时焦点仍停在输入
  /// 框，sheet 关闭 + dialog 重建后 IME 跟着残留焦点重弹、界面被顶起
  void unfocusInputs() => FocusManager.instance.primaryFocus?.unfocus();

  Future<void> pickLocalFile() async {
    unfocusInputs();
    final phys = await PathPicker.pickFile();
    if (phys == null) return; // 用户取消静默；解析失败已由封装 toast 引导
    apiCtrl.text = 'file://$phys';
    if (nameCtrl.text.trim().isEmpty) {
      nameCtrl.text = p.basenameWithoutExtension(phys);
    }
  }

  /// 类型下拉 sheet（TV D-pad 可遍历——控制栏下拉钮同款范式；
  /// PopupMenu 不抢 TV 焦点勿回退）。纯打开返回选中项——setState 由
  /// 调用点（StatefulBuilder builder 内）执行：本方法定义在 dialog 外，
  /// 词法可见的 setState 是页面 State 的（AlertDialog 独立路由不随页面
  /// 重建——2026-10-11 用户实锤「选中后表单不跟着变」）。调用前先
  /// unfocusInputs（IME 重弹根因）
  Future<String?> pickTypeSheet() {
    unfocusInputs();
    return showAppSheetBox<String>(
      context,
      builder: (sheetContext) => SafeArea(
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final entry in typeOptions.entries)
                ListTile(
                  title: Text(entry.value.$1),
                  subtitle: Text(
                    entry.value.$2,
                    style: const TextStyle(fontSize: 11),
                  ),
                  trailing: type == entry.key
                      ? Icon(
                          Icons.check,
                          color: Theme.of(sheetContext).colorScheme.primary,
                        )
                      : null,
                  onTap: () => Get.back<String>(result: entry.key),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 测活：CMS 走 CmsClient 诊断文案（区分网页误填/格式错误/可用统计），
  /// T4 走 home() 统计，Web 走 probeWeb（text/html 校验），T3 走
  /// probeUrl（脚本可达即可，不限内容类型）；地址为空直接提示不发请求
  Future<void> probeNow() async {
    final resolved = resolveEntry();
    if (resolved == null) {
      SmartDialog.showToast('T3 档地址需含 .py 或 .js');
      return;
    }
    if (resolved.api.isEmpty) {
      SmartDialog.showToast('请先填写接口地址');
      return;
    }
    SmartDialog.showLoading(msg: '测试中…');
    final s = T4Site(
      key: 'probe',
      name: 'probe',
      api: resolved.api,
      sourceType: resolved.sourceType,
    );
    String msg;
    try {
      msg = switch (resolved.sourceType) {
        'cms0' || 'cms1' => await CmsClient(s).probe(),
        'web' => await _probeWeb(s),
        'py-online' || 'qjs-online' => await _probeUrl(s.api),
        _ => await _probeT4(s),
      };
    } catch (e) {
      msg = '测试失败：$e';
    }
    SmartDialog.dismiss(status: SmartStatus.loading);
    SmartDialog.showToast(msg);
  }

  void addEntry({required bool close}) {
    final name = nameCtrl.text.trim();
    final resolved = resolveEntry();
    if (name.isEmpty || resolved == null || resolved.api.isEmpty) {
      SmartDialog.showToast(
        resolved == null ? 'T3 档地址需含 .py 或 .js' : '名称和接口地址不能为空',
      );
      return;
    }
    SiteController.to.addManualSite(
      name: name,
      api: resolved.api,
      ext: extCtrl.text.trim(),
      // 出口统一 resolveEntry（web 归一 / t3 sourceType 反解 / t4 形态感知）
      sourceType: resolved.sourceType,
      searchable: searchable ? 1 : 0,
      quickSearch: quickSearch ? 1 : 0,
      filterable: filterable ? 1 : 0,
    );
    if (close) {
      Get.back<bool>(result: true);
      SmartDialog.showToast('已添加');
    } else {
      // 连续录入：清空输入保留类型，当前源切到刚添加的
      nameCtrl.clear();
      apiCtrl.clear();
      extCtrl.clear();
      SmartDialog.showToast('已添加（$name），可继续录入');
    }
  }

  // 编辑保存：key 不变（收藏/历史/当前源引用不断链），其余元数据原样保留
  void saveEdit() {
    final name = nameCtrl.text.trim();
    final resolved = resolveEntry();
    if (name.isEmpty || resolved == null || resolved.api.isEmpty) {
      SmartDialog.showToast(
        resolved == null ? 'T3 档地址需含 .py 或 .js' : '名称和接口地址不能为空',
      );
      return;
    }
    final old = editing!;
    SiteController.to.updateSite(
      T4Site(
        key: old.key,
        name: name,
        api: resolved.api,
        ext: extCtrl.text.trim(),
        sourceType: resolved.sourceType,
        searchable: searchable ? 1 : 0,
        quickSearch: quickSearch ? 1 : 0,
        filterable: filterable ? 1 : 0,
        mergeList: old.mergeList,
        icon: old.icon,
        category: old.category,
        fromProfile: old.fromProfile,
        moreActions: old.moreActions,
      ),
    );
    Get.back<bool>(result: true);
    SmartDialog.showToast('已保存');
  }

  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (_, setState) => AlertDialog(
        title: Text(isEdit ? '编辑源' : '手动添加源'),
        // 窄屏松紧由全局 dialogTheme.insetPadding/actionsPadding 统一管
        // （theme_utils，2026-10-19 小屏适配）
        // 单列 + 滚动：字段增至 6 项（名称/地址/类型/三开关/ext），
        // 窄屏横屏时固定 Column 会撑出可视区
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClearableTextField(
                controller: nameCtrl,
                // TV 语义下才 autofocus（readOnly 接管后不弹 IME）
                autofocus: isTvKeyboardSemantics,
                decoration: const InputDecoration(labelText: '名称'),
              ),
              ClearableTextField(
                controller: apiCtrl,
                decoration: InputDecoration(labelText: apiLabel(type)),
              ),
              // 本地文件选择（web/t3 档，2026-10-11）：PathPicker（SAF 真实
              // 路径，同接口配置 pickFile 口径——不走 file_picker 的 cache
              // 拷贝）→ file:// 路径 + 名称回填
              if (pickLabelOf(type) case final pl?)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: pickLocalFile,
                    icon: const Icon(Icons.folder_open, size: 18),
                    label: Text(
                      pl.$1,
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              // 类型下拉（2026-10-11）：InkWell 触摸 + DsFocusable TV OK
              // 双通道（原卡片行触摸无 InkWell 点不响应实锤）；sheet 单选
              // 列表 TV D-pad 可遍历。setState 必须用 builder 的（dialog
              // 独立路由不随页面重建——选中后表单不刷新实锤）。
              // 「添加 WEB 源」forceWeb 下隐藏（类型已被强制为 Web 网页源）
              if (!webLocked)
                DsFocusable(
                  showBadge: false,
                  borderRadius: 10,
                  onActivate: () async {
                    final picked = await pickTypeSheet();
                    if (picked != null) setState(() => type = picked);
                  },
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () async {
                      final picked = await pickTypeSheet();
                      if (picked != null) setState(() => type = picked);
                    },
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 11,
                      ),
                      decoration: BoxDecoration(
                        color: cs.onSurface.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: cs.outline.withValues(alpha: 0.4),
                        ),
                      ),
                      child: Row(
                        children: [
                          Text(
                            '类型',
                            style: TextStyle(
                              fontSize: 13,
                              color: cs.onSurface.withValues(alpha: 0.6),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              typeOptions[type]?.$1 ?? type,
                              style: const TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Icon(
                            Icons.keyboard_arrow_down,
                            size: 18,
                            color: cs.onSurface.withValues(alpha: 0.6),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              const SizedBox(height: 4),
              // 三开关（对齐接口源/本地源编辑的字段口径，落 T4Site 同名
              // 字段：搜索页按 searchable 过滤、分类页按 filterable 出筛选）
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('可搜索', style: TextStyle(fontSize: 14)),
                value: searchable,
                onChanged: (v) => setState(() => searchable = v),
              ),
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('可快搜', style: TextStyle(fontSize: 14)),
                value: quickSearch,
                onChanged: (v) => setState(() => quickSearch = v),
              ),
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('可筛选', style: TextStyle(fontSize: 14)),
                value: filterable,
                onChanged: (v) => setState(() => filterable = v),
              ),
              ClearableTextField(
                controller: extCtrl,
                decoration: const InputDecoration(
                  labelText: 'ext 配置（选填，随请求透传 extend）',
                  hintText: 'JSON 或字符串',
                ),
              ),
            ],
          ),
        ),
        actions: [
          // 折行动作行（小屏适配 2026-10-19）：AlertDialog.actions 的
          // OverflowBar 放不下时会「一行一个按钮」，4 个按钮占半屏；
          // dialogActionRow 改成 2~3 个一行折行，窄屏再收紧内边距
          dialogActionRow([
            // 测试（图标）：不关闭对话框，toast 可用性结论
            IconButton(
              onPressed: probeNow,
              visualDensity: VisualDensity.compact,
              icon: const Icon(
                Icons.network_check,
                size: 22,
                semanticLabel: '测试',
              ),
            ),
            TextButton(
              onPressed: () => Get.back<bool>(result: false),
              child: const Text('取消'),
            ),
            if (isEdit)
              FilledButton(onPressed: saveEdit, child: const Text('保存'))
            else ...[
              TextButton(
                onPressed: () => addEntry(close: false),
                child: const Text('添加'),
              ),
              FilledButton(
                onPressed: () => addEntry(close: true),
                child: const Text('添加并关闭'),
              ),
            ],
          ]),
        ],
      ),
    ),
  );
  if (ok == true && !isEdit) {
    SmartDialog.showToast('源已加入手动源列表');
  }
}

/// Web 源测活（2026-10-11 手动添加完善）：在线形态 GET 判 200/内容类型
/// （text/html 即网页，其余给提示防误填 JSON 接口）；本地形态判文件存在
Future<String> _probeWeb(T4Site s) async {
  final api = s.api;
  if (!api.startsWith('http')) {
    final path = api.startsWith('file://') ? api.substring(7) : api;
    return File(path).existsSync() ? '本地网页存在 · $path' : '文件不存在：$path';
  }
  return _probeUrl(api, requireHtml: true);
}

/// 通用地址测活（T3 档脚本等）：GET 判 200（不限内容类型，脚本/接口皆
/// 可）；requireHtml=true 时校验 text/html；本地形态判文件存在
Future<String> _probeUrl(String api, {bool requireHtml = false}) async {
  if (!api.startsWith('http')) {
    final path = api.startsWith('file://') ? api.substring(7) : api;
    return File(path).existsSync() ? '本地文件存在 · $path' : '文件不存在：$path';
  }
  final client = AppHttpClient.create(
    connectionTimeout: const Duration(seconds: 10),
  );
  try {
    final auth = withBasicAuthUrl(api);
    final req = await client
        .openUrl('GET', Uri.parse(auth.url))
        .timeout(const Duration(seconds: 12));
    auth.headers?.forEach(req.headers.set);
    req.followRedirects = true;
    final resp = await req.close().timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) return 'HTTP ${resp.statusCode}';
    final ct = resp.headers.value('content-type')?.toLowerCase() ?? '';
    if (requireHtml && !ct.contains('html')) {
      return '地址可达但非网页（$ct）——确认这是 HTML 页面？';
    }
    return requireHtml ? '网页可达' : '脚本地址可达（$ct）';
  } catch (e) {
    return '请求失败：$e';
  } finally {
    client.close();
  }
}

Future<String> _probeT4(T4Site s) async {
  final r = await T4Client(s).home();
  if (r == null) return '请求失败或返回为空';
  return '可用 · ${r.classes.length} 个分类 · ${r.list.length} 条推荐';
}