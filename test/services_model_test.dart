import 'dart:convert' show jsonEncode;

import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart';
import 'package:ds_player/services/binary_plugin/service_model.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:flutter_test/flutter_test.dart';

/// 用户服务模型离线单测（docs/plugin/SERVICES-DESIGN.md §八 任务 1/2 验收）：
/// 占位符四件套展开、重名检测、params 拆分、端口解析、启动计划、JSON 往返、
/// 导入信封校验与导入选择决策。全部纯逻辑，无设备依赖。
void main() {
  const roots = PlaceholderRoots(
    // sdcard 带尾分隔符：__sdcard__cmplayer/... 直接粘连展开（§3.2 示例口径）
    sdcard: '/storage/emulated/0/',
    filesDir: '/data/user/0/com.dsplayer.ds_player.debug/files',
    pluginsRoot: '/data/user/0/com.dsplayer.ds_player.debug/files/plugins',
    pkg: 'com.dsplayer.ds_player.debug',
  );

  group('占位符四件套展开（§3.2）', () {
    test('__sdcard__ 前缀替换', () {
      expect(
        expandPlaceholders('__sdcard__cmplayer/server/node/drpy-node', roots),
        '/storage/emulated/0/cmplayer pro/server/node/drpy-node',
      );
    });

    test('__filesDir__ 前缀替换', () {
      expect(
        expandPlaceholders('__filesDir__/services/a.pid', roots),
        '/data/user/0/com.dsplayer.ds_player.debug/files/services/a.pid',
      );
    });

    test('__plugin:<id>__ 按插件目录展开（嵌套路径保留）', () {
      expect(
        expandPlaceholders('__plugin:php__/php/php', roots),
        '/data/user/0/com.dsplayer.ds_player.debug/files/plugins/php/php/php',
      );
      expect(
        expandPlaceholders('__plugin:php__/libs', roots),
        '/data/user/0/com.dsplayer.ds_player.debug/files/plugins/php/libs',
      );
    });

    test('__pkg__ 展开为当前包名（debug/release 各自展开）', () {
      expect(
        expandPlaceholders('__pkg__', roots),
        'com.dsplayer.ds_player.debug',
      );
    });

    test('非前缀占位符原样保留（前缀替换语义，不做通用模板渲染）', () {
      const raw = '/data/local/tmp/__sdcard__.txt';
      expect(expandPlaceholders(raw, roots), raw);
      expect(expandPlaceholders('', roots), '');
    });

    test('pluginRefsIn 提取全部引用 id', () {
      expect(
        pluginRefsIn('__plugin:nodejs__/node __plugin:php__/php'),
        ['nodejs', 'php'],
      );
      expect(pluginRefsIn('__sdcard__/x'), isEmpty);
    });
  });

  group('ServiceConfig（§3.1）', () {
    const config = ServiceConfig(
      id: 'svc-1',
      name: 'drpy-node',
      executable: '__plugin:nodejs__/node24-arm64',
      params: '  --port   5757 index.js  ',
      workDir: '__sdcard__cmplayer/server/node/drpy-node',
      env: {'HOME': '__sdcard__cmplayer/server/node/drpy-node'},
      pidFile: '__filesDir__/services/drpy-node.pid',
      autoStart: true,
      keepAlive: true,
      healthType: 'tcp',
      healthPort: 5757,
    );

    test('JSON 往返等价', () {
      final back = ServiceConfig.fromJson(config.toJson());
      expect(back, isNotNull);
      expect(back!.toJson(), config.toJson());
    });

    test('withNewIdentity 换 id 可改名（导入冲突/复制用）', () {
      final copy = config.withNewIdentity(newName: 'drpy-node-副本');
      expect(copy.id, isNot(config.id));
      expect(copy.name, 'drpy-node-副本');
      expect(copy.executable, config.executable);
    });

    test('resolvePort：healthPort 优先，portField 解析兜底', () {
      expect(config.resolvePort(), 5757);
      const noPort = ServiceConfig(id: 'x', name: 'x', executable: 'e',
          params: '--port 8080 --x', portField: '--port');
      expect(noPort.resolvePort(), 8080);
      const bad = ServiceConfig(id: 'x', name: 'x', executable: 'e',
          params: '--port abc', portField: '--port');
      expect(bad.resolvePort(), isNull);
    });

    test('fromJson：name/executable 缺失为坏条目返回 null；healthType 非法收敛 null',
        () {
      expect(ServiceConfig.fromJson({'name': 'a'}), isNull);
      expect(ServiceConfig.fromJson({'executable': 'e'}), isNull);
      final c = ServiceConfig.fromJson({'name': 'a', 'executable': 'e',
          'healthType': 'weird'});
      expect(c!.healthType, isNull);
    });
  });

  group('ServiceLaunchPlan.build（§3.3 编排纯函数部分）', () {
    test('占位符全字段展开 + params 空白切分 + env 值展开', () {
      const c = ServiceConfig(
        id: 'x',
        name: 'x',
        executable: '  __plugin:nodejs__/node  ',
        params: '--a=1   --b 2  __sdcard__app/index.js',
        workDir: '__sdcard__app',
        env: {'HOME': '__sdcard__app'},
        pidFile: '__filesDir__/services/x.pid',
        healthPort: 5757,
      );
      final p = ServiceLaunchPlan.build(c, roots,
          installedPlugins: const {'nodejs'});
      expect(
        p.exec,
        '/data/user/0/com.dsplayer.ds_player.debug/files/plugins/nodejs/node',
      );
      expect(p.args,
          ['--a=1', '--b', '2', '/storage/emulated/0/app/index.js']);
      expect(p.workDir, '/storage/emulated/0/app');
      expect(p.env['HOME'], '/storage/emulated/0/app');
      expect(
        p.pidFile,
        '/data/user/0/com.dsplayer.ds_player.debug/files/services/x.pid',
      );
      expect(p.port, 5757);
    });

    test('依赖插件未安装报「依赖插件 x 未安装」', () {
      const c = ServiceConfig(
          id: 'x', name: 'x', executable: '__plugin:php__/php/php');
      expect(
        () => ServiceLaunchPlan.build(c, roots, installedPlugins: const {}),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('依赖插件 php 未安装'))),
      );
    });

    test('env 引用未安装插件不阻断（可选运行时指针，软降级语义）', () {
      // drpys 的 PHP_PATH/PYTHON_PATH 指向可选运行时：插件未装时服务必须
      // 照常启动，展开出的不存在路径由服务内部软检测降级（drpy-node
      // phpEnv.js / isPythonAvailable 检测不到只是对应类型源不可用）
      const c = ServiceConfig(
          id: 'x',
          name: 'x',
          executable: '/bin/sh',
          env: {
            'PHP_PATH': '__plugin:php__/bin/php',
            'PYTHON_PATH': '__plugin:python__/bin/py.sh',
          });
      final p = ServiceLaunchPlan.build(c, roots, installedPlugins: const {});
      expect(p.env['PHP_PATH'],
          contains('/plugins/php/bin/php')); // 照常展开（路径不存在无妨）
      expect(p.env['PYTHON_PATH'], contains('/plugins/python/bin/py.sh'));
    });

    test('可执行为空报错；pidFile 留空 = null（不记录）', () {
      const c = ServiceConfig(id: 'x', name: 'x', executable: '  ');
      expect(() => ServiceLaunchPlan.build(c, roots, installedPlugins: const {}),
          throwsFormatException);
      const c2 = ServiceConfig(id: 'x', name: 'x', executable: 'e', pidFile: ' ');
      expect(ServiceLaunchPlan.build(c2, roots, installedPlugins: const {}).pidFile,
          isNull);
    });

    test('无 workDir 时为空串（start 时回退 exec 所在目录）', () {
      const c = ServiceConfig(id: 'x', name: 'x', executable: 'e');
      expect(ServiceLaunchPlan.build(c, roots, installedPlugins: const {}).workDir,
          '');
    });
  });

  group('重名检测 / 复制改名（§六）', () {
    test('dedupeCopyName：-副本，撞名追加序号', () {
      expect(dedupeCopyName('a', {'b'}), 'a-副本');
      expect(dedupeCopyName('a', {'a', 'a-副本'}), 'a-副本2');
      expect(dedupeCopyName('a', {'a', 'a-副本', 'a-副本2'}), 'a-副本3');
    });
  });

  group('导入 / 导出（§六）', () {
    test('信封往返：整库与单条同格式，导出→导入等价', () {
      const list = [
        ServiceConfig(id: '1', name: 'a', executable: 'ea'),
        ServiceConfig(id: '2', name: 'b', executable: 'eb'),
      ];
      final envelope = servicesExportEnvelope(list);
      expect(envelope['format'], servicesFormatId);
      expect(envelope['version'], servicesFormatVersion);
      final parsed = parseServicesImport(jsonEncode(envelope));
      expect(parsed, isNotNull);
      expect(parsed!.map((c) => c.toJson()), list.map((c) => c.toJson()));
    });

    test('合法导入文件解析（标准 JSON）', () {
      const raw = '{"format":"dsplayer-services","version":1,'
          '"exportedAt":"2026-09-16T05:57:00","services":['
          '{"id":"1","name":"drpy-node","executable":"__plugin:nodejs__/n",'
          '"autoStart":true,"keepAlive":true,"healthType":"tcp","healthPort":5757},'
          '{"name":"php-sites2","executable":"__plugin:php__/php/php"}]}';
      final list = parseServicesImport(raw);
      expect(list, isNotNull);
      expect(list!.length, 2);
      expect(list[0].id, '1');
      expect(list[0].autoStart, isTrue);
      expect(list[1].id, isNotEmpty); // 缺 id 自动补
      expect(list[1].healthType, isNull);
    });

    test('坏文件不入库：format 错 / version 错 / services 非数组 / 条目缺字段', () {
      expect(parseServicesImport('{"format":"other","version":1,"services":[]}'),
          isNull);
      expect(
          parseServicesImport(
              '{"format":"dsplayer-services","version":2,"services":[]}'),
          isNull);
      expect(
          parseServicesImport(
              '{"format":"dsplayer-services","version":1,"services":{}}'),
          isNull);
      expect(
          parseServicesImport(
              '{"format":"dsplayer-services","version":1,"services":[{"name":"a"}]}'),
          isNull);
      expect(parseServicesImport('not json'), isNull);
      expect(parseServicesImport(''), isNull);
    });

    test('导入选择决策：复选 + 重名跳过/覆盖（默认跳过）', () {
      const imported = [
        ServiceConfig(id: '1', name: 'a', executable: 'e'),
        ServiceConfig(id: '2', name: 'b', executable: 'e'),
      ];
      // 全选 + 无重名 → 全部新增
      var r = resolveImportSelection(
        imported: imported,
        existingNames: {},
        checked: {'a', 'b'},
        overwrite: {},
      );
      expect(r.toAdd.length, 2);
      expect(r.toOverwrite, isEmpty);
      // b 已存在，默认跳过
      r = resolveImportSelection(
        imported: imported,
        existingNames: {'b'},
        checked: {'a', 'b'},
        overwrite: {},
      );
      expect(r.toAdd.map((c) => c.name), ['a']);
      expect(r.toOverwrite, isEmpty);
      // b 选覆盖 → 进覆盖组
      r = resolveImportSelection(
        imported: imported,
        existingNames: {'b'},
        checked: {'a', 'b'},
        overwrite: {'b'},
      );
      expect(r.toAdd.map((c) => c.name), ['a']);
      expect(r.toOverwrite.map((c) => c.name), ['b']);
      // 取消勾选 b → 既不加也不覆盖
      r = resolveImportSelection(
        imported: imported,
        existingNames: {'b'},
        checked: {'a'},
        overwrite: {'b'},
      );
      expect(r.toAdd.map((c) => c.name), ['a']);
      expect(r.toOverwrite, isEmpty);
    });
  });

  group('状态机文案与端口（§八 任务 2 纯函数面）', () {
    test('binaryStatusText 覆盖五态', () {
      for (final s in BinaryPluginStatus.values) {
        expect(binaryStatusText(s), isNotEmpty);
      }
      expect(binaryStatusText(BinaryPluginStatus.unhealthy),
          contains('探活超时'));
    });

    test('resolvePortField：portField 后整数 token，越界拒绝', () {
      expect(resolvePortField('-port 65536', '-port'), isNull);
      expect(resolvePortField('-port 0', '-port'), isNull);
      expect(resolvePortField('-port 5757', '-port'), 5757);
      expect(resolvePortField('--port=5757', '--port'), isNull); // 无空格分隔
    });
  });

  group('占位符基准路径推导', () {
    test('pkgFromFilesDir：Android files 路径取包名段，非包名回退空', () {
      expect(
        PlaceholderRoots.pkgFromFilesDir(
            '/data/user/0/com.dsplayer.ds_player/files'),
        'com.dsplayer.ds_player',
      );
      expect(PlaceholderRoots.pkgFromFilesDir('C:\\Users\\x\\AppData'), '');
    });
  });

  group('SAF 路径插入（SERVICE-PATH-INSERT-DESIGN.md §3.2/§3.3）', () {
    test('document URI 解码出物理路径', () {
      expect(
        decodeSafPath(
            'content://com.android.externalstorage.documents/document/'
            'primary%3Acmplayer%2Fserver%2Fnode%2Fdemo%2Findex.js'),
        '/storage/emulated/0/cmplayer pro/server/node/demo/index.js',
      );
    });

    test('tree URI 解码出物理路径', () {
      expect(
        decodeSafPath(
            'content://com.android.externalstorage.documents/tree/'
            'primary%3Acmplayer%2Fserver%2Fnode'),
        '/storage/emulated/0/cmplayer pro/server/node',
      );
    });

    test('无转义字符的 URI 照样解码', () {
      expect(
        decodeSafPath(
            'content://com.android.externalstorage.documents/tree/primary:dsplayer'),
        '/storage/emulated/0/cmplayer pro',
      );
    });

    test('非 externalstorage provider（最近文件等）→ null', () {
      expect(
        decodeSafPath(
            'content://com.android.providers.downloads.documents/document/'
            'msd%3A1001'),
        isNull,
      );
    });

    test('非 primary 存储（home: 等）→ null', () {
      expect(
        decodeSafPath(
            'content://com.android.externalstorage.documents/tree/'
            'home%3ADownload'),
        isNull,
      );
    });

    test('无 tree/document 段 → null', () {
      expect(
        decodeSafPath('content://com.android.externalstorage.documents/root'),
        isNull,
      );
    });

    test('__sdcard__ 归一：/storage/emulated/0/ 与 /sdcard/ 双前缀', () {
      expect(
        toSdcardPlaceholder('/storage/emulated/0/cmplayer pro/server/node/demo'),
        '__sdcard__cmplayer pro/server/node/demo',
      );
      expect(
        toSdcardPlaceholder('/sdcard/cmplayer pro/server/node/demo/index.js'),
        '__sdcard__cmplayer pro/server/node/demo/index.js',
      );
    });

    test('__sdcard__ 归一：根目录本身', () {
      expect(toSdcardPlaceholder('/storage/emulated/0'), '__sdcard__');
      expect(toSdcardPlaceholder('/sdcard'), '__sdcard__');
    });

    test('非 sdcard 路径原样返回', () {
      expect(
        toSdcardPlaceholder('/data/user/0/x/files/a.pid'),
        '/data/user/0/x/files/a.pid',
      );
    });

    test('归一后与展开互逆（占位符展开带尾分隔符口径）', () {
      const phys = '/storage/emulated/0/cmplayer pro/server/node/demo/index.js';
      final ph = toSdcardPlaceholder(phys);
      expect(ph, '__sdcard__cmplayer pro/server/node/demo/index.js');
      expect(expandPlaceholders(ph, roots), phys);
    });
  });
}
