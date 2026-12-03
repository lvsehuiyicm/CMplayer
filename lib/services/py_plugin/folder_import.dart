import 'dart:io' show Directory;

import 'package:collection/collection.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/qjs_plugin/qjs_source_store.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/recursive_list.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/widgets.dart' show BuildContext;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

/// 文件夹导入共享流程（Stage 8 自 PySourcesPage._importFolder 原样抽出，
/// py 源管理页与独立源管理页共用；行为与原方法一行不差）。
///
/// 流程：权限检查 → SAF 选目录 → 可读性探测 → py 递归 2 层 + js 顶层
/// 扫描 → 文件夹持久化进导入列表 → 强制同步 → 按新增/失败/已存在/跳过
/// 报数。直接读原文件夹，不复制文件；同名撞 key 时后扫的覆盖，已存在的
/// 重复源单独计数，不再记进失败（Stage 5d，计划 §8.2）。
///
/// 返回值：true = 走完了扫描+同步+报数（调用方需要时刷新自己的列表）；
/// false = 提前退出（没权限/用户取消/文件夹不存在或不可读/导入异常）。
/// 原方法尾部的 setState 是页内行为，不进 helper——调用方按返回值自行刷新。
/// 另：原方法在「文件夹不可读」分支调的 _requestStorage，本质是走一次
/// 权限请求（PyPluginManager.ensureStoragePermission）；它附带的页面
/// _refresh 在这里省掉——PySourcesPage 从系统设置返回时有 resume 观察者
/// 自动刷新，独立源管理页的列表是 Obx 响应式的。
abstract final class FolderImport {
  FolderImport._();

  /// 导入文件夹：选一个文件夹，里面的 .py/.js 一次全导成源。
  static Future<bool> importFolder(BuildContext context) async {
    try {
      // 没权限先走授权流程（系统页 / SAF 文件夹授权），别直接进选择器：
      // 否则用户授权了文件夹，扫描却因 dart:io 列不出文件报 0 个
      if (!await StoragePermission.has()) {
        final err = await StoragePermission.ensureCompatible();
        if (err != null) {
          SmartDialog.showToast(err);
          return false;
        }
      }
      final folderPath = await PathPicker.pickDirectory();
      if (folderPath == null) return false; // 用户取消或解析失败（PathPicker 已 toast）
      final dir = Directory(folderPath);
      if (!dir.existsSync()) {
        SmartDialog.showToast('文件夹不存在或无法访问');
        return false;
      }
      // 可读性探测：目录 stat 得通但列不出 = 没权限，别当成空文件夹
      // 走扫描报 0 个（SAF 授权未放行直接路径时就是这个表现）
      var readable = true;
      try {
        dir.listSync();
      } catch (_) {
        readable = false;
      }
      if (!readable) {
        // 异步等待后用 context 前先检查 mounted（静态检查 use_build_context_synchronously）
        if (!context.mounted) return false;
        final ok = await confirmAction(
          context,
          content: '文件夹无法读取：请先在系统设置里给 CMplayer 开「所有文件访问」权限，否则导入的源读不出来。',
          confirmText: '去开启',
        );
        if (!context.mounted) return false;
        if (ok) {
          final err = await PyPluginManager.ensureStoragePermission();
          if (err != null) SmartDialog.showToast(err);
        }
        return false;
      }
      SmartDialog.showLoading(msg: '正在导入文件夹…');
      // 枚举候选（复用扫描逻辑，不复制文件）
      final pyScanned =
          await PySourceStore.scanLocalSourcesParsedIn([folderPath]);
      final jsScanned = QjsSourceStore.scanLocalSitesIn([folderPath]);
      // 跳过计数：walk 一次（比扫描多探几层，把超深文件也计入跳过），
      // 排除已是候选的文件
      final pyPaths = pyScanned.map((s) => s.path).toSet();
      final jsPaths = jsScanned.map((s) => s.api).toSet();
      final dirDepth =
          dir.uri.pathSegments.where((s) => s.isNotEmpty).length;
      var skipped = 0;
      for (final f in listFilesDeep(dir, maxDepth: 10)) {
        if (pyPaths.contains(f.path)) continue;
        final depth =
            f.uri.pathSegments.where((s) => s.isNotEmpty).length;
        if (depth == dirDepth + 1 && jsPaths.contains(f.path)) continue;
        skipped++;
      }
      // 持久化文件夹（去重）：以后同步时一并扫描
      final folders = Pref.importedSourceFolders;
      if (!folders.contains(folderPath)) {
        Pref.importedSourceFolders = [...folders, folderPath];
      }
      // 同步（强制重扫，绕过 15s 去重窗口）
      // 报数按注册表口径（manualSiteKeys）：视图在文件夹/接口模式下是裁剪
      // 过的，按视图算会把已入库的源报成失败（2.1.1 实锤）。
      final beforeKeys = SiteController.to.manualSiteKeys;
      await SiteController.to.syncPyLocalSources(force: true);
      await SiteController.to.syncQjsLocalSources();
      SmartDialog.dismiss(status: SmartStatus.loading);
      // 报数：新增 / 失败（解析失败、被丢弃）/ 已存在（同名重复源）/ 跳过
      final afterSites = SiteController.to.sites;
      final afterKeys = SiteController.to.manualSiteKeys;
      var newPy = 0, newJs = 0, existed = 0;
      String? firstNewKey;
      final failed = <String>[];
      for (final s in pyScanned) {
        final key = '${PySourceStore.localKeyPrefix}${s.stem}';
        if (!afterKeys.contains(key)) {
          failed.add(s.stem);
          continue;
        }
        if (!beforeKeys.contains(key)) {
          newPy++;
          firstNewKey ??= key;
          continue;
        }
        // 已存在：导入前就已注册的同名源（无论来自本文件还是别处同名
        // 文件）——重复导入不算失败，单独计数
        existed++;
      }
      for (final s in jsScanned) {
        final stem = s.key.substring(QjsSourceStore.localKeyPrefix.length);
        if (!afterKeys.contains(s.key)) {
          failed.add(stem);
          continue;
        }
        if (!beforeKeys.contains(s.key)) {
          newJs++;
          firstNewKey ??= s.key;
          continue;
        }
        existed++;
      }
      // 导入成功后当前源为空时自动选第一个新导入的源：全新安装时首页
      // 跟随 current，导入不设 current 的话首页仍提示配置接口
      final firstKey = firstNewKey;
      if (SiteController.to.current.value == null && firstKey != null) {
        final first = afterSites.firstWhereOrNull((e) => e.key == firstKey);
        if (first != null) SiteController.to.setCurrent(first);
      }
      // 文件夹里一个文件都没有时别报“已导入 0 个”——那是空文件夹，
      // 不是导入失败（读不到的情况前面已拦截，不会走到这里）
      if (newPy == 0 && newJs == 0 && failed.isEmpty && existed == 0 && skipped == 0) {
        SmartDialog.showToast('文件夹为空，未导入任何源');
      } else {
        SmartDialog.showToast(
          '已导入 $newPy 个 py、$newJs 个 js，失败 ${failed.length} 个'
          '${existed == 0 ? '' : '，已存在 $existed 个'}，跳过 $skipped 个'
          '${failed.isEmpty ? '' : '（${failed.take(2).join('、')}…）'}',
        );
      }
      return true;
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入失败：$e');
      return false;
    }
  }
}
