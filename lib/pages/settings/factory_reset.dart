import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/pages/shell/shell_page.dart' show ShellController;
import 'package:ds_player/plugin/player_kernel/widgets/kernel_osd_overlay.dart'
    show PlayerOsd;
import 'package:ds_player/services/site/site_service.dart' show SiteController;
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:get/get.dart';

/// 恢复出厂设置（2026-12-03 从已删除的关于页挪到这里：关于 tab 已拿掉，
/// 自动化 factoryreset 通道仍用它）。
/// 语义 = UI 全重置 + 用户配置保留。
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
  // 2) 壳：底栏开关回默认（首页开，点播/电视/搜索/书架关）、
  //    自定义 tab 全停用 → 重新读 Pref 写回 Rx
  if (Get.isRegistered<ShellController>()) {
    // ignore: cascade_invocations —— 逐项对账默认值
    ShellController.to
      ..showHomeTab.value = Pref.showHomeTab
      ..showVodTab.value = Pref.showVodTab
      ..showLiveTab.value = Pref.showLiveTab
      ..showSearchTab.value = Pref.showSearchTab
      ..customTabs.assignAll(Pref.customTabs)
      // 页面槽位可能变化（自定义 tab 全停用）：index 归零防越界
      ..index.value = 0;
  }
  // 3) 主题色 + 全树重建（外观/密度/背景等一并生效）
  AppColors.applyThemeColor(Pref.customColor);
  ThemeUtils.bumpRevision();
  // 4) 首页常驻页按新模式重建（浏览器模式才有意义，revision 已驱动）
  ProCatalog.homeSourceModeRevision.value++;
  // 5) 屏显开关：静态 Rx 只在初始化读一次 Pref，恢复出厂后重读，
  // 否则 OSD 开关失灵到下次重启（2.1.10）
  PlayerOsd.reloadFromPref();
}
