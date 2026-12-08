// 远程 JS 模块缓存有效期（AVBox FileUtils.setCache(604800) 同款：7 天）。
//
// 机制说明：QJS worker 的 _CacheModuleSource 下载 http(s) 模块后落盘到
// 每源 cacheDir（键 = URL sha1 + 净化尾段），此前没有过期——一旦下过就
// 永久用旧文件，网上库更新了也刷不到。本文件只给这个过期判定：mtime
// 超过 7 天按过期算，调用方过期重下；mtime 读不到也按过期算（宁可重下）。
import 'dart:io' show File;

/// 远程 JS 模块缓存有效期：7 天（604800 秒，AVBox 同款）。
const kRemoteModuleCacheTtl = Duration(days: 7);

/// 缓存文件是否过期：mtime 距现在超过 [kRemoteModuleCacheTtl]，或 mtime
/// 读不到（文件损坏/权限问题）都按过期算。
bool isRemoteModuleCacheExpired(File file, {DateTime? now}) {
  try {
    return (now ?? DateTime.now()).difference(file.lastModifiedSync()) >=
        kRemoteModuleCacheTtl;
  } catch (_) {
    return true;
  }
}
