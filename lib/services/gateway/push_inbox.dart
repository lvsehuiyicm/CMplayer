import 'package:ds_player/pages/search/search_controller.dart';
import 'package:ds_player/pages/vod/widgets/push_sheet.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart' show EditableTextState, FocusManager, SelectionChangedCause, TextEditingValue, TextSelection;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 手机推送事件出口（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md §5.3）。
///
/// 网关（LocalGateway，主 isolate）的 /action 路由解析请求后经本单例
/// 投递 UI——直接驱动导航/搜索/播放，零跨 isolate 通道。本类运行在
/// 主 isolate UI 侧，随 main() 调 [registerPushInbox] 就绪；未就绪期
/// 网关请求以 202 接受丢弃（app 启动早于网关首包，实际不可达）。
class PushInbox {
  PushInbox._();
  static final PushInbox instance = PushInbox._();

  /// UI 驱动延后：请求可能在宿主 app 全树重建（主题切换/界面模式切换的
  /// forceAppUpdate）途中到达，同步写 Rx 会在 build 相位 markNeedsBuild
  /// 炸红屏（tv34 实锤）——构建相位内一律延到帧尾
  void _defer(VoidCallback action) {
    final binding = SchedulerBinding.instance;
    if (binding.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      binding.addPostFrameCallback((_) => action());
    } else {
      action();
    }
  }

  /// 推搜索词：拉起搜索页自动搜索（SearchPage initState 消费 arguments
  /// 的现成链路）；已在搜索页则驱动常驻单例控制器重搜（页面随 keyword
  /// 实时切结果态）。返回 false = 词为空。
  bool search(String word) {
    final kw = word.trim();
    if (kw.isEmpty) return false;
    _defer(() {
      if (Get.currentRoute == Routes.search &&
          Get.isRegistered<SearchController>()) {
        // 搜索页常驻单例（SearchPage permanent put），直接驱动重搜
        Get.find<SearchController>().search(kw);
      } else {
        Get.toNamed(Routes.search, arguments: kw);
      }
    });
    return true;
  }

  /// 推播放内容：push_agent 源直达详情自动播（showPushSheet 同款）。
  /// 返回 false = 无 push_agent 源或内容空（已 toast）
  bool push(String content) {
    final c = content.trim();
    if (c.isEmpty) return false;
    _defer(() => pushContentViaAgent(c));
    return true;
  }

  /// 推接口配置：暂存待填 + 跳独立源管理页，「接口配置·添加接口」对话框
  /// 自动弹出预填（2026-09-27 纠偏：推的是接口配置，非单条手动源）
  bool setting(String name, String url) {
    if (url.trim().isEmpty) return false;
    _defer(() {
      PendingSitePreset.put(name.trim(), url.trim());
      Get.toNamed(Routes.sourceManage);
      SmartDialog.showToast('已收到接口推送');
    });
    return true;
  }

  /// 远程输入：把文本插入电视端**当前焦点输入框**的光标处（TV 打字难，
  /// 手机当键盘）。走 [EditableTextState.userUpdateTextEditingValue]——
  /// 与真实键盘输入同链路，onChanged/清除钮显隐等装饰态照常触发。
  /// 焦点同步判定（无焦点输入框立即 false，由 /action 回 409 让网页
  /// toast 引导）；插入动作照旧 _defer 避开构建相位。
  bool input(String text) {
    if (text.isEmpty) return false;
    final focus = FocusManager.instance.primaryFocus;
    final editable =
        focus?.context?.findAncestorStateOfType<EditableTextState>();
    if (editable == null) return false;
    _defer(() {
      final controller = editable.widget.controller;
      final base = controller.text;
      final sel = controller.selection;
      final end = sel.isValid && sel.extentOffset >= 0 ? sel.extentOffset : base.length;
      final start = sel.isValid && sel.baseOffset >= 0 && sel.baseOffset <= end
          ? sel.baseOffset
          : base.length;
      final newText = base.replaceRange(start, end, text);
      editable.userUpdateTextEditingValue(
        TextEditingValue(
            text: newText,
            selection: TextSelection.collapsed(offset: start + text.length)),
        SelectionChangedCause.keyboard,
      );
    });
    return true;
  }
}

/// 手机「设定」推送的待预填接口（do=setting）：PushInbox 写入，
/// SiteManageTab 进入时 consume 弹「接口配置·添加接口」对话框预填。
/// 静态单例足够——预填是低频一次性语义，无多实例需求。
class PendingSitePreset {
  PendingSitePreset._();
  static String? _name;
  static String? _url;

  static void put(String name, String url) {
    _name = name;
    _url = url;
  }

  /// 取出并清空（一次性消费）；url 空视为无待填
  static (String, String)? consume() {
    final n = _name;
    final u = _url;
    _name = null;
    _url = null;
    if (u == null || u.isEmpty) return null;
    return (n ?? '推送接口', u);
  }
}
