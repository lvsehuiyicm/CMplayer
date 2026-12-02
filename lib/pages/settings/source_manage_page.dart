import 'package:ds_player/pages/settings/tabs/site_manage_tab.dart';
import 'package:material_ui/material_ui.dart';

/// 独立源管理页（Stage 8 跟进：源管理从设置页 tab 独立出来——我的页
/// 「源管理」行、顶部统计「源」数字、推送接口、电视页管理入口都跳这里；
/// 设置页只剩播放器/外观/数据/关于 4 个 tab）。
/// 内容就是原来设置-源管理 tab 的 SiteManageTab（无参 const widget，
/// 不依赖父级 TabController/回调；推送预填 PendingSitePreset.consume()
/// 在它自己里边，跟着走）。
class SourceManagePage extends StatelessWidget {
  const SourceManagePage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('源管理')),
      body: const SiteManageTab(),
    );
  }
}
