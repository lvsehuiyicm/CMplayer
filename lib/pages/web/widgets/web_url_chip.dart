import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart' show showAppSheetBox;
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/common/widgets/spin_loading_view.dart';
import 'package:ds_player/pages/sniff/sniff_runner.dart' show SniffRunner;
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 编辑地址弹窗（预填当前完整 URL 且全选；裸域名自动补 https://，
/// 非 http(s) 拒绝）——WebUrlChip 与 UiActions `web.url.edit` 共用
Future<void> showWebUrlEditDialog(
  BuildContext context, {
  required String url,
  required void Function(String url) onNavigate,
}) async {
  final ctrl = TextEditingController(text: url)
    // 预填全选：用户只需改后缀或整段替换粘贴
    ..selection = TextSelection(baseOffset: 0, extentOffset: url.length);
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('编辑地址'),
      content: SizedBox(
        width: 400,
        child: ClearableTextField(
          controller: ctrl,
          autofocus: true,
          maxLines: 1,
          style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
          decoration: const InputDecoration(
            hintText: 'https://…',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Get.back<bool>(result: false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Get.back<bool>(result: true),
          child: const Text('跳转'),
        ),
      ],
    ),
  );
  if (ok != true) return;
  final normalized = WebUrlChip.normalizeInput(ctrl.text);
  if (normalized == null) {
    SmartDialog.showToast('请输入完整网址（http/https）');
    return;
  }
  onNavigate(normalized);
}

/// Web 源链接钮（2026-10-12 二次修订：纯图标，与插件服务页「打开 Web」
/// 的 Icons.language 同款——用户定稿省空间）：
/// - 点击弹「复制链接 / 编辑地址」菜单；长按直接复制完整 URL
/// - 编辑走 [showWebUrlEditDialog]；确认经 [onNavigate] 跳转
/// - 加载指示由头部刷新钮变停止钮承担（原地址钮进度条随胶囊一并移除）
/// - 2026-10-13 头部三点菜单撤除：[onExtract]/[onInfo]/[onExit] 传入时
///   对应动作融入菜单（提取本页播放/源信息/退出源；刷新不入——头部已有）
/// - 2026-10-14 [onNewWindow] 传入时显示「新窗口打开」（Android 多开挂机
///   窗口，docs/web/WEB-WINDOW-DESIGN.md；宿主侧按平台决定是否传）
class WebUrlChip extends StatelessWidget {
  const WebUrlChip({
    super.key,
    required this.url,
    required this.onNavigate,
    this.onExtract,
    this.onInfo,
    this.onExit,
    this.onNewWindow,
    this.site,
  });

  /// 当前页面完整地址（空 = 尚未加载）
  final String url;

  /// 地址确认跳转（接收规范化后的完整 URL）
  final void Function(String url) onNavigate;

  /// 提取本页播放（原三点菜单动作融入，null = 不显示）
  final VoidCallback? onExtract;

  /// 源信息弹窗（原三点菜单动作融入，null = 不显示）
  final VoidCallback? onInfo;

  /// 退出源（原三点菜单动作融入，null = 不显示）
  final VoidCallback? onExit;

  /// 新窗口打开（Android 独立任务栈多开挂机，null = 不显示）
  final VoidCallback? onNewWindow;

  /// 所属 Web 源（非空且 isWeb 时菜单里出现「默认全屏打开」开关，
  /// 2026-10-19；写入 SiteController 的按源键集，切源即生效）
  final T4Site? site;

  /// 地址输入规范化（纯逻辑，单测锁定）：http(s) 原样；裸域名（含 .
  /// 且无空格）补 https://；其余返回 null（非法）
  static String? normalizeInput(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;
    if (s.startsWith('http://') || s.startsWith('https://')) return s;
    if (s.contains(' ') || !s.contains('.')) return null;
    if (s.contains('://')) return null; // file:// javascript:// 等一律拒绝
    return 'https://$s';
  }

  Future<void> _copyUrl() async {
    if (url.isEmpty) {
      SmartDialog.showToast('页面尚未加载出地址');
      return;
    }
    await Clipboard.setData(ClipboardData(text: url));
    SmartDialog.showToast('已复制链接');
  }

  Future<void> _showMenu(BuildContext context) async {
    final action = await showAppSheetBox<String>(
      context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              dense: true,
              leading: const Icon(Icons.link, size: 20),
              title: const Text('复制链接', style: TextStyle(fontSize: 13)),
              subtitle: Text(
                url.isEmpty ? '尚未加载' : url,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 10),
              ),
              onTap: () => Get.back<String>(result: 'copy'),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.edit_outlined, size: 20),
              title: const Text('编辑地址', style: TextStyle(fontSize: 13)),
              subtitle: const Text('修改后跳转',
                  style: TextStyle(fontSize: 10)),
              onTap: () => Get.back<String>(result: 'edit'),
            ),
            if (onNewWindow != null)
              ListTile(
                dense: true,
                leading: const Icon(Icons.open_in_new, size: 20),
                title: const Text('新窗口打开', style: TextStyle(fontSize: 13)),
                subtitle: const Text('独立窗口挂后台，支持多开',
                    style: TextStyle(fontSize: 10)),
                onTap: () => Get.back<String>(result: 'newwin'),
              ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.travel_explore, size: 20),
              title: const Text('嗅探测试', style: TextStyle(fontSize: 13)),
              subtitle:
                  const Text('对当前页面提取直链', style: TextStyle(fontSize: 10)),
              onTap: () => Get.back<String>(result: 'sniff'),
            ),
            // 默认全屏开关（2026-10-19）：小窗态唯一设置入口——勾上后
            // 下次切到本 Web 源直接进全屏
            if (site != null && site!.isWeb)
              Builder(builder: (ctx) {
                final on = SiteController.to.isWebFullscreenDefault(site!.key);
                return ListTile(
                  dense: true,
                  leading: Icon(
                    on ? Icons.fullscreen : Icons.fullscreen_outlined,
                    size: 20,
                    color:
                        on ? Theme.of(ctx).colorScheme.primary : null,
                  ),
                  title: const Text('默认全屏打开',
                      style: TextStyle(fontSize: 13)),
                  subtitle: Text(
                    on ? '切到本源时自动进入全屏' : '开启后切到本源自动全屏',
                    style: const TextStyle(fontSize: 10),
                  ),
                  trailing: Switch(
                    value: on,
                    onChanged: (v) {
                      SiteController.to.setWebFullscreenDefault(site!.key, v);
                      Get.back<String>(result: 'autofs');
                      SmartDialog.showToast(v ? '默认全屏已开启' : '默认全屏已关闭');
                    },
                  ),
                  onTap: () {
                    SiteController.to.setWebFullscreenDefault(site!.key, !on);
                    Get.back<String>(result: 'autofs');
                    SmartDialog.showToast(!on ? '默认全屏已开启' : '默认全屏已关闭');
                  },
                );
              }),
            // 原三点菜单动作融入（2026-10-13 头部重构）
            if (onExtract != null)
              ListTile(
                dense: true,
                leading: const Icon(Icons.play_circle_outline, size: 20),
                title:
                    const Text('提取本页播放', style: TextStyle(fontSize: 13)),
                subtitle: const Text('识别本页线路/选集，推送到壳子详情页',
                    style: TextStyle(fontSize: 10)),
                onTap: () => Get.back<String>(result: 'extract'),
              ),
            if (onInfo != null)
              ListTile(
                dense: true,
                leading: const Icon(Icons.info_outline, size: 20),
                title: const Text('源信息', style: TextStyle(fontSize: 13)),
                onTap: () => Get.back<String>(result: 'info'),
              ),
            if (onExit != null)
              ListTile(
                dense: true,
                leading: const Icon(Icons.logout, size: 20),
                title: const Text('退出源', style: TextStyle(fontSize: 13)),
                onTap: () => Get.back<String>(result: 'exit'),
              ),
          ],
        ),
      ),
    );
    if (action == 'copy') await _copyUrl();
    if (action == 'edit' && context.mounted) {
      await showWebUrlEditDialog(context, url: url, onNavigate: onNavigate);
    }
    if (action == 'sniff' && context.mounted) {
      await runWebSniffTest(context, url);
    }
    if (action == 'extract') onExtract?.call();
    if (action == 'newwin') onNewWindow?.call();
    if (action == 'info') onInfo?.call();
    if (action == 'exit') onExit?.call();
  }

  @override
  Widget build(BuildContext context) {
    return DsFocusBox(
      onActivate: () => _showMenu(context),
      borderRadius: 6,
      child: GestureDetector(
        onTap: () => _showMenu(context),
        // 长按 = 直接复制（最快通道，不弹菜单）
        onLongPress: _copyUrl,
        behavior: HitTestBehavior.opaque,
        child: IconButton(
          // 桌面 hover 显示当前地址
          tooltip: url.isEmpty ? '链接' : url,
          visualDensity: const VisualDensity(horizontal: -4, vertical: -2),
          iconSize: 20,
          color: AppColors.text2,
          constraints: const BoxConstraints(minWidth: 28, minHeight: 32),
          padding: EdgeInsets.zero,
          icon: const Icon(Icons.language),
          onPressed: () => _showMenu(context),
        ),
      ),
    );
  }
}

/// 嗅探测试（2026-10-12 用户需求）：复用现有嗅探全链（剥壳探测/
/// 屏外 WebView/原生请求拦截/验证式结算）对当前页提取直链——
/// Web 源页面排查工具：站内播放页到底能不能被嗅出流，一键验证。
/// WebUrlChip 菜单与 UiActions `web.url.sniff` 共用
Future<void> runWebSniffTest(BuildContext context, String url) async {
  if (url.isEmpty) {
    SmartDialog.showToast('页面尚未加载出地址');
    return;
  }
  // 四点 spinner 同款（SpinLoadingView，2026-10-13 用户要求与
  // 下载/强杀 loading 同素材同形态）
  SmartDialog.showLoading(
    builder: (_) => const SpinLoadingView('正在嗅探当前页面…', size: 40),
  );
  // 超时即停（autoRetry: false）：总时长 = 用户设置的嗅探超时值，
  // 不自动重试翻倍——超时 toast「未嗅探到直链」（用户拍板 2026-10-12）
  final outcome = await SniffRunner.webSniff(url,
      timeoutMs: Pref.snifferTimeoutMs, autoRetry: false);
  SmartDialog.dismiss(status: SmartStatus.loading);
  if (!context.mounted) return;
  if (outcome == null || !outcome.isHit) {
    SmartDialog.showToast('未嗅探到直链');
    return;
  }
  final hitUrl = outcome.url!;
  final hasReferer =
      outcome.headers.keys.any((k) => k.toLowerCase() == 'referer');
  await showAppSheetBox<void>(
    context,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.check_circle_outline,
                    size: 18, color: AppColors.success),
                const SizedBox(width: 6),
                const Text('嗅探到直链',
                    style:
                        TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                const Spacer(),
                if (hasReferer)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: AppColors.bgHover,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text('含 Referer',
                        style: TextStyle(fontSize: 10, color: AppColors.text3)),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            SelectableText(
              hitUrl,
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: hitUrl));
                    SmartDialog.showToast('已复制直链');
                    Get.back<void>();
                  },
                  icon: const Icon(Icons.copy, size: 16),
                  label: const Text('复制直链'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

