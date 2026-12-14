/// Pro 默认目录（xu 2026-12-14）：手机存储根目录由 `cmplayer`
/// 改为 `cmplayer pro`，与普通版 CMplayer 分开、互不影响。
/// 旧目录里已有的源/文件不丢：各源仓扫描时旧目录一并扫
/// （同名时新目录优先），新导入/下载/备份一律落新目录。
abstract final class AppRoot {
  /// 新默认目录名
  static const name = 'cmplayer pro';

  /// 旧默认目录名（0.0.6 及以前与普通版共用）
  static const legacyName = 'cmplayer';

  /// 新目录路径 → 对应的旧目录路径（路径里没有新目录段时原样返回）
  static String legacyOf(String path) =>
      path.replaceFirst('/$name/', '/$legacyName/').replaceFirst(
            RegExp('/$name\$'),
            '/$legacyName',
          );

  /// 扫描目录清单：旧目录在前、新目录在后（同名后扫覆盖先扫，
  /// 即新目录优先）；无旧对应时只回新目录本身。
  static List<String> withLegacy(String dirPath) {
    final legacy = legacyOf(dirPath);
    return legacy == dirPath ? [dirPath] : [legacy, dirPath];
  }
}
