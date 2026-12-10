/// Action 入口判别与专项动作执行（docs/t4/ACTION-DESIGN.md §四/§2.5）。
library;


import 'package:ds_player/models/t4/action_config.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/detail/detail_controller.dart' show DetailArgs;
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/jar_plugin/jar_spider_client.dart'
    show isSpiderInternalThrow;
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/action_result.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/material.dart' show BuildContext;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// action 流程结束信号：refresh = 来源列表刷新；selfSearch = 源内搜索态
class ActionExitSignal {
  final bool refresh;
  final SelfSearchRequest? selfSearch;
  const ActionExitSignal({this.refresh = false, this.selfSearch});
}

class SelfSearchRequest {
  final String keyword;

  /// 分类 id（源端 tid 字段）：有值时结果走 ac=list&t=`<tid>`（分类导航），
  /// 无值才走 ac=wd 关键词搜索
  final String? tid;
  final String? siteKey;
  const SelfSearchRequest({required this.keyword, this.tid, this.siteKey});
}

/// 单引号 JSON 容错解码（含 action 声明解析）收敛在 ActionConfig 层：
/// 解析统一走 [JsonUtils.parseMap]；内联声明判定用 [ActionConfig.tryParse]。

/// ActionPage 路由参数
class ActionPageArgs {
  final T4Site site;
  final ActionConfig config;

  /// vod 条目名（config.title 为空时的标题回退）
  final String? fallbackName;

  const ActionPageArgs({
    required this.site,
    required this.config,
    this.fallbackName,
  });
}

/// 网格点击统一收口：action 条目 → 渲染/执行；普通条目返回 null 走原逻辑。
/// 返回值：action 流程结束信号（刷新来源列表 / 源内搜索态）
Future<ActionExitSignal> handleVodTap(
    BuildContext context, T4Site site, T4Vod vod) async {
  if (!vod.isAction) return const ActionExitSignal();
  return openActionEntry(context, site, vod);
}

/// 打开 action 流程：动作串内联 JSON（含单引号 JS 字面量容错）直接
/// 渲染；纯动作名先拉配置。动作串取 vod.actionName（action 键优先，
/// 嗷呜配置中心形态；旧形态回落 vod_id）。
Future<ActionExitSignal> openActionEntry(
  BuildContext context,
  T4Site site,
  T4Vod vod,
) async {
  final rawId = vod.actionName;
  // 内联 JSON：直接解析渲染。单引号 JS 字面量（源声明 more.actions 的
  // action 常见形态）由 tryParse 容错——解析失败才落回纯动作名回源，
  // 绝不能把整串 JSON 当动作名发给源（源不识别，返回体被当 config
  // 渲染成原始 JSON 文本页）
  if (rawId.trimLeft().startsWith('{')) {
    final config = ActionConfig.tryParse(rawId);
    if (config != null) {
      if (config.actionId.isEmpty && config.type.isEmpty) {
        SmartDialog.showToast('动作配置无效');
        return const ActionExitSignal();
      }
      // 透传内层 __refresh_list__ / __self_search__ 信号
      return await _pushActionPage(site, config, fallbackName: vod.vodName);
    }
  }
  // 纯动作名：请求配置
  try {
    final res = await T4Client(site).action(action: rawId);
    final result = dispatchActionResult(res);
    switch (result) {
      case NextActionResult(:final config, :final toast):
        if (toast != null) SmartDialog.showToast(toast);
        return await _pushActionPage(site, config, fallbackName: vod.vodName);
      case ToastResult(:final text):
        SmartDialog.showToast(text);
      case SpecialResult(:final actionId, :final data, :final toast):
        if (toast != null) SmartDialog.showToast(toast);
        return await executeSpecialAction(site, actionId, data);
      case ErrorResult(:final text):
        SmartDialog.showToast(text);
      case KeepResult(:final toast):
        if (toast != null) SmartDialog.showToast(toast);
      case CloseResult():
        break;
    }
  } catch (e) {
    // 蜘蛛内部抛错不弹「动作执行失败」：蜘蛛抛错前常已把自己的
    // 框发出来（闪电域名实锤），英文异常 toast 只会误导；FongMi
    // 的 ACTION 抛错同样不弹。装载类失败（中文文案）照常提示。
    if (!isSpiderInternalThrow(e)) {
      SmartDialog.showToast('动作执行失败：$e');
    }
  }
  return const ActionExitSignal();
}

/// 打开 Action 页；返回页内冒泡的结束信号（刷新/源内搜索）
Future<ActionExitSignal> _pushActionPage(
  T4Site site,
  ActionConfig config, {
  String? fallbackName,
}) async {
  final r = await Get.toNamed(
    Routes.action,
    arguments: ActionPageArgs(
        site: site, config: config, fallbackName: fallbackName),
    preventDuplicates: false,
  );
  if (r is ActionExitSignal) return r;
  if (r == true) return const ActionExitSignal(refresh: true);
  return const ActionExitSignal();
}

/// 专项动作执行（§2.5）。返回结束信号（刷新来源列表 / 源内搜索态）。
/// [closeHostPage] = 由 ActionPage 调用时置 true：__detail__ 先关 action
/// 页再推详情（防 pop/push 竞争吞详情）；列表卡片直触时无宿主页可关，
/// 保持 false。
Future<ActionExitSignal> executeSpecialAction(
  T4Site site,
  String actionId,
  Map<String, dynamic> data, {
  bool closeHostPage = false,
}) async {
  switch (actionId) {
    case '__copy__':
      final content = data['content']?.toString() ?? '';
      if (content.isEmpty) {
        SmartDialog.showToast('没有可复制的内容');
        return const ActionExitSignal();
      }
      await Clipboard.setData(ClipboardData(text: content));
      SmartDialog.showToast('已复制到剪贴板');
      return const ActionExitSignal();
    case '__detail__':
      final skey = data['skey']?.toString() ?? '';
      final ids = data['ids']?.toString() ?? data['id']?.toString() ?? '';
      if (ids.isEmpty) {
        SmartDialog.showToast('详情跳转参数不完整');
        return const ActionExitSignal();
      }
      // skey 为空 = 当前源
      final target = skey.isEmpty || skey == site.key
          ? site
          : SiteController.to.byKey(skey) ?? site;
      // 先关宿主 action 页再推详情：若先 push 后由调用方 _pop（Get.back），
      // pop 与 push 竞争会把刚压栈的详情吞掉（实锤：推送 toast 后毫无反应）。
      // 列表卡片直触入口无宿主页可关（closeHostPage=false）。
      // 当前已在详情页（推送再推/详情换详情）：必须 offNamed 替换栈顶——
      // 同名 /detail 叠栈会带出双 controller + 旧实例带活跃播放器，实测
      // 主线程卡死 10s+ 才渲染（push 与旧页销毁竞争）。
      if (Get.currentRoute == Routes.detail) {
        Get.offNamed(
          Routes.detail,
          arguments: DetailArgs(
            siteKey: target.key,
            vod: T4Vod(vodId: ids, vodName: data['name']?.toString() ?? ''),
          ),
          preventDuplicates: false,
        );
      } else {
        if (closeHostPage) Get.back<void>();
        Get.toNamed(
          Routes.detail,
          arguments: DetailArgs(
            siteKey: target.key,
            vod: T4Vod(vodId: ids, vodName: data['name']?.toString() ?? ''),
          ),
        );
      }
      return const ActionExitSignal();
    case '__self_search__':
      // 源内搜索：返回信号打开源内搜索结果页（tmp/源内搜索1.jpg）。
      // tid 有值 = 分类导航（ac=list&t=tid，实测 wd=push 0 条而
      // t=push 3 条）；无 tid 才走 wd 关键词搜索
      final kw = (data['tid']?.toString() ?? '').isNotEmpty
          ? data['tid'].toString()
          : (data['name']?.toString() ?? '').replaceFirst('搜索: ', '');
      if (kw.isEmpty) {
        SmartDialog.showToast('搜索关键词为空');
        return const ActionExitSignal();
      }
      return ActionExitSignal(
        selfSearch: SelfSearchRequest(
          keyword: kw,
          tid: (data['tid']?.toString() ?? '').isNotEmpty
              ? data['tid'].toString()
              : null,
          siteKey: site.key,
        ),
      );
    case '__refresh_list__':
      SmartDialog.showToast('已刷新');
      return const ActionExitSignal(refresh: true);
    case '__ktvplayer__':
      SmartDialog.showToast('该动作暂不支持');
      return const ActionExitSignal();
    default:
      SmartDialog.showToast('未知动作：$actionId');
      return const ActionExitSignal();
  }
}
