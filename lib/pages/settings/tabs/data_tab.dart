import 'dart:convert' show utf8;
import 'dart:io' show Platform;

import 'package:collection/collection.dart';
import 'package:ds_player/common/constants.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/services/diag/jar_exporter.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;
import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart' show SettingBoxKey;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 数据管理：图片缓存与加载 + 收藏/历史导出导入 + 清空搜索历史
class DataTab extends StatefulWidget {
  const DataTab({super.key});

  @override
  State<DataTab> createState() => _DataTabState();
}

class _DataTabState extends State<DataTab> {
  @override
  void initState() {
    super.initState();
    UiActions.bindScope('settings.data', {
      // 备份与恢复入口卡（BACKUP-RESTORE-DESIGN §六屏 A）
      'settings.data.backup': () => Get.toNamed(Routes.backupCenter),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('settings.data');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final favorite = Get.find<FavoriteService>();
    final history = Get.find<HistoryService>();
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        _backupEntryCard(),
        const SizedBox(height: 12),
        _imageCard(),
        const SizedBox(height: 12),
        Card(
          child: Column(
            children: [
              ListTile(
                dense: true,
                leading: const Icon(Icons.ios_share, size: 18),
                title: const Text(
                  '导出收藏 / 导出历史',
                  style: TextStyle(fontSize: 13),
                ),
                subtitle: const Text(
                  '单类细粒度；全量备份请用上方「备份与恢复」',
                  style: TextStyle(fontSize: 11),
                ),
                onTap: () =>
                    _export(context, 'favorites', favorite.exportJson()),
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.ios_share, size: 18),
                title: const Text('导出历史', style: TextStyle(fontSize: 13)),
                onTap: () =>
                    _export(context, 'histories', history.exportJson()),
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.download, size: 18),
                title: const Text('导入收藏', style: TextStyle(fontSize: 13)),
                onTap: () => _import(context, favorite.importJson),
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.download, size: 18),
                title: const Text('导入历史', style: TextStyle(fontSize: 13)),
                onTap: () => _import(context, history.importJson),
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.delete_outline, size: 18),
                title: const Text('清空搜索历史', style: TextStyle(fontSize: 13)),
                onTap: () async {
                  final ok = await confirmAction(
                    context,
                    content: '确定清空全部搜索历史？清空后不可恢复。',
                    confirmText: '清空',
                  );
                  if (!ok) return;
                  GStorage.clearSearchHistory();
                  // 清空语义闭环（2.1.10）：作废 historyWord 备份，防「清空 →
                  // 损坏恢复 → 搜索历史复活」（discard 放调用方：storage.dart
                  // 引 box_backup 会成循环 import）
                  BoxBackups.historyWord.discard();
                  SmartDialog.showToast('已清空');
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        // 原型屏 A：数据安全说明（L1 防损层的用户感知说明）
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: AppColors.bgSurface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.text3.withValues(alpha: 0.2)),
          ),
          child: const Text(
            '数据安全说明：观看历史 / 接口配置 / 收藏 / 设置均有'
            '崩溃防损快照（应用数据目录内自动维护），异常清空后下次启动'
            '自动还原，无需手动操作。',
            style: TextStyle(fontSize: 11),
          ),
        ),
        const SizedBox(height: 12),
        // 悬浮日志（2.1.19）：屏幕边上出现日志按钮，点开实时看日志、导出
        // 分享；此前只有调试命令能开，设置里没有入口。开关走 LogSettings
        //（打开强制精简模式，关闭重置窗口位置），不直写 Pref
        Card(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ValueListenableBuilder<bool>(
                valueListenable: LogSettings.enabled,
                builder: (context, enabled, _) => SwitchListTile(
                  dense: true,
                  title: const Text('悬浮日志', style: TextStyle(fontSize: 13)),
                  subtitle: const Text(
                    '屏幕边上出现日志按钮，点开可实时看日志、导出分享',
                    style: TextStyle(fontSize: 11),
                  ),
                  value: enabled,
                  onChanged: LogSettings.setEnabled,
                ),
              ),
              // 导出嗷呜二阶段 jar（诊断取证，一次性）：嗷呜启动器下载的真蜘蛛
              // woshinidie.jar 落在应用私有目录 files/aowu/ 下，点一下拷到
              // /sdcard/cmplayer/，供开发侧读真代码定位点卡闪退；未下载会提示
              if (Platform.isAndroid)
                ListTile(
                  dense: true,
                  leading:
                      const Icon(Icons.file_download_outlined, size: 18),
                  title: const Text(
                    '导出嗷呜二阶段 jar',
                    style: TextStyle(fontSize: 13),
                  ),
                  subtitle: const Text(
                    '把已下载的 woshinidie.jar 拷到 /sdcard/cmplayer/（未下载会提示）',
                    style: TextStyle(fontSize: 11),
                  ),
                  onTap: _exportSpiderJar,
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        // 版本号（2026-12-03 用户决定：关于 tab 拿掉后，版本号放数据页最下方；
        // 弱色字直接放壁纸上看不清，改成与数据安全说明同款白底卡 + 正常字色；
        // 上下间距与其他卡一致都是 12：上边 12，下边不另加、靠 ListView 自身的 12 内边距）
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: AppColors.bgSurface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.text3.withValues(alpha: 0.2)),
          ),
          child: Center(
            child: Text(
              'v${Constants.appVersion}',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ),
      ],
    );
  }

  /// 备份与恢复入口卡：样式与同页其他卡一致（普通 Card + dense ListTile，
  /// 2026-10-04 用户拍板，去主题色高亮底），信息与点击行为不变
  Widget _backupEntryCard() {
    final lastAt = GStorage.setting.get(SettingBoxKey.backupLastAt)?.toString();
    final lastLabel = lastAt == null
        ? '尚未备份'
        : '上次备份：${_fmtBackupTime(lastAt)}';
    return Card(
      margin: EdgeInsets.zero,
      child: ListTile(
        dense: true,
        leading: const Icon(Icons.verified_user_outlined, size: 18),
        title: const Text('备份与恢复', style: TextStyle(fontSize: 13)),
        subtitle: Text(
          '自动快照防丢失 · 接口/收藏/历史/外观/插件/服务全量导出导入 · 跨设备迁移\n$lastLabel',
          style: const TextStyle(fontSize: 11),
        ),
        isThreeLine: true,
        trailing: const Icon(Icons.chevron_right, size: 20),
        onTap: () => Get.toNamed(Routes.backupCenter),
      ),
    );
  }

  static String _fmtBackupTime(String iso) {
    final t = DateTime.tryParse(iso);
    if (t == null) return iso;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final that = DateTime(t.year, t.month, t.day);
    final hm =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    if (that == today) return '今天 $hm';
    if (that == today.subtract(const Duration(days: 1))) return '昨天 $hm';
    return '${t.month}-${t.day} $hm';
  }

  /// 图片设置合一卡：下载并发数（P0-3 唯一事实源——Dart 下载队列与
  /// Android 原生线程池都跟随此值）+ 磁盘缓存上限（P1-4 超限按最久未
  /// 访问淘汰 + 30 天未访问清理），同属图片管线设置，一卡分组
  Widget _imageCard() {
    final n = Pref.imageWorkers;
    final mb = Pref.diskCacheMaxMb;
    return Card(
      child: Column(
        children: [
          ListTile(
            dense: true,
            leading: const Icon(Icons.photo_library_outlined, size: 18),
            title: const Text('图片下载并发数', style: TextStyle(fontSize: 13)),
            // TV 步进器（− 值 + 整组一个焦点点）：行内 IconButton 与行
            // 垂直重叠 ↑↓ 遍历命不中；行整体可焦又挡死 → 横向（按钮在
            // 焦点 rect 内部非右侧，方向遍历永不命中，0931662 回归实锤
            // ——「整个区块获取焦点了，加减按钮没法获取」）。←→ 调值、
            // ↑↓ 放行遍历到上/下一行，触摸点图标照常调值
            trailing: _TvStepper(
              valueText: '$n',
              onDec: () {
                if (n <= 1) {
                  SmartDialog.showToast('最小并发 1');
                  return;
                }
                _setWorkers(n - 1);
              },
              onInc: () {
                if (n >= 16) {
                  SmartDialog.showToast('最大并发 16');
                  return;
                }
                _setWorkers(n + 1);
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '默认 16：同时从网络下载图片的最大数量，调高加快大列表出图。'
                '个别图床限流严格出现灰图（429）时调小；低端机卡顿/发热也可调低。',
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
            ),
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.disc_full_outlined, size: 18),
            title: const Text('图片缓存上限', style: TextStyle(fontSize: 13)),
            trailing: _TvStepper(
              valueText: mb >= 1024 ? '${mb / 1024}GB' : '${mb}MB',
              onDec: () {
                if (mb <= 128) {
                  SmartDialog.showToast('最小缓存 128MB');
                  return;
                }
                _setDiskCache(mb - 128);
              },
              onInc: () {
                if (mb >= 2048) {
                  SmartDialog.showToast('最大缓存 2GB');
                  return;
                }
                _setDiskCache(mb + 128);
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '默认 512MB：本地海报缓存超过上限自动清理最久未用的图，'
                '30 天未访问的图也会清理。立即释放空间用「我的-清理缓存」。',
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _setWorkers(int v) {
    // Pref.set* 返回 Future：不能进 setState 闭包（debug 断言
    // 「setState callback returned a Future」炸回调致 UI 不刷新）
    Pref.setImageWorkers(v);
    setState(() {});
    // 热切换原生下载池（仅 Android 生效）；Pref 不 import image_cache 防成环，
    // 通知点统一放这里（IMAGE-PY-PERF-DEV-PLAN.md T1 约束）
    T4ImageCache.syncNativeWorkers();
  }

  void _setDiskCache(int v) {
    Pref.setDiskCacheMaxMb(v);
    setState(() {});
    // 调小上限立即生效：后台跑一次清理（不阻塞设置页）
    T4ImageCache.pruneDisk();
  }

  /// 导出嗷呜二阶段 jar（诊断取证）：源文件在应用私有目录
  /// files/aowu/woshinidie.jar；成功 / 不存在 / 失败的提示都在
  /// JarExporter.export() 里 toast，这里只调一下
  Future<void> _exportSpiderJar() async {
    await JarExporter.export();
  }

  Future<void> _export(
    BuildContext context,
    String name,
    String content,
  ) async {
    final location = await FilePicker.saveFile(
      fileName: 'cmplayer_$name.json',
      type: FileType.custom,
      allowedExtensions: ['json'],
      bytes: utf8.encode(content),
    );
    if (location != null) {
      SmartDialog.showToast('已导出');
      Audit.log('data.export', target: name);
    }
  }

  Future<void> _import(
    BuildContext context,
    int Function(String) importer,
  ) async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    final file = res.singleOrNull;
    if (file == null) return;
    try {
      final content = await file.xFile.readAsString();
      final count = importer(content);
      SmartDialog.showToast('导入完成：$count 条');
      Audit.log('data.import', target: file.name, after: {'count': '$count'});
    } catch (e) {
      SmartDialog.showToast('导入失败：$e');
      Audit.log('data.import', target: file.name, ok: false);
    }
  }
}

/// TV 步进器（− 值 +，图片并发/缓存两行共用）：**整组一个焦点点**——
/// 行式 ListTile 的 trailing 按钮与所在行垂直重叠，↑↓ 遍历命不中；行
/// 整体可焦又挡死 → 横向（按钮在焦点 rect 内部而非右侧，方向遍历永不
/// 命中，0931662 回归实锤）。←→ 调值（边界 toast 由 onDec/onInc 负责），
/// ↑↓ 放行焦点遍历到上/下一行；触摸点 −/+ 图标照常调值。OK 无动作。
class _TvStepper extends StatelessWidget {
  const _TvStepper({
    required this.valueText,
    required this.onDec,
    required this.onInc,
  });

  final String valueText;
  final VoidCallback onDec;
  final VoidCallback onInc;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget iconBtn(IconData icon, VoidCallback onTap) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Icon(icon, size: 18, color: cs.onSurfaceVariant),
      ),
    );
    return DsFocusable(
      showBadge: false,
      focusScale: 1.0,
      onDirection: (dir) {
        switch (dir) {
          case TraversalDirection.left:
            onDec();
            return true;
          case TraversalDirection.right:
            onInc();
            return true;
          default:
            return false; // ↑↓ 放行焦点遍历到上/下一行
        }
      },
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          iconBtn(Icons.remove, onDec),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(valueText, style: const TextStyle(fontSize: 13)),
          ),
          iconBtn(Icons.add, onInc),
        ],
      ),
    );
  }
}
