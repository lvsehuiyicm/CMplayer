import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 插件签名信任集一致性守卫（2026-10-22 外部 2.1.9 报告 §1「插件劫持」）。
///
/// 插件信任集在本体 `PluginTrust.kt` 的 `PINNED`（决定「是否允许加载插件」）。
///
/// Stage 5d 起 py 引擎内置进主程序（:py 进程，同 app）：py 插件的
/// `PySpiderService.kt`（含 `TRUSTED_CERTS` 双向校验与包名白名单）已随
/// `ext/plugin_python/` 整个删掉，不再参与本守卫；PyPluginBridge 的
/// 同进程绑定也不再走 PluginTrust（无跨包边界）。
///
/// （open 版 asset_pack 已降级为明文读取、不再参与加密盐同源校验，故不再
/// 纳入本条三方一致断言。）
///
/// 单边改动会让用户插件突然被判不可信（或反过来信任错人），而这类
/// 失败在 CI 里不可见、只在真机表现为「插件装了用不了」。这条守卫把它变成
/// 提交前的红灯。
void main() {
  // CMplayer Pro 只用一把独立 keystore（android/app/pro.p12）签全部包，release 与 debug 同指纹
  const releaseCert =
      '23823569973994a6a7ff3e82818db89be678416c4f29b69c76994b730cbfaa7d';
  const debugCert =
      '23823569973994a6a7ff3e82818db89be678416c4f29b69c76994b730cbfaa7d';

  /// 原样读取（标识符/类名断言用——小写化会丢掉驼峰）
  String readRaw(String rel) {
    final f = File(rel);
    expect(f.existsSync(), isTrue, reason: '缺少文件：$rel');
    return f.readAsStringSync();
  }

  /// 小写读取（证书指纹断言用）
  String read(String rel) => readRaw(rel).toLowerCase();

  test('本体 PluginTrust 的 PINNED 与声明的官方签名一致', () {
    final trust = read(
        'android/app/src/main/kotlin/com/dsplayer/ds_player/PluginTrust.kt');
    expect(trust.contains(releaseCert), isTrue,
        reason: 'PluginTrust 缺 release 证书（用户插件会被拒绝加载）');
    expect(trust.contains(debugCert), isTrue,
        reason: 'PluginTrust 缺 debug 证书（开发机与市场插件包是这个签名）');
  });

  test('所有插件加载路径都过 PluginTrust（防新增旁路）', () {
    // 加载/绑定类入口必须先在方法体内调 isTrusted。列表按「能执行外部代码
    // 或能决定外部 so 路径」的口径维护；新增同类入口时把文件加进来。
    // Stage 5d 起 PyPluginBridge 不再列入：py 引擎同进程绑定，无跨包边界。
    const guarded = {
      'android/app/src/main/kotlin/com/dsplayer/ds_player/kernel_bridge/FfmpegDecoderLoader.kt':
          'System.load',
      'android/app/src/main/kotlin/com/dsplayer/ds_player/kernel_bridge/KernelBridgeHost.kt':
          'PathClassLoader',
      'android/app/src/main/kotlin/com/dsplayer/ds_player/MainActivity.kt':
          'queryNativeLibDir',
    };
    for (final e in guarded.entries) {
      final src = File(e.key).readAsStringSync();
      expect(src.contains(e.value), isTrue,
          reason: '${e.key} 不再包含 ${e.value}——入口变了，守卫需同步评审');
      expect(src.contains('PluginTrust.isTrusted'), isTrue,
          reason: '${e.key} 缺少 PluginTrust.isTrusted 校验（外部可执行代码旁路）');
    }
  });

  // ---- 三方插件生态前提（2026-10-22 用户追问后补齐）----
  //
  // 硬只看官方证书会一刀切掉三方插件包（各自 keystore 签名）。实际模型是
  // 三级信任：官方证书 ∪ 用户装机时记录的证书（TOFU）∪ 用户手动「信任并
  // 启用」。以下三条锁住这套模型不被后续改动退化成「只认官方签名」。

  test('信任模型含 TOFU 记录（否则三方插件包全部不可用）', () {
    final trust = readRaw(
        'android/app/src/main/kotlin/com/dsplayer/ds_player/PluginTrust.kt');
    expect(trust.contains('recordedCerts'), isTrue,
        reason: '缺 TOFU 记录读取 → 三方签名插件装载后无法加载');
    expect(trust.contains('recordFromApk'), isTrue,
        reason: '缺装机时记录 → 经市场的三方插件每次都要手动信任');
    expect(trust.contains('recordInstalled'), isTrue,
        reason: '缺手动信任出口 → 文件管理器直装的三方插件无从恢复');
  });

  test('通用包探测（isPackageInstalled）不带签名门（IDM+ 等外部 App 也用）', () {
    final act = readRaw(
        'android/app/src/main/kotlin/com/dsplayer/ds_player/MainActivity.kt');
    final idx = act.indexOf('"isPackageInstalled"');
    expect(idx, greaterThanOrEqualTo(0));
    // 只取这一个 when 分支：到下一个 handler 键（行首缩进 20 空格的 "key" ->）为止
    final rest = act.substring(idx);
    final next = RegExp(r'\n\s{20}"[a-zA-Z]+" ->').firstMatch(rest);
    final block = next == null ? rest : rest.substring(0, next.start);
    // 剥掉注释行再断言：说明性注释里提到该标识符不算「加了门」
    final code = block
        .split('\n')
        .where((l) => !l.trimLeft().startsWith('//'))
        .join('\n');
    expect(code.contains('PluginTrust.isTrusted'), isFalse,
        reason: 'isPackageInstalled 是通用存在性探测，加签名门会误伤外部 App 探测');
  });

  // ---- 二进制插件（用户明确要求「必须保证可用」）----
  //
  // 二进制插件是 zip 导入 → 解压到 app 私有目录 plugins/<name>/bin/ →
  // 宿主 Process.start 起子进程。**全程不经过 APK 签名**（没有 APK 可验），
  // 因此本轮的插件劫持防护对它们零影响——这条守卫锁住「不要给这条链加签名门」，
  // 否则整个三方二进制插件生态立即失效。

  // Stage 5e 起 PluginCenter 已删，binary 包导入入口随之移除；本守卫只锁
  // BinaryPluginManager 本身不掺入 APK 签名判定（运行时落盘/启动链）。
  test('二进制插件安装链不带任何签名门（zip 导入 → 私有目录 → 子进程）', () {
    final bm = readRaw('lib/services/binary_plugin/binary_plugin_manager.dart');
    expect(bm.contains('PluginTrust'), isFalse,
        reason: 'bin 目录落盘/启动链不得掺入 APK 签名判定');
  });
}
