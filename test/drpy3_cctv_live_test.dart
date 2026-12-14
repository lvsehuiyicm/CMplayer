// 央视频 d3 源 .ts 分片 wasm 解密实证（live；2026-10-10 PC 播放 502 排查）。
//
// 生产复现链：网关 do=drpy3 → Drpy3SpiderClient.proxyRaw → drpy3 worker
// （Drpy3Host，stackSize/memoryLimit 均 512MB）→ QuickjsEngine（dll）→
// d3 源 ctx.lib.wasm（CNTV emscripten 胶水）解密分片 → m3u8 清单正常、
// .ts 首片即 Drpy3Exception(wasm): out of memory。
//
// 本文件在主 isolate 直连同款引擎配置复刻该调用（不经 worker isolate——
// Drpy3Host 的 FFI 执行模型与 worker 内一致），定位 OOM 边界：
// - memoryLimit 实验值经 [limitMb] 环境变量注入（默认 512 对齐生产）。
// 不吃网络的清单处理不在本文件范围（网关已实测 200 正常）。
// print 为链路诊断输出，本文件豁免 avoid_print。
// ignore_for_file: avoid_print
@Tags(['live'])
library;

import 'dart:io';

import 'package:ds_player/services/drpy3/drpy3_host.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qjs_ultra/qjs_ultra.dart' show JsEngineConfig;

const bundlePath = r'assets\drpy3\drpy3-qjs.bundle.js';
final d3Dir =
    '${Platform.environment['APPDATA']}/com.dsplayer/sdcard/cmplayer pro/spider/dr3';
const d3Source = '央视频d3.js';
const key = 'cctv_d3_live';

/// 用户现场的分片（m3u8 清单 200 正常、首片 502 OOM 的那一片）
const segUrl = 'https://dh5wswx02.v.cntv.cn/asp/h5e/hls/2000/0303000a/3/'
    'default/12012ba6858f4a288ffa91d80a274834/0.ts';

String? _findQjsLib() {
  final candidates = [
    // 本机 qjs-win 插件 dll（已对账 qjs_ultra build-20261001-7ceba73 最新）
    '${Platform.environment['APPDATA']}/com.dsplayer/plugins/qjs-win/bin/quickjs_bridge.dll',
    r'build\windows\x64\runner\Release\quickjs_bridge.dll',
  ];
  for (final c in candidates) {
    if (File(c).existsSync()) return c;
  }
  return null;
}

void main() {
  final lib = _findQjsLib();
  final limitMb = int.tryParse(
          Platform.environment['limitMb'] ?? '') ??
      512; // 生产值（drpy3_host.dart createWith）

  if (lib == null || !File(bundlePath).existsSync()) {
    test('（跳过）缺 dll 或 bundle', () {}, skip: '环境不齐');
    return;
  }

  late Drpy3Host host;
  setUpAll(() async {
    host = await Drpy3Host.create(
      bundleSource: File(bundlePath).readAsStringSync(),
      libPath: lib,
      handlers: _D3Handlers(),
      // 与生产 createWith 同款配置（stackSize/memoryLimit 512MB）；
      // limitMb 环境变量可注入其它值做内存边界实验
      engineConfig: JsEngineConfig(
        stackSize: 512 * 1024 * 1024,
        memoryLimit: limitMb * 1024 * 1024,
      ),
    );
    // loadSource 失败即抛（worker 同款语义：不检查回包，异常即失败）
    await host.loadSource(File('$d3Dir/$d3Source').readAsStringSync(), key,
        path: '$d3Dir/$d3Source');
    print('d3 源装载 OK（wasm 胶水经 loadAsset 就绪）');
  });
  tearDownAll(() async {
    await host.close();
  });

  test('proxy .ts 分片 wasm 解密（limit=${limitMb}MB）', () async {
    final params = {
      'do': 'drpy3',
      'siteKey': key,
      'url': segUrl,
    };
    final sw = Stopwatch()..start();
    try {
      final r = await host.callSourceDynamic(key, 'proxy', [params])
          .timeout(const Duration(minutes: 2));
      expect(r, isA<List>(), reason: 'proxy 应返回五元组');
      final tuple = r as List;
      print('解密 OK ${sw.elapsedMilliseconds}ms: status=${tuple[0]} '
          'mime=${tuple[1]} bodyLen=${tuple[2] is String ? (tuple[2] as String).length : tuple[2]}');
      expect(tuple[0], 200);
    } on Drpy3Exception catch (e) {
      print('Drpy3Exception: stage=${e.stage} error=${e.error} '
          'hint=${e.hint} (${sw.elapsedMilliseconds}ms)');
      rethrow;
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}

/// d3 源的资产读取（_lib.cctv.worker.new.js wasm 胶水）：生产链 _WorkerHandlers
/// 按 _sourceDirs[key] 解析相对路径——同款实现（目录基准 = spider/dr3/）
class _D3Handlers extends Drpy3IoHandlers {
  @override
  Future<Object?> loadAsset(String path) async {
    final rel = path.replaceFirst(RegExp(r'^\./'), '');
    final f = File('$d3Dir/$rel');
    if (f.existsSync()) return f.readAsStringSync();
    return null;
  }
}
