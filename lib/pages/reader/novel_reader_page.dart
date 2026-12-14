import 'dart:async' show unawaited;

import 'package:ds_player/models/t4/t4.dart' show PlayType;
import 'package:ds_player/pages/reader/comic_reader_view.dart';
import 'package:ds_player/pages/reader/novel_reader_view.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/plugin/player_kernel/utils/fullscreen.dart'
    show recoverSystemBarsToShellDefault;
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 全屏沉浸阅读路由页（docs/reader/READER-DESIGN.md §八 P1 透明悬浮式）：
/// **不再隐藏系统栏**——状态栏透明悬浮在阅读背景上（微信读书式），
/// 图标明暗随当前阅读主题/内容类型反转（纸白系深色图标、夜间/漫画浅色），
/// 正文版心经 SafeArea 从状态栏下沿起步，顶部永不出现黑条。
/// 共享 detail 域 ReaderController（路由页只 Get.find，dispose 不注销）。
class NovelReaderPage extends StatefulWidget {
  const NovelReaderPage({super.key});

  @override
  State<NovelReaderPage> createState() => _NovelReaderPageState();
}

class _NovelReaderPageState extends State<NovelReaderPage> {
  @override
  void dispose() {
    // 系统栏恢复必须最先执行：下面 recordProgress 会触发 Rx → 树锁定中
    // Obx markNeedsBuild 抛异常中断 dispose（实锤：恢复行在后面时永远
    // 执行不到，退出全屏蒙雾）——pop 后详情页不 repaint 无 region 重发，
    // 本页阅读态样式（pics=浅色图标）残留 → 浅色图标浮日场背景「蒙雾」
    unawaited(recoverSystemBarsToShellDefault());
    try {
      if (Get.isRegistered<ReaderController>()) {
        final reader = Get.find<ReaderController>();
        // 通知预览实例做一次性页码对齐（读 comicPageSync；放最前避免被
        // 后续 Rx 抖动影响）
        reader.fullscreenCloseTick.value++;
        // 离线模式（书架直开）路由即宿主：销毁临时控制器；detail 域的保留
        if (reader.isOffline) {
          // 退全屏时落一次进度（翻章/防抖之外的最后兜底）
          reader
            ..recordProgress()
            ..exitOffline();
          Get.delete<ReaderController>();
        } else {
          // 退全屏时落一次进度（翻章/防抖之外的最后兜底）
          reader.recordProgress();
        }
      }
    } catch (_) {
      // 进度落盘失败不阻断 dispose（树锁定期 Rx 通知必炸，进度由翻章/
      // 防抖路径已记过，此处只是兜底）
    }
    super.dispose();
  }

  /// 状态栏样式随阅读内容：漫画黑底 → 浅色图标，阅读主题深浅判定统一走
  /// readerThemeIsDark（升级稿 §五：adaptive 透明背景委托壳子 isDark，
  /// 其余按色板亮度——替代旧 theme == night 散判断，13 主题全适配）。
  /// 底部导航条同样透明（boot edgeToEdge 语义延续，图标随之明暗）。
  SystemUiOverlayStyle _overlayStyle(ReaderController reader) {
    final kind = reader.kind.value;
    final theme = reader.novelSettings.value.theme;
    final lightIcons = kind == PlayType.pics ||
        (kind == PlayType.novel &&
            readerThemeIsDark(theme, shellIsDark: AppColors.isDark));
    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      statusBarIconBrightness:
          lightIcons ? Brightness.light : Brightness.dark,
      statusBarBrightness:
          lightIcons ? Brightness.dark : Brightness.light, // iOS
      systemNavigationBarIconBrightness:
          lightIcons ? Brightness.light : Brightness.dark,
    );
  }

  @override
  Widget build(BuildContext context) {
    final reader = Get.find<ReaderController>();
    return Obx(() {
      // 沉浸壳按当前章内容类型分派视图（源混型/换书/主题切换即时刷新）
      final kind = reader.kind.value;
      return AnnotatedRegion<SystemUiOverlayStyle>(
        value: _overlayStyle(reader),
        child: kind == PlayType.pics
            ? const ComicReaderView(immersive: true)
            : const NovelReaderView(immersive: true),
      );
    });
  }
}
