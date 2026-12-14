import 'dart:async' show unawaited;
import 'dart:convert' show jsonEncode;
import 'dart:io' show Directory, File, FileSystemEntity, Platform;

import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint, defaultTargetPlatform,
    TargetPlatform;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;

/// 雷达预设位置（升级篇 §9.3 首版，真机校准后回填）：MediaStore 主引擎下
/// 预设主要供来源分组命名与浅扫兜底。默认全开、可单关（Pref.musicRadarPresets）。
class RadarPreset {
  final String dir;

  /// 来源分组显示名（分组名 = 命中预设表则用显示名，否则用目录名）
  final String label;
  const RadarPreset(this.dir, this.label);
}

const kRadarPresets = <RadarPreset>[
  RadarPreset('/storage/emulated/0/Music', '系统音乐'),
  RadarPreset('/storage/emulated/0/Download', '下载'),
  RadarPreset('/storage/emulated/0/netease/cloudmusic/Music', '网易云音乐'),
  RadarPreset('/storage/emulated/0/qqmusic/song', 'QQ音乐'),
  RadarPreset('/storage/emulated/0/kgmusic/download', '酷狗音乐'),
  RadarPreset('/storage/emulated/0/kuwo/download', '酷我音乐'),
];

/// 桌面浅扫预设（升级篇 §9.2C：桌面无 MediaStore，最小实现）
const kRadarDesktopPresets = <RadarPreset>[
  RadarPreset('~/Music', '系统音乐'),
  RadarPreset('~/Downloads', '下载'),
];

/// 加密音频后缀判定（升级篇 §9.4 纯函数）：.mflac/.mgg/.qmc*/.kgma/.ncm
/// 等密钥体系是独立工程，雷达只计数展示，不收录不可播。
bool isEncryptedAudioExt(String path) {
  final ext = p.extension(path).toLowerCase();
  if (const {'.mflac', '.mgg', '.kgma', '.ncm', '.mogg'}.contains(ext)) {
    return true;
  }
  // .qmc0/.qmc3/.qmc2/.qmcflac 等 qmc 数字系列
  return RegExp(r'^\.qmc\w*$').hasMatch(ext);
}

/// 雷达收录二次保险（升级篇 §9.4 纯函数）：白名单命中 + 大小 ≥300KB 恒检；
/// 时长 ≥30s 仅在 [durationMs] 已知时检查——MediaStore 路径传元数据，
/// 浅扫路径不传（漏登记文件无元数据，强加时长门槛会把浅扫兜底废掉）
bool radarAccepts({String? path, int? durationMs, int sizeBytes = 0}) {
  if (path != null) {
    final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
    if (!kMusicAudioExt.contains(ext)) return false;
  }
  if (durationMs != null && durationMs < 30000) return false;
  return sizeBytes >= 307200;
}

/// 来源分组命名（升级篇 §9.3 纯函数）：命中预设表用显示名，否则用目录名
String radarGroupLabel(String dirPath) {
  for (final preset in kRadarPresets) {
    if (p.equals(preset.dir, dirPath) ||
        p.isWithin(preset.dir, dirPath)) {
      return preset.label;
    }
  }
  return p.basename(
      dirPath.endsWith('/') || dirPath.endsWith('\\')
          ? dirPath.substring(0, dirPath.length - 1)
          : dirPath);
}

/// MediaStore 元数据清洗（纯函数）：null/空/未知艺术家哨兵（`<unknown>`，
/// 真机实锤直接入库会污染歌手列）→ null，调用侧落文件名解析兜底
String? radarCleanMeta(String? s) {
  if (s == null) return null;
  final t = s.trim();
  if (t.isEmpty || t == '<unknown>' || t == '未知艺术家') return null;
  return t;
}

/// 扫描结果分组（结果态勾选 UI 的数据源）
class RadarGroup {
  final String label;
  final String dir;
  final RxList<MusicTrack> items;
  RadarGroup({required this.label, required this.dir, required items})
      : items = RxList<MusicTrack>.of(items);
}

/// 音乐雷达（升级篇 §九）：MediaStore 快路径为主 + 预设/自定义目录浅扫兜底
/// （深度 ≤2），把散落全盘常用位置的本地音频发现并登记进本地分区。
/// 三原则：只登记不搬运；扫描零写入；失败静默降级。结果只经勾选确认导入
/// （不做自动导入），会话态不持久化。
class MusicRadarService extends GetxService {
  static MusicRadarService get to => Get.find();

  static const MethodChannel _channel =
      MethodChannel('com.dsplayer/kernel_plugin');

  final scanning = false.obs;

  /// 扫描态实时计数（原型屏5）
  final storeCount = 0.obs; // MediaStore 已索引
  final foundCount = 0.obs; // 新发现
  final encryptedCount = 0.obs; // 加密格式只计数

  /// 结果态分组（空 = 无结果/未扫描）
  final groups = RxList<RadarGroup>();

  /// 勾选排除集合（默认全选新发现，用户可反选；key = track.id）
  final excluded = RxSet<String>();

  bool get isAndroid =>
      defaultTargetPlatform == TargetPlatform.android;

  /// 可勾选导入总数
  int get selectableCount {
    var n = 0;
    for (final g in groups) {
      for (final t in g.items) {
        if (!excluded.contains(t.id)) n++;
      }
    }
    return n;
  }

  /// 位置配置修订号（位置管理面板的响应式驱动：Pref 非 Rx，变更后 bump）
  final locationRev = 0.obs;

  /// 自定义扫描目录（Pref.radarCustomDirs，JSON 字符串列表）
  List<String> get customDirs {
    final raw = Pref.radarCustomDirs;
    if (raw.isEmpty) return const [];
    final json = JsonUtils.parseStrict(raw);
    if (json is List) {
      return json.whereType<String>().toList();
    }
    return const [];
  }

  void addCustomDir(String dir) {
    final list = List.of(customDirs);
    if (!list.contains(dir)) list.add(dir);
    Pref.radarCustomDirs = jsonEncode(list);
    locationRev.value++;
  }

  void removeCustomDir(String dir) {
    final list = List.of(customDirs)..remove(dir);
    Pref.radarCustomDirs = jsonEncode(list);
    locationRev.value++;
  }

  /// 预设开关（缺项默认开）
  bool presetEnabled(String dir) =>
      Pref.musicRadarPresets[dir] ?? true;

  void setPresetEnabled(String dir, bool v) {
    final map = Map.of(Pref.musicRadarPresets);
    map[dir] = v;
    Pref.musicRadarPresets = map;
    locationRev.value++;
  }

  /// 启用的目录浅扫清单：Android = 开着的预设 + 自定义；桌面 = 桌面预设 + 自定义
  List<String> _activeWalkDirs() {
    final dirs = <String>[];
    if (isAndroid) {
      for (final preset in kRadarPresets) {
        if (presetEnabled(preset.dir)) dirs.add(preset.dir);
      }
    } else {
      final home = Platform.environment['USERPROFILE']
          ?? Platform.environment['HOME'] ?? '';
      for (final preset in kRadarDesktopPresets) {
        if (preset.dir.startsWith('~/') && home.isNotEmpty) {
          dirs.add(p.join(home, preset.dir.substring(2)));
        }
      }
    }
    dirs.addAll(customDirs);
    return dirs;
  }

  /// 扫描（升级篇 §9.2）：MediaStore 快路径（Android）→ 浅扫兜底（深度≤2）
  /// → 按路径 md5 与已有库去重 → 加密只计数 → 分组。完成后 UI 切结果态。
  Future<void> scan() async {
    if (scanning.value) return;
    scanning.value = true;
    try {
      final err = await StoragePermission.ensureCompatible();
      if (err != null) {
        SmartDialog.showToast(err);
        return;
      }
      final found = <String, MusicTrack>{}; // 路径 url → 轨道
      final encryptedPaths = <String>{};

      // A. MediaStore 快路径（Android 主引擎，毫秒级）
      if (isAndroid) {
        try {
          final res = await _channel
              .invokeMethod<List<Object?>>('queryMediaAudio');
          for (final row in res ?? const []) {
            if (row is! Map) continue;
            final path = row['path']?.toString() ?? '';
            if (path.isEmpty) continue;
            storeCount.value++;
            if (isEncryptedAudioExt(path)) {
              encryptedPaths.add(path);
              continue;
            }
            final durationMs = (row['durationMs'] as num?)?.toInt() ?? 0;
            final sizeBytes = (row['sizeBytes'] as num?)?.toInt() ?? 0;
            if (!radarAccepts(path: path,
                durationMs: durationMs, sizeBytes: sizeBytes)) {
              continue;
            }
            final dir = p.dirname(path);
            final (title, fallbackArtist) = parseLocalMusicName(
                p.basename(path));
            found[Uri.file(path).toString()] = MusicTrack(
              id: musicTrackId(Uri.file(path).toString()),
              url: Uri.file(path).toString(),
              title: _clean(row['title']?.toString()) ?? title,
              artist: _clean(row['artist']?.toString()) ?? fallbackArtist,
              audioExt: p.extension(path).replaceFirst('.', '').toLowerCase(),
              durationMs: durationMs,
              siteName: radarGroupLabel(dir),
            );
          }
        } catch (e) {
          debugPrint('[DSDEBUG] music_radar mediastore fail: $e');
        }
      }

      // B. 浅扫兜底（深度 ≤2）：补 MediaStore 漏登记（adb push 未触发媒体
      // 扫描、.nomedia 目录等）
      for (final dirPath in _activeWalkDirs()) {
        _walkShallow(Directory(dirPath), encryptedPaths, found);
      }

      // 去重：已在本地库的不进结果页（升级篇 §9.4）
      final local = LocalMusicService.to;
      final fresh = <MusicTrack>[];
      for (final t in found.values) {
        if (!local.has(t.id)) fresh.add(t);
      }
      encryptedCount.value = encryptedPaths.length;
      foundCount.value = fresh.length;

      // 分组（保持预设表序，自定义/其它目录按字母序殿后）
      final byDir = <String, List<MusicTrack>>{};
      for (final t in fresh) {
        byDir.putIfAbsent(t.siteName ?? '其它', () => []).add(t);
      }
      final result = <RadarGroup>[];
      final presetOrder = [
        for (final preset in kRadarPresets) preset.label,
        ...customDirs.map(radarGroupLabel),
      ];
      final seen = <String>{};
      for (final label in presetOrder) {
        final items = byDir.remove(label);
        if (items == null || items.isEmpty) continue;
        seen.add(label);
        result.add(RadarGroup(label: label, dir: label, items: items));
      }
      for (final label in byDir.keys.toList()..sort()) {
        result.add(RadarGroup(label: label, dir: label, items: byDir[label]!));
      }
      excluded.clear();
      groups.assignAll(result);
      debugPrint('[DSDEBUG] music_radar: store=${storeCount.value} '
          'found=${foundCount.value} encrypted=${encryptedCount.value} '
          'groups=${result.length}');
    } catch (e) {
      debugPrint('[DSDEBUG] music_radar error: $e');
      SmartDialog.showToast('雷达扫描失败：$e');
    } finally {
      scanning.value = false;
    }
  }

  /// 浅扫一层目录（深度 ≤2 拆两层调 [consider]）：补 MediaStore 漏登记
  /// （adb push 未触发媒体扫描、.nomedia 目录等）
  void _walkShallow(
      Directory dir, Set<String> encrypted, Map<String, MusicTrack> found) {
    if (!dir.existsSync()) return;
    List<FileSystemEntity> entries;
    try {
      entries = dir.listSync();
    } catch (_) {
      return; // 权限缺失目录静默跳过（§9.1 三原则）
    }
    for (final e in entries) {
      if (e is File) {
        _consider(e, encrypted, found);
      } else if (e is Directory) {
        List<FileSystemEntity> sub;
        try {
          sub = e.listSync();
        } catch (_) {
          continue;
        }
        for (final f in sub) {
          if (f is File) _consider(f, encrypted, found);
        }
      }
    }
  }

  void _consider(
      File f, Set<String> encrypted, Map<String, MusicTrack> found) {
    final path = f.path;
    if (isEncryptedAudioExt(path)) {
      encrypted.add(path);
      return;
    }
    int size = 0;
    try {
      size = f.lengthSync();
    } catch (_) {}
    if (!radarAccepts(path: path, sizeBytes: size)) return;
    final url = Uri.file(path).toString();
    if (found.containsKey(url)) return;
    final (title, artist) = parseLocalMusicName(p.basename(path));
    found[url] = MusicTrack(
      id: musicTrackId(url),
      url: url,
      title: title,
      artist: artist,
      audioExt: p.extension(path).replaceFirst('.', '').toLowerCase(),
      siteName: radarGroupLabel(p.dirname(path)),
    );
  }

  /// MediaStore 元数据清洗（见 [radarCleanMeta]）
  String? _clean(String? s) => radarCleanMeta(s);

  /// 切换单条勾选（结果态行内）
  void toggle(String trackId) {
    if (excluded.contains(trackId)) {
      excluded.remove(trackId);
    } else {
      excluded.add(trackId);
    }
  }

  void toggleGroup(RadarGroup g, bool select) {
    for (final t in g.items) {
      if (select) {
        excluded.remove(t.id);
      } else {
        excluded.add(t.id);
      }
    }
  }

  /// 导入勾选项（升级篇 §9.5）：写入 musicLocal 盒（siteName=来源显示名、
  /// durationMs=MediaStore 回填、artist=元数据/文件名解析）。返回导入条数。
  Future<int> importSelected() async {
    final list = <MusicTrack>[];
    for (final g in groups) {
      for (final t in g.items) {
        if (!excluded.contains(t.id)) list.add(t);
      }
    }
    if (list.isEmpty) return 0;
    final n = await LocalMusicService.to.putAll(list);
    excluded.clear();
    groups.clear();
    unawaited(LocalMusicService.to.scan()); // 补同目录 .lrc（有则随轨）
    SmartDialog.showToast('$n 首已入本地分区');
    return n;
  }
}
