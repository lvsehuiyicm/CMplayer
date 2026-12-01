import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/source_check/risk_check_controller.dart';
import 'package:ds_player/pages/source_check/site_trash_page.dart';
import 'package:ds_player/pages/source_check/source_check_controller.dart';
import 'package:ds_player/pages/source_check/source_check_page.dart';
import 'package:ds_player/router/media_route_guard.dart';
import 'package:ds_player/pages/category/category_controller.dart';
import 'package:ds_player/pages/category/category_page.dart';
import 'package:ds_player/pages/shared/route_backdrop.dart';
import 'package:ds_player/pages/settings/custom_tabs_page.dart';
import 'package:ds_player/pages/child_lock/child_lock_page.dart';
import 'package:ds_player/pages/web/web_fullscreen_page.dart';
import 'package:ds_player/pages/action/action_entry.dart';
import 'package:ds_player/pages/action/action_page.dart';
import 'package:ds_player/pages/action/self_search_page.dart';
import 'package:ds_player/pages/backup/backup_center_page.dart';
import 'package:ds_player/pages/web/webview_page.dart';
import 'package:ds_player/pages/detail/detail_controller.dart';
import 'package:ds_player/pages/detail/detail_page.dart';
import 'package:ds_player/pages/favorite/favorite_page.dart';
import 'package:ds_player/pages/shared/vod_entry.dart' show FolderArgs;
import 'package:ds_player/pages/folder/folder_controller.dart';
import 'package:ds_player/pages/folder/folder_page.dart';
import 'package:ds_player/pages/history/history_page.dart';
import 'package:ds_player/pages/plugins/plugins_page.dart';
import 'package:ds_player/pages/plugins/py_sources_page.dart';
import 'package:ds_player/pages/profile/disclaimer_page.dart';
import 'package:ds_player/pages/profile/privacy_page.dart';
import 'package:ds_player/pages/profile/changelog_page.dart';
import 'package:ds_player/pages/push/push_page.dart';
import 'package:ds_player/pages/search/search_page.dart';
import 'package:ds_player/pages/settings/settings_page.dart';
import 'package:ds_player/pages/shell/shell_page.dart';
import 'package:ds_player/pages/agent/source_scan_page.dart';
import 'package:ds_player/pages/lab/lab_page.dart';
import 'package:ds_player/pages/lab/lab_sniff_page.dart';
import 'package:ds_player/pages/lab/sandbox_page.dart';
import 'package:ds_player/pages/lab/shell_t4_page.dart';
import 'package:ds_player/pages/workspace/workspace_page.dart';
import 'package:get/get.dart';

abstract final class Routes {
  static const String shell = '/';
  static const String detail = '/detail';
  static const String favorite = '/favorite';
  static const String history = '/history';
  static const String search = '/search';
  static const String settings = '/settings';
  static const String plugins = '/plugins';
  static const String serviceWeb = '/plugins/service-web';
  static const String pySources = '/py-sources';
  /// 编程调试 IDE 单页（docs/plugin/PLAYGROUND-DESIGN.md）
  static const String workspace = '/workspace';
  static const String lab = '/lab';
  /// 前台嗅探页（可交互 WebView，手动点播放后取回直链，2026-10-17）
  static const String labSniff = '/lab/sniff';
  static const String sourceScan = '/source-scan';
  static const String sandbox = '/lab/sandbox';
  /// 壳转 T4 配置页（docs/lab/SHELL-TO-T4-DESIGN.md）
  static const String shellT4 = '/lab/shell-t4';
  /// 免责声明阅读页（docs/ui/DISCLAIMER-DESIGN.md）
  static const String disclaimer = '/disclaimer';
  static const String privacy = '/privacy';
  /// 更新日志阅读页（docs/ui/CHANGELOG-VIEWER-DESIGN.md）
  static const String changelog = '/changelog';
  // AI 助手路由已退役（AGENT-TAB-DESIGN §四.1）：壳内底栏 tab + openAgentTab() 咽喉
  static const String action = '/action';
  static const String actionWebview = '/action-webview';
  static const String actionSearch = '/action-search';
  /// folder 目录浏览页（嵌套 = 同路由重复 push，必须 preventDuplicates: false）
  static const String folder = '/folder';
  /// cr 跳转分类页（演员词条 → 多 tab 列表，arguments = CategoryArgs）
  static const String category = '/category';
  /// 自定义底部导航标签页管理页（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §六）
  static const String customTabs = '/custom-tabs';
  /// 手机推送引导页（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md §5.4）
  static const String push = '/push';
  /// 备份中心（docs/infra/BACKUP-RESTORE-DESIGN.md §六屏 B）
  static const String backupCenter = '/backup-center';
  /// 批量源检测页（docs/t4/SOURCE-CHECK-DESIGN.md §4.1）
  static const String sourceCheck = '/source-check';
  /// 源回收站页（§4.4）
  static const String siteTrash = '/site-trash';
  /// 【临时】粘贴探针页，排查完删除

  /// 童锁启动验证页（冷启动 initialRoute 落点，docs/ui/CHILD-LOCK-DESIGN.md）
  static const String childLock = '/child-lock';

  /// Web 源全屏路由页（docs/web/WEB-SOURCE-DESIGN.md §六，
  /// arguments = T4Site）
  static const String webFs = '/web-fs';

  // 所有路由统一包 RouteBackdrop：背景功能启用时页面 Scaffold 透明，
  // 转场动画期间会透出下层旧路由（「上个页面残影」，2026-10-04 根治）——
  // 转场中垫同源背景副本遮挡，动画结束 Offstage 露出全局背景层（见组件文档）
  static final List<GetPage> getPages = [
    GetPage(name: shell, page: () => const RouteBackdrop(child: ShellPage())),
    GetPage(
        name: webFs,
        page: () => RouteBackdrop(
            child: WebFullscreenPage(site: Get.arguments as T4Site))),
    GetPage(
        name: childLock,
        page: () => const RouteBackdrop(child: ChildLockPage())),
    // 控制器生命周期归路由：pop 时自动 onClose（修原先 State 内 Get.put 的实例滞留）
    GetPage(
      name: detail, middlewares: [MediaRouteGuard()],
      page: () => const RouteBackdrop(child: DetailPage()),
      binding: BindingsBuilder(() {
        Get
          ..put(DetailController());
      }),
    ),
    GetPage(
        name: favorite, middlewares: [MediaRouteGuard()], page: () => const RouteBackdrop(child: FavoritePage())),
    GetPage(
        name: history, middlewares: [MediaRouteGuard()], page: () => const RouteBackdrop(child: HistoryPage())),
    GetPage(
        name: search, middlewares: [MediaRouteGuard()], page: () => const RouteBackdrop(child: SearchPage())),
    GetPage(name: push, page: () => const RouteBackdrop(child: PushPage())),
    GetPage(
        name: settings,
        page: () => RouteBackdrop(
            child: SettingsPage(
                initialTab: Get.arguments is int ? Get.arguments as int : 0))),
    GetPage(
        name: plugins, page: () => const RouteBackdrop(child: PluginsPage())),
    GetPage(
        name: serviceWeb,
        // 共用 WebView 页（webview_page.dart）：服务页 = 本机地址 + host 白名单
        page: () => RouteBackdrop(
            child: AppWebviewPage(args: Get.arguments as WebviewPageArgs))),
    GetPage(
        name: pySources, middlewares: [MediaRouteGuard()],
        page: () => const RouteBackdrop(child: PySourcesPage())),
    GetPage(
        name: workspace,
        page: () => const RouteBackdrop(child: WorkspacePage())),
    // 实验室（2026-10-13）：孵化功能收口——嗅探测试/壳转T4占位/编程调试
    GetPage(
        name: lab, page: () => const RouteBackdrop(child: LabPage())),
    // 前台嗅探（2026-10-17）：可交互 WebView，手动点播放后取回直链
    GetPage(
        name: labSniff,
        page: () => RouteBackdrop(
            child: LabSniffPage(args: Get.arguments as LabSniffPageArgs))),
    // 智能安装·AI 风险扫描（2026-10-14）：ImportGate 智能安装按钮转发入口
    GetPage(
        name: sourceScan,
        page: () => const RouteBackdrop(child: SourceScanPage())),
    GetPage(
        name: sandbox,
        page: () => const RouteBackdrop(child: SandboxPage())),
    GetPage(
        name: shellT4,
        page: () => const RouteBackdrop(child: ShellT4Page())),
    GetPage(
        name: disclaimer,
        page: () => const RouteBackdrop(child: DisclaimerPage())),
    GetPage(
        name: privacy,
        page: () => const RouteBackdrop(child: PrivacyPage())),
    GetPage(
        name: changelog,
        page: () => const RouteBackdrop(child: ChangelogPage())),
    GetPage(
        name: backupCenter,
        page: () => const RouteBackdrop(child: BackupCenterPage())),
    // 源检测页：控制器生命周期归路由（pop 自动 onClose，重进回看上次报告）
    GetPage(
        name: sourceCheck, middlewares: [MediaRouteGuard()],
        page: () => const RouteBackdrop(child: SourceCheckPage()),
        binding: BindingsBuilder(() {
          // 有效性 + 风险检测双控制器（SOURCE-RISK-CHECK-DESIGN §五）
          Get
            ..put(SourceCheckController())
            ..put(RiskCheckController());
        })),
    GetPage(
        name: siteTrash,
        page: () => const RouteBackdrop(child: SiteTrashPage())),
    // action 动态页：arguments = ActionPageArgs
    GetPage(
        name: action,
        page: () => RouteBackdrop(
            child: ActionPage(args: Get.arguments as ActionPageArgs))),
    GetPage(
        name: actionWebview,
        // 共用 WebView 页（webview_page.dart）：action browser/webview 全放行
        page: () => RouteBackdrop(
            child: AppWebviewPage(args: Get.arguments as WebviewPageArgs))),
    GetPage(
        name: actionSearch,
        page: () => RouteBackdrop(
            child: SelfSearchPage(args: Get.arguments as SelfSearchPageArgs))),
    // folder 目录页：arguments = FolderArgs。嵌套 push 的同名路由各挂
    // 各的控制器——Get.put 不带 tag 会共享实例（第一层列表被第二层
    // 覆写），tag 隔离勿省（docs/t4/FOLDER-DESIGN.md §3.3）
    GetPage(
        name: folder, middlewares: [MediaRouteGuard()],
        page: () => RouteBackdrop(
            child: FolderBrowsePage(args: Get.arguments as FolderArgs)),
        binding: BindingsBuilder(() {
          final a = Get.arguments as FolderArgs;
          Get.put(FolderController(a), tag: a.tag);
        })),
    // cr 跳转分类页：tag 隔离（详情→off→分类页→详情→off→分类页两层并存）
    GetPage(
        name: category, middlewares: [MediaRouteGuard()],
        page: () => RouteBackdrop(
            child: CategoryPage(args: Get.arguments as CategoryArgs)),
        binding: BindingsBuilder(() {
          final a = Get.arguments as CategoryArgs;
          Get.put(CategoryController(a), tag: a.tag);
        })),
    // 自定义标签页管理页（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §六屏②）
    GetPage(
        name: customTabs,
        page: () => const RouteBackdrop(child: CustomTabsPage())),
  ];
}
