import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/site/sub_link_import.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

/// dsplayer://sub 订阅深链解析单测：lang 映射 / 智能补后缀 / 文件名规整。
/// lang 表更新（docs/ui/IMPORT-AUTO-ROUTE-DESIGN.md §六）：py 目录取消并入
/// hipy（lang=py 作别名），新增 dr3/js/txt，删除 ds。
/// hipy 目录随 PC-PY-EXEC-DESIGN §5.5-4 走 PySourceStore.localDirPath 平台
/// 分叉（Windows 开发机 = appSupport 桌面模拟根），断言以同源表达式对账。
void main() {
  setUpAll(initTestEnv);

  group('dirOf 目录映射', () {
    test('json/jx 专属目录，其余进 spider/<lang>', () {
      expect(SubLinkImport.dirOf('json'), '/sdcard/cmplayer pro/json');
      expect(SubLinkImport.dirOf('jx'), '/sdcard/cmplayer pro/jx');
      expect(SubLinkImport.dirOf('dr2'), '/sdcard/cmplayer pro/spider/dr2');
      expect(SubLinkImport.dirOf('dr3'), '/sdcard/cmplayer pro/spider/dr3');
      expect(SubLinkImport.dirOf('js'), '/sdcard/cmplayer pro/spider/js');
      expect(SubLinkImport.dirOf('hipy'), PySourceStore.localDirPath);
      expect(SubLinkImport.dirOf('py'), PySourceStore.localDirPath);
      expect(SubLinkImport.dirOf('catvod'), '/sdcard/cmplayer pro/spider/catvod');
      expect(SubLinkImport.dirOf('php'), '/sdcard/cmplayer pro/spider/php');
      expect(SubLinkImport.dirOf('txt'), '/sdcard/cmplayer pro/spider/txt');
      expect(SubLinkImport.dirOf('ds'), '/sdcard/cmplayer pro/server/node/drpy-node/spider/js');
      expect(SubLinkImport.dirOf('html'), '/sdcard/cmplayer pro/spider/html');
    });
  });

  group('fileNameOf 文件名规整', () {
    test('自带后缀照用', () {
      expect(SubLinkImport.fileNameOf('my.js', 'dr2'), 'my.js');
      expect(SubLinkImport.fileNameOf('mysource', 'ds'), 'mysource.js');
      expect(SubLinkImport.fileNameOf('demo', 'html'), 'demo.html');
      expect(SubLinkImport.fileNameOf('demo.web.json', 'html'), 'demo.web.json');
      expect(SubLinkImport.fileNameOf('cfg.json', 'json'), 'cfg.json');
      expect(SubLinkImport.fileNameOf('源.py', 'hipy'), '源.py');
      expect(SubLinkImport.fileNameOf('x.php', 'php'), 'x.php');
      expect(SubLinkImport.fileNameOf('s.js', 'dr3'), 's.js');
    });

    test('无后缀按 lang 智能补齐', () {
      expect(SubLinkImport.fileNameOf('mysource', 'dr2'), 'mysource.js');
      expect(SubLinkImport.fileNameOf('mysource', 'dr3'), 'mysource.js');
      expect(SubLinkImport.fileNameOf('mysource', 'js'), 'mysource.js');
      expect(SubLinkImport.fileNameOf('mysource', 'catvod'), 'mysource.js');
      expect(SubLinkImport.fileNameOf('书源', 'hipy'), '书源.py');
      expect(SubLinkImport.fileNameOf('sub', 'json'), 'sub.json');
      expect(SubLinkImport.fileNameOf('jx1', 'jx'), 'jx1.json');
      expect(SubLinkImport.fileNameOf('api', 'php'), 'api.php');
      expect(SubLinkImport.fileNameOf('note', 'txt'), 'note.txt');
    });

    test('剥路径成分，拒危险名', () {
      expect(SubLinkImport.fileNameOf('/etc/passwd', 'dr2'), 'passwd.js');
      expect(SubLinkImport.fileNameOf('a/b/c.txt', 'dr2'), 'c.txt');
      expect(SubLinkImport.fileNameOf(r'..\..\evil', 'hipy'), 'evil.py');
      expect(SubLinkImport.fileNameOf('..', 'dr2'), '');
      expect(SubLinkImport.fileNameOf('.', 'dr2'), '');
      expect(SubLinkImport.fileNameOf('  ', 'dr2'), '');
      expect(SubLinkImport.fileNameOf('', 'dr2'), '');
    });

    test('伪装后缀名（点后超 4 字符）按 lang 补齐', () {
      // 「v1.2.3beta」最后一个点后 5 字符不算后缀 → 补 .js
      expect(SubLinkImport.fileNameOf('v1.2.3beta', 'dr2'), 'v1.2.3beta.js');
      expect(SubLinkImport.fileNameOf('a.超长后缀名', 'dr2'), 'a.超长后缀名.js');
    });
  });

  group('resolve 校验', () {
    test('合法链接返回目标路径', () {
      final r = SubLinkImport.resolve('hipy', '书源', 'https://x.com/a.py');
      expect(r.reason, isNull);
      expect(r.target, '${PySourceStore.localDirPath}/书源.py');
    });

    test('lang=py 存量别名映射 hipy（目录已取消）', () {
      final r = SubLinkImport.resolve('py', '书源', 'https://x.com/a.py');
      expect(r.reason, isNull);
      expect(r.target, '${PySourceStore.localDirPath}/书源.py');
    });

    test('lang 大小写不敏感', () {
      final r = SubLinkImport.resolve('PY', 'x', 'https://x.com/x.py');
      expect(r.reason, isNull);
      expect(r.target, '${PySourceStore.localDirPath}/x.py');
      final r2 = SubLinkImport.resolve('Dr3', 'x', 'https://x.com/x.js');
      expect(r2.reason, isNull);
      expect(r2.target, '/sdcard/cmplayer pro/spider/dr3/x.js');
    });

    test('非法 lang / 空名 / 非 http url 给原因', () {
      expect(SubLinkImport.resolve('go', 'x', 'https://x.com/x').reason, isNotNull);
      expect(SubLinkImport.resolve('hipy', '', 'https://x.com/x').reason, isNotNull);
      expect(SubLinkImport.resolve('hipy', 'x', 'ftp://x.com/x').reason, isNotNull);
      expect(SubLinkImport.resolve('hipy', 'x', '').reason, isNotNull);
    });
  });
}
