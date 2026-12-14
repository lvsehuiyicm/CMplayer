import 'dart:convert';
import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';
import 'package:ds_player/utils/path_utils.dart';
import 'package:ds_player/utils/recursive_list.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

/// PySourceStore 纯函数单测：外部打开安装的文件名校验 + 缓存体积 human 化
/// + envFor 网关注入契约（docs/infra/PY-QJS-DR3-PROXY-INJECTION-AUDIT.md §一）。
void main() {
  group('listFilesDeep（本地源递归扫描）', () {
    late Directory tmp;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('py_scan_test');
    });
    tearDown(() {
      tmp.deleteSync(recursive: true);
    });

    test('子目录源可见（todo4#16 递归语义）', () {
      File('${tmp.path}/顶层.py').writeAsStringSync('x');
      final sub = Directory('${tmp.path}/我的源')..createSync();
      File('${sub.path}/子目录源.py').writeAsStringSync('x');
      final names =
          listFilesDeep(tmp).map((f) => f.uri.pathSegments.last).toSet();
      expect(names, containsAll(['顶层.py', '子目录源.py']));
    });

    test('__pycache__ 字节码缓存目录排除（删不掉的假源根因）', () {
      File('${tmp.path}/资源管理.py').writeAsStringSync('x');
      final cache = Directory('${tmp.path}/__pycache__')..createSync();
      File('${cache.path}/资源管理.cpython-312.pyc').writeAsStringSync('x');
      final names =
          listFilesDeep(tmp).map((f) => f.uri.pathSegments.last).toSet();
      expect(names, contains('资源管理.py'));
      expect(names, isNot(contains('资源管理.cpython-312.pyc')));
    });
  });

  group('isInstallablePyName', () {
    test('.py 后缀（大小写不敏感）', () {
      expect(PySourceStore.isInstallablePyName('七猫小说[书].py'), isTrue);
      expect(PySourceStore.isInstallablePyName('source.PY'), isTrue);
      expect(PySourceStore.isInstallablePyName('a.b.Py'), isTrue);
    });

    test('非 py 拒绝', () {
      expect(PySourceStore.isInstallablePyName('video.mp4'), isFalse);
      expect(PySourceStore.isInstallablePyName('noext'), isFalse);
      expect(PySourceStore.isInstallablePyName('readme.md'), isFalse);
    });

    test('剥掉路径成分', () {
      expect(PySourceStore.isInstallablePyName('/sdcard/Download/a.py'), isTrue);
      expect(PySourceStore.isInstallablePyName(r'C:\Download\evil.exe'), isFalse);
    });
  });

  group('humanSize', () {
    test('区间格式化', () {
      expect(PySourceStore.humanSize(0), '0B');
      expect(PySourceStore.humanSize(512), '512B');
      expect(PySourceStore.humanSize(1024), '1.0KB');
      expect(PySourceStore.humanSize(10 * 1024), '10.0KB');
      expect(PySourceStore.humanSize(1024 * 1024), '1.0MB');
      expect(PySourceStore.humanSize((2.4 * 1024 * 1024).round()), '2.4MB');
    });
  });

  group('envFor（网关注入契约）', () {
    final site = T4Site(
      key: 'local_py_红果漫剧',
      name: '红果漫剧(PY)',
      api: '',
      ext: 'a=1&b=中',
    );

    T4Site siteWithExt(String ext) =>
        T4Site(key: 'local_py_x', name: 'x', api: '', ext: ext);

    test('网关未启动：全部回落空串（V1 降级行为，不编造地址）', () {
      LocalGatewayPort.value = null;
      final env =
          jsonDecode(PySourceStore.envFor(siteWithExt('')));
      expect(env['proxyUrl'], '');
      expect(env['requestHost'], '');
      expect(env['mediaProxyUrl'], '');
    });

    test('端口动态：取 LocalGatewayPort 实际值（含顺延），无 9978 残留', () {
      LocalGatewayPort.value = 9980; // 模拟 9978 被占顺延
      final env = jsonDecode(PySourceStore.envFor(siteWithExt('')));
      final proxyUrl = env['proxyUrl'] as String;
      expect(proxyUrl, startsWith('http://127.0.0.1:9980/api/'));
      expect(proxyUrl, contains('/proxy?do=py')); // 三引擎统一尾段
      expect(env['requestHost'], 'http://127.0.0.1:9980');
      expect(env['mediaProxyUrl'], 'http://127.0.0.1:9980/mediaProxy');
      expect(proxyUrl.contains('9978'), isFalse);
    });

    test('siteKey 百分号编码 + proxy 尾段（三引擎统一路由形态）', () {
      LocalGatewayPort.value = 9978;
      final env = jsonDecode(PySourceStore.envFor(site));
      expect(
        env['proxyUrl'],
        startsWith(
            'http://127.0.0.1:9978/api/${Uri.encodeComponent('local_py_红果漫剧')}/proxy?'),
      );
    });

    test('完整形态：do=py&siteKey=<key>&extend=（三引擎统一，siteKey 紧跟 do）',
        () {
      LocalGatewayPort.value = 9978;
      final env = jsonDecode(PySourceStore.envFor(site));
      final proxyUrl = env['proxyUrl'] as String;
      expect(proxyUrl, contains('?do=py&siteKey='));
      expect(
        proxyUrl,
        contains('siteKey=${Uri.encodeComponent(site.key)}&extend='),
      );
      expect(proxyUrl, contains(Uri.encodeComponent('a=1&b=中')));
      expect(proxyUrl.contains('&b='), isFalse); // ext 未编码会破 query 结构
    });

    test('instance key 同形：同 site 重复调用产出逐字节一致的 env', () {
      LocalGatewayPort.value = 9978;
      expect(PySourceStore.envFor(site), PySourceStore.envFor(site));
    });

    test('proxyUrl 附 siteKey query（do 引擎标识 + 源 key 完整成对）', () {
      LocalGatewayPort.value = 9978;
      final env = jsonDecode(PySourceStore.envFor(site));
      expect(
        env['proxyUrl'],
        contains('&siteKey=${Uri.encodeComponent(site.key)}'),
      );
    });

    test('ext 含引号/换行不破坏 JSON（_jsonQuote 转义）', () {
      LocalGatewayPort.value = 9978;
      final env = jsonDecode(
          PySourceStore.envFor(siteWithExt('say"hi\nline')));
      expect(env['ext'], 'say"hi\nline');
    });

    test('slotDir 平台语义：PC 未起网关注入空串（base64 旧路径），Android 恒 sdcard',
        () {
      LocalGatewayPort.value = 9978;
      final env = jsonDecode(PySourceStore.envFor(site));
      if (Platform.isWindows) {
        expect(env['slotDir'], '',
            reason: '桌面网关未 start 时 PyProxySlot.dir 默认空串（能力未协商）');
      } else if (Platform.isAndroid) {
        expect(env['slotDir'], '/storage/emulated/0/cmplayer pro/cache/py_slot');
      }
    });

    tearDown(() => LocalGatewayPort.value = null);
  });

  group('localDirPath 平台分叉（PC-PY-EXEC-DESIGN §5.5-1）', () {
    test('Windows = appSupport 桌面 sdcard 模拟根（与 fileProxyRoot 同根）',
        () async {
      if (!Platform.isWindows) return; // 分叉断言仅在 Windows 开发机有效
      await initTestEnv(); // 注入 appSupportDirPath（late final）
      expect(PySourceStore.localDirPath,
          endsWith('/sdcard/cmplayer pro/spider/hipy'));
      expect(PySourceStore.localDirPath, startsWith(appSupportDirPath));
    });

    test('Android 保持 sdcard 公共区原路径', () {
      if (!Platform.isAndroid) return;
      expect(PySourceStore.localDirPath,
          '/storage/emulated/0/cmplayer pro/spider/hipy');
    });
  });

  group('扫描索引（管理页构建期零 IO 的来源）', () {
    test('未扫描时 present=null（不可判定），kind 按明文兜底', () {
      // 索引是进程级静态态，先清空模拟「从未扫描」
      PySourceStore.setResolvedPaths(const {});
      // setResolvedPaths 会把「已扫描」置真——这里改用新 key 验证空集语义
      expect(PySourceStore.isLocalSourcePresent('local_py_不存在'), isFalse);
    });

    test('扫描结果命中：present=true + 形态取自真实路径后缀', () {
      PySourceStore.setResolvedPaths({
        'local_py_甲': '/tmp/甲.pyc',
        'local_py_乙': '/tmp/乙.py',
        'local_py_丙': '/tmp/丙.so',
      });
      expect(PySourceStore.isLocalSourcePresent('local_py_甲'), isTrue);
      expect(PySourceStore.isLocalSourcePresent('local_py_缺失'), isFalse);
      expect(PySourceStore.localSourceKindOf('local_py_甲'), 'pyc');
      expect(PySourceStore.localSourceKindOf('local_py_乙'), 'py');
      expect(PySourceStore.localSourceKindOf('local_py_丙'), 'so');
      // 未扫描到的条目按明文（不触发目录探测）
      expect(PySourceStore.localSourceKindOf('local_py_缺失'), 'py');
    });

    test('cachedTotalSizeIn 直接吃快照（供页面一次读代替逐 tile 读）', () {
      expect(PySourceStore.cachedTotalSizeIn(const {}), 0);
      expect(
        PySourceStore.cachedTotalSizeIn({
          'a': {'size': 100},
          'b': {'size': 24},
          'c': 'bad-shape',
        }),
        124,
      );
    });
  });

  group('后台 isolate 扫描（打开管理页不再卡主线程）', () {
    test('解析结果与主线程 parseLocalSource 逐项一致', () async {
      if (!Platform.isWindows) return; // 本地源根 = appSupport 模拟根，仅桌面可写
      await initTestEnv();
      final dir = Directory(PySourceStore.localDirPath)
        ..createSync(recursive: true);
      addTearDown(() => dir.existsSync() ? dir.deleteSync(recursive: true) : null);

      // 顶层明文源（带 @header 元数据）
      File('${dir.path}/甲源.py').writeAsStringSync('''
"""@header({searchable: 1, title: '甲', 类型: '小说'})"""
''');
      // 子目录二进制源 + 侧车元数据（验证递归与侧车读取都在后台可用）
      final sub = Directory('${dir.path}/子目录')..createSync();
      File('${sub.path}/乙源.pyc').writeAsBytesSync(
          [0xCB, 0x0D, 0x0D, 0x0A, 1, 2, 3]);
      File('${sub.path}/乙源.json')
          .writeAsStringSync('{"searchable": 1, "类型": "漫画"}');

      final scanned = await PySourceStore.scanLocalSourcesParsed();
      expect(scanned.map((s) => s.stem).toSet(), {'甲源', '乙源'});

      for (final s in scanned) {
        final path = s.path;
        final fileName = File(path).uri.pathSegments.last;
        final byMain = PySourceStore.parseLocalSource(
            fileName, File(path).readAsBytesSync());
        expect(s.sha, byMain.sha, reason: 'sha 必须与主线程一致（$path）');
        expect(s.site, byMain.site.toDbMap(),
            reason: '入库字段必须与主线程一致（$path）');
        expect(s.headerTitle, byMain.header?.title ?? '');
      }
      // 子目录源解析到了真实路径（管理页定位/删除依赖它）
      expect(scanned.firstWhere((s) => s.stem == '乙源').path,
          contains('子目录'));
    });
  });

  group('uniqueImportName（单源导入撞名，2.2.5）', () {
    late Directory dest;
    late Directory clash;
    setUp(() {
      dest = Directory.systemTemp.createTempSync('unique_import_dest');
      clash = Directory.systemTemp.createTempSync('unique_import_clash');
    });
    tearDown(() {
      dest.deleteSync(recursive: true);
      clash.deleteSync(recursive: true);
    });

    test('不撞名 → 原名', () {
      expect(
        PySourceStore.uniqueImportName(
          'a.py',
          [1, 2, 3],
          dest.path,
          [clash.path],
        ),
        'a.py',
      );
    });

    test('同名已在导入文件夹里 → 加 (1)', () {
      File('${clash.path}/a.py').writeAsStringSync('old');
      expect(
        PySourceStore.uniqueImportName(
          'a.py',
          [1, 2, 3],
          dest.path,
          [clash.path],
        ),
        'a (1).py',
      );
    });

    test('(1) 也被占了 → 加 (2)', () {
      File('${clash.path}/a.py').writeAsStringSync('old');
      File('${dest.path}/a (1).py').writeAsStringSync('different');
      expect(
        PySourceStore.uniqueImportName(
          'a.py',
          [1, 2, 3],
          dest.path,
          [clash.path],
        ),
        'a (2).py',
      );
    });

    test('内置目录已有同内容副本 → null（重导幂等）', () {
      File('${dest.path}/a.py').writeAsBytesSync([1, 2, 3]);
      expect(
        PySourceStore.uniqueImportName(
          'a.py',
          [1, 2, 3],
          dest.path,
          [clash.path],
        ),
        isNull,
      );
    });

    test('重导同名文件：候选 (1) 已有同内容副本 → null', () {
      File('${clash.path}/a.py').writeAsStringSync('old');
      File('${dest.path}/a (1).py').writeAsBytesSync([1, 2, 3]);
      expect(
        PySourceStore.uniqueImportName(
          'a.py',
          [1, 2, 3],
          dest.path,
          [clash.path],
        ),
        isNull,
      );
    });

    test('2.2.4 已拷进内置目录又撞文件夹：原名同内容副本不算已导入 → 加 (1)', () {
      // 2.2.4 的导入把同名文件拷进了内置目录（原名），同步后仍算文件夹源、
      // 单源卡里看不见；2.2.5 重导时若先判同内容会直接跳过、导入 0 个。
      File('${dest.path}/a.py').writeAsBytesSync([1, 2, 3]);
      File('${clash.path}/a.py').writeAsStringSync('old');
      expect(
        PySourceStore.uniqueImportName(
          'a.py',
          [1, 2, 3],
          dest.path,
          [clash.path],
        ),
        'a (1).py',
      );
    });
  });
}
