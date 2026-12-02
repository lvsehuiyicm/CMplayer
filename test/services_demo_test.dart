import 'dart:io';

import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/service_model.dart';
import 'package:flutter_test/flutter_test.dart';

/// 服务 demo 离线单测（docs/plugin/SERVICE-DEMO-DESIGN.md §四 任务 1 验收）：'
/// 探针资产内容断言（--port 解析 / PHP_BIN / NODE_BIN 降级分支）+ demo 配置
/// 构造（可执行/参数/端口机制/env 注入口径）。全部纯逻辑/本地文件读，无设备依赖。
///
/// PC-PLUGIN-DESIGN §4.6-1 起配置表按平台键分叉——测试宿主（Windows/Android）
/// 各自断言本平台口径；Android 口径以平台条件双写，宿主即 Android 时同样生效。
void main() {
  final isWin = BinaryPluginInfo.platformKey() == 'win32';
  group('探针资产内容（§2.1/§2.2）', () {
    test('node_probe.js：--port 解析 + PHP_PATH 降级 + 单一事实源注释', () {
      final src = File('third_party/toolkit_src/services_demo/node_probe.js').readAsStringSync();
      expect(src.contains('process.argv.indexOf'), isTrue, reason: '缺 --port 解析');
      expect(src.contains('--port'), isTrue);
      expect(src.contains('PHP_PATH'), isTrue,
          reason: '批次 #11：应读 PHP_PATH（drpy-node phpEnv.js 唯一识别变量）');
      expect(src.contains('if (!bin) return cb(null)'), isTrue,
          reason: 'PHP_PATH 未注入应回退 null（探针页降级）');
      expect(src.contains("listen(port, '127.0.0.1'"), isTrue,
          reason: '应只监听本机回环');
    });

    test('php_probe.php：NODE_BIN 降级 + 内置 server 形态', () {
      final src = File('third_party/toolkit_src/services_demo/php_probe.php').readAsStringSync();
      expect(src.contains('NODE_BIN'), isTrue, reason: '缺 NODE_BIN 降级分支');
      expect(src.contains('getenv'), isTrue);
      expect(src.contains('PHP_VERSION'), isTrue);
    });
  });

  group('ServiceDemo.buildConfig（§2.1/§2.2 配置表；§4.6-1 平台分叉）', () {
    test('node demo：portField 单一事实源 + php env 注入', () {
      final c = ServiceDemo.buildConfig(
        rt: 'node',
        port: 1000,
        nodeBinRel: isWin ? 'node.exe' : 'node24-arm64',
        otherInstalled: true,
      );
      expect(c.name, 'node-demo');
      expect(c.executable,
          '__plugin:${isWin ? 'nodejs-win' : 'nodejs'}__/bin/${isWin ? 'node.exe' : 'node24-arm64'}');
      expect(c.params,
          '__sdcard__cmplayer/server/node/demo/index.js --port 1000');
      expect(c.workDir, '__sdcard__cmplayer/server/node/demo');
      expect(c.portField, '--port');
      expect(c.healthType, 'tcp');
      expect(c.healthPort, isNull, reason: '端口应从 portField 解析');
      expect(c.resolvePort(), 1000);
      expect(c.env['PHP_PATH'], '__plugin:${isWin ? 'php-win' : 'php'}__/bin/${isWin ? 'php.exe' : 'php'}',
          reason: '批次 #11：变量名统一 PHP_PATH（bin/ 统一布局；§4.6 win32 = php.exe）');
      if (isWin) {
        expect(c.env.containsKey('LD_LIBRARY_PATH'), isFalse,
            reason: '§4.6-1：LD_LIBRARY_PATH 是 ELF 动态库约定，win32 PE 不注入');
      } else {
        expect(c.env['LD_LIBRARY_PATH'], '__plugin:php__/libs');
      }
      expect(c.env.containsKey('PATH'), isFalse,
          reason: 'merge 是 key 级覆盖，不得注入 PATH 顶掉系统环境');
      expect(c.autoStart, isFalse);
      expect(c.keepAlive, isFalse);
    });

    test('node demo：php 未装时 env 为空（探针页降级）', () {
      final c = ServiceDemo.buildConfig(
        rt: 'node',
        port: 1000,
        nodeBinRel: isWin ? 'node.exe' : 'node24-arm64',
        otherInstalled: false,
      );
      expect(c.env, isEmpty);
    });

    test('php demo：-S 内嵌端口 healthPort 手填 + NODE_BIN 对称注入', () {
      final c = ServiceDemo.buildConfig(
        rt: 'php',
        port: 1001,
        nodeBinRel: isWin ? 'node.exe' : 'node24-arm64',
        otherInstalled: true,
      );
      expect(c.name, 'php-demo');
      expect(c.executable, '__plugin:${isWin ? 'php-win' : 'php'}__/bin/${isWin ? 'php.exe' : 'php'}',
          reason: '批次 #6：bin/ 统一布局（§4.6 win32 = php.exe）');
      expect(c.params,
          '-S 0.0.0.0:1001 -t __sdcard__cmplayer/server/php/demo');
      expect(c.healthType, 'http');
      expect(c.healthPort, 1001);
      expect(c.resolvePort(), 1001);
      expect(c.env['NODE_BIN'], '__plugin:${isWin ? 'nodejs-win' : 'nodejs'}__/bin/${isWin ? 'node.exe' : 'node24-arm64'}');
      if (isWin) {
        expect(c.env.containsKey('LD_LIBRARY_PATH'), isFalse);
      } else {
        expect(c.env['LD_LIBRARY_PATH'], '__plugin:php__/libs',
            reason: 'php8 动态库保留约定（php7 静态布局下目录不存在无害）');
      }
    });

    test('php demo：node 未装时 env 仅平台约定项', () {
      final c = ServiceDemo.buildConfig(
        rt: 'php',
        port: 1001,
        nodeBinRel: isWin ? 'node.exe' : 'node24-arm64',
        otherInstalled: false,
      );
      expect(c.env.keys, isWin ? isEmpty : ['LD_LIBRARY_PATH']);
    });

    test('pyT4Preset：win32 = python.exe 直跑无 loader 段；Android = musl loader '
        '中转（§4.6-1/§4.4）', () {
      final c = ServiceDemo.pyT4Preset(port: 5758);
      expect(c.name, 'PyT4-demo');
      if (isWin) {
        expect(c.executable, '__plugin:python-win__/bin/python.exe');
        expect(c.params,
            '__plugin:python-win__/examples/t4_demo.py --port 5758');
        expect(c.env, isEmpty,
            reason: 'win32 env 精简：无 PYTHONHOME/LD_LIBRARY_PATH');
      } else {
        expect(c.executable, '__plugin:python__/bin/ld-musl-aarch64.so.1');
        expect(
            c.params.startsWith('__plugin:python__/bin/python3.12 '), isTrue,
            reason: 'loader 第一个参数必须是 ELF（2026-10-04 真机实锤）');
        expect(c.env['PYTHONHOME'], '__plugin:python__');
        expect(c.env['LD_LIBRARY_PATH'], '__plugin:python__/lib');
      }
      expect(c.healthPort, 5758);
    });
  });

  group('重名序号（§3.1 创建）', () {
    test('dedupeNumberedName：node-demo → node-demo-2', () {
      expect(dedupeNumberedName('node-demo', {}), 'node-demo');
      expect(dedupeNumberedName('node-demo', {'node-demo'}), 'node-demo-2');
      expect(dedupeNumberedName('node-demo', {'node-demo', 'node-demo-2'}),
          'node-demo-3');
    });
  });
}
