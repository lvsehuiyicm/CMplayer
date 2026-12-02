import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart' show SmartDialog;
import 'package:get/get.dart';

/// WebPane/WebFullscreenPage 浮钮菜单与源信息弹层（Web 源设计 §5.4）。
/// 菜单：刷新 / 全屏切换 / 源信息 / 退出（全屏态文案随 [fullscreen] 翻转）。
/// UiActions 驱动入口在 web_pane / web_fullscreen_page。
Future<void> showWebMenu(
  BuildContext context,
  T4Site site, {
  required VoidCallback onReload,
  required VoidCallback onFullscreen,
  required VoidCallback onInfo,
  required VoidCallback onExit,
  VoidCallback? onExtract,
  bool fullscreen = false,
}) {
  return showAppSheetBox(
    context,
    builder: (context) => SafeArea(
      // ListTile 需要 Material 祖先——fork 的 sheet 基座（showAppSheetBox →
      // DsFocusScope 直包）不提供，LookupBoundary 截断穿透查找（tv34 点
      // 浮钮红屏实锤；对齐 log_window 的 Material(transparency) 先例）
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('刷新页面'),
              onTap: () {
                Get.back<void>();
                onReload();
              },
            ),
            if (onExtract != null)
              ListTile(
                leading: const Icon(Icons.play_circle_outline),
                title: const Text('提取本页播放'),
                subtitle: const Text('识别本页线路/选集，推送到壳子详情页',
                    style: TextStyle(fontSize: 10.5)),
                onTap: () {
                  Get.back<void>();
                  onExtract();
                },
              ),
            ListTile(
              leading: Icon(
                fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
              ),
              title: Text(fullscreen ? '退出全屏' : '进入全屏'),
              onTap: () {
                Get.back<void>();
                onFullscreen();
              },
            ),
            // 默认全屏开关（2026-10-19）：勾上后切到本 Web 源即自动进全屏。
            // 小窗/全屏两态都显示（全屏里改更顺手，下次生效）
            if (site.isWeb)
              Obx(() {
                final on =
                    SiteController.to.isWebFullscreenDefault(site.key);
                return ListTile(
                  leading: Icon(
                    on ? Icons.fullscreen : Icons.fullscreen_outlined,
                    color: on ? Theme.of(context).colorScheme.primary : null,
                  ),
                  title: const Text('默认全屏打开'),
                  subtitle: Text(
                    on ? '切到本源时自动进入全屏' : '开启后切到本源自动全屏',
                    style: const TextStyle(fontSize: 10.5),
                  ),
                  trailing: Switch(
                    value: on,
                    onChanged: (v) {
                      SiteController.to
                          .setWebFullscreenDefault(site.key, v);
                      Get.back<void>();
                      SmartDialog.showToast(v ? '默认全屏已开启' : '默认全屏已关闭');
                    },
                  ),
                  onTap: () {
                    SiteController.to
                        .setWebFullscreenDefault(site.key, !on);
                    Get.back<void>();
                    SmartDialog.showToast(!on ? '默认全屏已开启' : '默认全屏已关闭');
                  },
                );
              }),
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('源信息'),
              onTap: () {
                Get.back<void>();
                onInfo();
              },
            ),
            ListTile(
              leading: const Icon(Icons.logout),
              title: Text(fullscreen ? '退出全屏并退出源' : '退出源'),
              onTap: () {
                Get.back<void>();
                onExit();
              },
            ),
          ],
        ),
      ),
    ),
  );
}

/// 源信息弹窗（2026-10-13 用户拍板改版：底部 sheet → 居中 AlertDialog，
/// 「本地网关」弹窗形态——状态行 + 定宽标签复制行 +
/// 关闭按钮）。addrRow 同款：定宽标签 + SelectableText + 复制钮。
Future<void> showWebInfoSheet(BuildContext context, T4Site site) {
  return showDialog(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('源信息'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Web 源 · WebView 渲染',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: Theme.of(ctx).colorScheme.primary,
              ),
            ),
            const SizedBox(height: 8),
            _infoRow(ctx, '名称', site.name, copyable: false),
            _infoRow(ctx, '类型', 'Web 源（WebView 渲染）', copyable: false),
            _infoRow(ctx, '地址', site.api),
            _infoRow(ctx, '桥协议', 'ds（fm 兼容层）', copyable: false),
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

/// 信息行（本地网关弹窗 addrRow 同款）：定宽标签 + 可选可选中复制文本
Widget _infoRow(
  BuildContext context,
  String label,
  String text, {
  bool copyable = true,
}) {
  final cs = Theme.of(context).colorScheme;
  return Row(
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      SizedBox(
        width: 58,
        child: Text(
          label,
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
      ),
      Expanded(
        child: copyable
            ? SelectableText(
                text,
                style: TextStyle(
                  fontSize: 12,
                  fontFamily: text.contains(' ') ? null : 'monospace',
                ),
              )
            : Text(text, style: const TextStyle(fontSize: 12)),
      ),
      if (copyable)
        IconButton(
          tooltip: '复制',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
          icon: const Icon(Icons.copy, size: 15),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: text));
            SmartDialog.showToast('已复制');
          },
        ),
    ],
  );
}

/// Web 右上浮钮（WebPane 与全屏页共用——安全阀控件，Z 序独立于 HTML）
class WebPaneFab extends StatelessWidget {
  const WebPaneFab({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black38,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: const Padding(
          padding: EdgeInsets.all(8),
          child: Icon(Icons.more_vert, size: 20, color: Colors.white70),
        ),
      ),
    );
  }
}
