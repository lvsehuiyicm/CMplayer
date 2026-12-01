import 'dart:io' show Platform;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:ds_player/common/attributions.dart';
import 'package:ds_player/common/constants.dart';
import 'package:ds_player/pages/web/webview_page.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_exporter.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/pages/shell/shell_page.dart' show ShellController;
import 'package:ds_player/services/site/site_service.dart' show SiteController;
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// 官方插件市场仓库（hjdhnx/dsplayer-plugin，唯一事实源——见 CLAUDE.md 约定）
const kPluginRepoUrl = 'https://github.com/hjdhnx/dsplayer-plugin';

/// DsPlayer 软件官方 TG 频道（2026-10-16 用户指定；外链系统打开——t.me
/// 邀请链在内嵌 WebView 里「View in Telegram」是死链，tg:// 无处理器）
const kTgChannelUrl = 'https://t.me/+lvjAXL4Qh0VjOTI1';

/// 关于页：应用信息 + 诊断分组（悬浮日志/日志级别/审计/导出，
/// docs/infra/LOGGER-DESIGN.md §4.1）。审计子项默认隐藏——长按版本号 5 次
/// 解锁（审计含用户行为轨迹，避免误开）。
class AboutTab extends StatefulWidget {
  const AboutTab({super.key});

  @override
  State<AboutTab> createState() => _AboutTabState();
}

class _AboutTabState extends State<AboutTab> {
  int _versionTaps = 0;

  @override
  void initState() {
    super.initState();
    // adb 自动化驱动（审计解锁验证用，debug/release 均注册）
    UiActions.bindScope('about', {
      'about.version.longpress': _onVersionLongPress,
      'about.audit.toggle': () {
        if (!Pref.logAuditUnlocked) return;
        Pref.logAudit = !Pref.logAudit;
        setState(() {});
      },
      // 生成播放诊断报告（HARMONY-DIAG-DESIGN §4.4 社群反馈入口）
      'about.diag.export': _generateDiagReport,
      // 插件仓库（官方市场）：浏览器打开，失败回落复制
      'about.plugin.repo': _openPluginRepo,
      // TG 官方频道：系统外链打开（Telegram app / 浏览器），失败回落复制
      'about.tg.channel': _openTgChannel,
      // 恢复出厂设置（二次确认）
      'about.factory.reset': _confirmFactoryReset,
      // 隐私政策（2026-10-20）
      'about.privacy': () => Get.toNamed(Routes.privacy),
      // 第三方组件归属声明（B4-1）
      'about.attribution': _showAttributionSheet,
      // Flutter LicenseRegistry 原文页（pub 依赖许可全文）
      'about.licenses': _showLicenseRegistry,
      // 归属弹层内「查看完整许可原文」按钮（关弹层+推页分帧路径，
      // 自动化复现/回归用）
      'about.licenses.from_sheet': _openLicenseFromSheet,
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('about');
    super.dispose();
  }

  void _onVersionLongPress() {
    _versionTaps++;
    if (_versionTaps >= 5 && !Pref.logAuditUnlocked) {
      Pref.logAuditUnlocked = true;
      setState(() {});
      SmartDialog.showToast('审计记录已解锁');
    } else if (_versionTaps < 5) {
      SmartDialog.showToast('再按 ${5 - _versionTaps} 次解锁审计记录');
    } else {
      SmartDialog.showToast('审计记录已解锁（开关在下方诊断分组）');
    }
  }

  /// 生成播放诊断报告（§4.4）：环境快照 + 播放会话时间线，引导用户直接
  /// 转发社群（内容已脱敏，toast 明示以打消隐私顾虑）
  Future<void> _generateDiagReport() async {
    final content = await LogExporter.buildDiagReport();
    SmartDialog.showToast('报告已脱敏，可直接转发');
    if (!mounted) return;
    await LogExporter.showExportSheet(context,
        content: content, filePrefix: 'dsplayer_diag');
  }

  /// 恢复出厂设置：二次确认（列明重置/保留范围）→ 清设置键 → 主题回默认
  /// （落日焰火，键已删故 customColor getter 回索引 16）→ 全树重建生效。
  Future<void> _confirmFactoryReset() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('恢复出厂设置'),
        // 滚动兜底：~8 行说明在横屏矮视口（~294dp 可用高）贴满即溢出，
        // 系统大字号必炸——确认按钮被挤出可视区属破坏性操作的可用性事故
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('将把「界面与偏好」恢复为出厂默认：',
                  style: TextStyle(fontSize: 13)),
              SizedBox(height: 4),
              Text('· 主题色、配色、背景图、界面密度、加载动画\n'
                  '· 底部导航开关回默认\n'
                  '· 自定义标签页全部停用（配置保留，可随时再开）\n'
                  '· 首页源模式回「浏览器」\n'
                  '· 当前启用的接口回「不使用任何接口」\n'
                  '· 播放器、弹幕、手势、阅读、日志等偏好',
                  style: TextStyle(fontSize: 13)),
              SizedBox(height: 10),
              Text('以下内容全部保留，不会被删除：\n'
                  '· 接口配置地址、手动电视地址、弹幕/解析接口\n'
                  '· 已装插件、插件市场、服务配置、AI 配置\n'
                  '· Pro 授权\n'
                  '· 收藏、历史、书架、下载等个人数据',
                  style: TextStyle(fontSize: 13)),
            ],
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('恢复出厂'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await applyFactoryReset();
    if (!mounted) return;
    SmartDialog.showToast('已恢复默认设置（用户配置已保留）');
  }

  /// 执行恢复出厂 + 内存态同步（2026-10-20 抽出：UI 确认路径与自动化
  /// 通道 `action factoryreset` 共用同一实现，保证两条入口行为一致）。
  ///
  /// 只落盘不够：常驻控制器持有旧值，界面会停在重置前的状态。
  /// 按依赖顺序逐个拉回默认。


  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        const SizedBox(height: 24),
        // app 真实图标（与我的页 hero 品牌图标同源同图）；
        // ListView 会横向 tight 撑满子项，须 Center 收拢成 64 正圆
        Center(
          child: ClipOval(
            child: Image.asset(
              'assets/images/app_icon.png',
              width: 64,
              height: 64,
              fit: BoxFit.cover,
            ),
          ),
        ),
        const SizedBox(height: 12),
        const Center(
          child: Text(
            Constants.appName,
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
        ),
        GestureDetector(
          onLongPress: _onVersionLongPress,
          child: Center(
            child: Text(
              'v${Constants.appVersion}',
              style: TextStyle(fontSize: 12, color: cs.outline),
            ),
          ),
        ),
        const SizedBox(height: 16),
        Center(
          child: Text(
            'AI 多功能智能规则聚合壳子\n'
            '跨平台 · 浏览器 · 规则编辑 · 运行环境管理\n'
            'Flutter 3.47.2 · GetX · Hive',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 24),
        // 桌面托盘开关（Windows 专属，2026-10-16）：关闭窗口默认藏托盘
        if (Platform.isWindows) ...[
          _desktopCard(),
          const SizedBox(height: 12),
        ],
        _pluginRepoCard(),
        const SizedBox(height: 12),
        _attributionCard(),
        const SizedBox(height: 12),
        _privacyCard(),
        const SizedBox(height: 12),
        _tgChannelCard(),
        const SizedBox(height: 12),
        _diagnosticCard(),
        const SizedBox(height: 12),
        _factoryResetCard(),
      ],
    );
  }

  /// 插件仓库：内嵌 WebView 打开（全平台同栈，2026-10-12 起 PC 不再外链
  /// 浏览器），异常回落复制地址
  Future<void> _openPluginRepo() async {
    const url = kPluginRepoUrl;
    try {
      Get.toNamed(
        Routes.actionWebview,
        arguments: const WebviewPageArgs(url: url, title: '插件仓库'),
      );
    } catch (_) {
      await Clipboard.setData(const ClipboardData(text: url));
      SmartDialog.showToast('打开失败，已复制地址');
    }
  }

  /// 桌面系统行为（Windows 托盘 UI，2026-10-16）：关闭窗口默认最小化到
  /// 托盘——进程/服务/网关保持运行，恢复窗口不重复拉起服务；托盘菜单
  /// 「退出」走完整清算（停服务/插件/worker，退出即端口净空）
  Widget _desktopCard() {
    return Card(
      child: SwitchListTile(
        dense: true,
        title: const Text('关闭窗口时最小化到托盘', style: TextStyle(fontSize: 13)),
        subtitle: const Text(
          '进程与服务保持运行；托盘图标右键可显示窗口或退出',
          style: TextStyle(fontSize: 11),
        ),
        value: Pref.closeToTray,
        onChanged: (v) {
          Pref.closeToTray = v;
          setState(() {});
        },
      ),
    );
  }

  /// TG 官方频道：系统 intent 外链打开（Android 装了 Telegram 直接进 app，
  /// 否则浏览器开 t.me 页有安装引导；桌面走默认浏览器）——不走内嵌 WebView
  /// （TG 邀请页的「View in Telegram」是 tg:// 死链）。失败回落复制地址
  Future<void> _openTgChannel() async {
    const url = kTgChannelUrl;
    try {
      final ok = await launchUrl(Uri.parse(url),
          mode: LaunchMode.externalApplication);
      if (ok) return;
    } catch (_) {}
    await Clipboard.setData(const ClipboardData(text: url));
    SmartDialog.showToast('打开失败，已复制频道地址（可在 Telegram 内粘贴加入）');
  }

  Widget _pluginRepoCard() {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: ListTile(
        dense: true,
        leading:
            Icon(Icons.extension_outlined, size: 20, color: cs.primary),
        title: const Text('插件仓库', style: TextStyle(fontSize: 13)),
        subtitle: const Text('github.com/hjdhnx/dsplayer-plugin',
            style: TextStyle(fontSize: 11)),
        onTap: _openPluginRepo,
      ),
    );
  }

  /// 隐私政策入口（2026-10-20，众筹版合规）
  Widget _privacyCard() {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: ListTile(
        dense: true,
        leading: Icon(Icons.privacy_tip_outlined, size: 20, color: cs.primary),
        title: const Text('隐私政策', style: TextStyle(fontSize: 13)),
        subtitle: const Text('我们收集什么 · 匿名统计说明与关闭方式',
            style: TextStyle(fontSize: 11)),
        trailing: const Icon(Icons.chevron_right, size: 18),
        onTap: () => Get.toNamed(Routes.privacy),
      ),
    );
  }

  /// 第三方组件归属声明入口（B4-1，2026-10-19）：native 二进制与插件
  /// 的许可义务说明（LicenseRegistry 只覆盖 pub 依赖，覆盖不到这些）。
  Widget _attributionCard() {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: ListTile(
        dense: true,
        leading: Icon(Icons.policy_outlined, size: 20, color: cs.primary),
        title: const Text('开源组件与许可', style: TextStyle(fontSize: 13)),
        subtitle: const Text('第三方归属声明 · 许可全文',
            style: TextStyle(fontSize: 11)),
        trailing: const Icon(Icons.chevron_right, size: 18),
        onTap: _showAttributionSheet,
      ),
    );
  }

  /// 归属声明弹层：分组卡片 + 每组条目（名称/许可/义务要点），底部
  /// 「查看完整许可原文」跳 Flutter LicenseRegistry 页。
  Future<void> _showAttributionSheet() {
    return showAppSheet<void>(
      context,
      title: '开源组件与许可',
      heightFactor: 0.75,
      child: sheetScrollBody(
        context,
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final g in kAttributions) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 8, bottom: 2),
                  child: Text(
                    g.title,
                    style: const TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  g.blurb,
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                for (final e in g.entries)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 9),
                    decoration: BoxDecoration(
                      color: AppColors.bgSurface,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                e.name,
                                style: const TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600),
                              ),
                            ),
                            if (e.version != null)
                              Text(
                                e.version!,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          e.license,
                          style: TextStyle(
                            fontSize: 11,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                        if (e.note != null) ...[
                          const SizedBox(height: 3),
                          Text(
                            e.note!,
                            style: TextStyle(
                              fontSize: 10.5,
                              height: 1.45,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                const SizedBox(height: 4),
              ],
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _openLicenseFromSheet,
                  icon: const Icon(Icons.description_outlined, size: 18),
                  label: const Text('查看完整许可原文',
                      style: TextStyle(fontSize: 13)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 弹层内「查看完整许可原文」：先关弹层，**下一帧**再推许可页。
  ///
  /// 不能同帧 pop + push（2026-10-19 真机红屏实锤）：`showLicensePage`
  /// 内部用 `InheritedTheme.capture(from: context, to: navigator.context)`
  /// 从当前元素向上抓主题——若与弹层 deactivate 同帧，被抓的
  /// InheritedElement 在仍有 dependents 时被销毁，直接命中
  /// `framework.dart` 的 `_dependents.isEmpty` 断言（FLUTTER-FATAL 红屏）。
  void _openLicenseFromSheet() {
    Navigator.of(context).pop();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _showLicenseRegistry();
    });
  }

  /// 许可原文页（pub 依赖全量许可，LicenseRegistry 自动汇总）。
  ///
  /// **刻意不用 showLicensePage**：它内部的 InheritedTheme.capture 是上述
  /// 断言崩溃的来源；这里直接推标准路由，主题由 MaterialApp 正常继承。
  void _showLicenseRegistry() {
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => LicensePage(
          applicationName: Constants.appName,
          applicationVersion: Constants.appVersion,
          applicationLegalese: '本软件为独立产品；第三方组件版权归各自作者。',
        ),
      ),
    );
  }

  /// 官方 TG 频道卡（2026-10-16）：插件仓库下方，软件官方交流/更新频道
  Widget _tgChannelCard() {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: ListTile(
        dense: true,
        leading: Icon(Icons.telegram, size: 20, color: cs.primary),
        title: const Text('官方 TG 频道', style: TextStyle(fontSize: 13)),
        subtitle: const Text('t.me/+lvjAXL4Qh0VjOTI1 · 软件更新与交流',
            style: TextStyle(fontSize: 11)),
        onTap: _openTgChannel,
      ),
    );
  }

  Widget _factoryResetCard() {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: ListTile(
        dense: true,
        leading: Icon(Icons.restart_alt_outlined, size: 20, color: cs.error),
        title: Text('恢复出厂设置',
            style: TextStyle(fontSize: 13, color: cs.error)),
        subtitle: const Text(
            '全部设置恢复默认（含主题色）；源/电视/弹幕接口与插件不受影响',
            style: TextStyle(fontSize: 11)),
        onTap: _confirmFactoryReset,
      ),
    );
  }

  Widget _diagnosticCard() {
    const levels = LogLevel.values;
    final stored = Pref.logLevel;
    final effective = LogSettings.levelFloor.clamp(0, levels.length - 1);
    return Card(
      child: Column(
        children: [
          SwitchListTile(
            dense: true,
            title: const Text('悬浮日志', style: TextStyle(fontSize: 13)),
            subtitle: const Text('开启后出现可拖动的日志悬浮按钮与日志窗',
                style: TextStyle(fontSize: 11)),
            value: Pref.logEnabled,
            onChanged: (v) {
              LogSettings.setEnabled(v);
              setState(() {});
            },
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.filter_alt_outlined, size: 18),
            title: const Text('日志级别', style: TextStyle(fontSize: 13)),
            subtitle: Text(
                '低于该级别的日志不入缓冲（当前：'
                '${stored < 0 ? '默认·' : ''}${levels[effective].cn}）',
                style: const TextStyle(fontSize: 11)),
            trailing: PopupMenuButton<int>(
              // -1 = 跟随运行时默认（debug 全收 / release 信息级起），
              // 显式选择的 >=0 值优先（HARMONY-DIAG-DESIGN §3.1）
              initialValue: stored.clamp(-1, levels.length - 1),
              onSelected: (idx) {
                Pref.logLevel = idx;
                setState(() {});
              },
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: -1,
                  child: Text('跟随默认（release 信息级 / debug 全部）',
                      style: TextStyle(fontSize: 13)),
                ),
                for (var i = 0; i < levels.length; i++)
                  PopupMenuItem(
                    value: i,
                    child: Text('${levels[i].cn}（${levels[i].label} 以上）',
                        style: const TextStyle(fontSize: 13)),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Text(
                    stored < 0
                        ? '默认'
                        : levels[stored.clamp(0, levels.length - 1)].label,
                    style: const TextStyle(fontSize: 13)),
              ),
            ),
          ),
          // 审计项：默认折叠，长按版本号 5 次解锁（§4.1 分级解锁策略）
          if (Pref.logAuditUnlocked)
            SwitchListTile(
              dense: true,
              title: const Text('记录操作审计', style: TextStyle(fontSize: 13)),
              subtitle: const Text('记录换源/起播/设置变更等操作流水（只记事实不记内容）',
                  style: TextStyle(fontSize: 11)),
              value: Pref.logAudit,
              onChanged: (v) {
                Pref.logAudit = v;
                if (v) {
                  Audit.log('pref.set', target: '记录操作审计', after: {'v': 'true'});
                }
                setState(() {});
              },
            ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.ios_share, size: 18),
            title: const Text('导出日志', style: TextStyle(fontSize: 13)),
            subtitle: ValueListenableBuilder<int>(
              valueListenable: LogBus.instance.revision,
              builder: (_, _, _) => Text('当前缓冲 ${LogBus.instance.totalCount} 条',
                  style: const TextStyle(fontSize: 11)),
            ),
            onTap: () => LogExporter.showExportSheet(context),
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.bug_report_outlined, size: 18),
            title: const Text('生成播放诊断报告', style: TextStyle(fontSize: 13)),
            subtitle: const Text('播放异常反馈用：设备信息 + 播放时间线，可直接转发给开发者',
                style: TextStyle(fontSize: 11)),
            onTap: _generateDiagReport,
          ),
        ],
      ),
    );
  }
}

/// 激活码输入弹窗（open 版已废弃授权，保留类仅供历史路由引用占位，不再挂载）
class _ProActivateDialog extends StatefulWidget {
  const _ProActivateDialog({required this.licensed});

  final bool licensed;

  @override
  State<_ProActivateDialog> createState() => _ProActivateDialogState();
}

class _ProActivateDialogState extends State<_ProActivateDialog> {
  @override
  Widget build(BuildContext context) {
    final dctx = context;
    return AlertDialog(
      title: const Text('关于 Pro'),
      content: const Text(
        'open 版无需授权，全部功能对所有人开放。',
        style: TextStyle(fontSize: 12),
      ),
      actions: [
        dialogActionRow([
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(),
            child: const Text('知道了'),
          ),
        ]),
      ],
    );
  }
}

Future<void> applyFactoryReset() async {
  await Pref.resetToFactory();
  // 1) 站点：activeProfileId 已重置为「不使用接口」，重建合成视图
  if (Get.isRegistered<SiteController>()) {
    final site = SiteController.to;
    // 与 SiteController.noneProfileId 同值（storage_pref 侧写入的也是它）
    site.activeProfileId.value = SiteController.noneProfileId;
    site.homeSiteKey.value = null;
    site.reloadFromBox();
  }
  // 2) 壳：底栏开关回默认（首页/AI/实验室开，点播/电视/搜索/书架关）、
  //    自定义 tab 全停用 → 重新读 Pref 写回 Rx
  if (Get.isRegistered<ShellController>()) {
    // ignore: cascade_invocations —— 逐项对账默认值
    ShellController.to
      ..showHomeTab.value = Pref.showHomeTab
      ..showVodTab.value = Pref.showVodTab
      ..showLiveTab.value = Pref.showLiveTab
      ..showSearchTab.value = Pref.showSearchTab
      ..showAgentTab.value = Pref.showAgentTab
      ..showLabTab.value = Pref.showLabTab
      ..customTabs.assignAll(Pref.customTabs)
      // 页面槽位可能变化（自定义 tab 全停用）：index 归零防越界
      ..index.value = 0;
  }
  // 3) 主题色 + 全树重建（外观/密度/背景等一并生效）
  AppColors.applyThemeColor(Pref.customColor);
  ThemeUtils.bumpRevision();
  // 4) 首页常驻页按新模式重建（浏览器模式才有意义，revision 已驱动）
  ProCatalog.homeSourceModeRevision.value++;
}
