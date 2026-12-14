// ignore_for_file: cascade_invocations
import 'dart:io' show Directory, File;
import 'dart:typed_data' show Uint8List;

import 'package:charset/charset.dart' show gbk;
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/cms_client.dart';
import 'package:flutter_test/flutter_test.dart';

/// CMS 资源站适配器离线单测（docs/t4/CMS-ADAPTER-DESIGN.md §三）。
/// 纯逻辑注入固定响应体：解析层直连静态入口（parseXml/parseJson/hasNext/
/// decodeBytes），导入层走 SiteController 的配置解析（真实调用链）。
void main() {
  group('CMS XML（t0）解析', () {
    // MacCMS 标准 videolist 响应（含分页属性与 dl/dd 双线路）
    const xml = '''
<?xml version="1.0" encoding="utf-8"?>
<rss version="5.1">
<list page="1" pagecount="12" pagesize="20" recordcount="233">
  <video>
    <id>10086</id>
    <name>测试剧集</name>
    <pic>https://img.example.com/a.jpg</pic>
    <note>更新至第 3 集</note>
    <year>2026</year>
    <area>中国大陆</area>
    <actor>张三,李四</actor>
    <director>王五</director>
    <des>简介文本</des>
    <dl>
      <dd flag="线路一">第1集\$https://a.example.com/m3u8/1.m3u8#第2集\$https://a.example.com/m3u8/2.m3u8</dd>
      <dd flag="线路二">第1集\$https://b.example.com/x.m3u8</dd>
    </dl>
  </video>
</list>
<class><ty id="1">电影</ty><ty id="2">连续剧</ty></class>
</rss>''';

    test('home/分类/分页属性/多线路组装', () {
      final page = CmsClient.parseXml(xml)!;
      expect(page.classes.length, 2);
      expect(page.classes[0].typeId, '1');
      expect(page.classes[1].name, '连续剧');
      expect(page.vods.length, 1);
      final vod = page.vods.first;
      expect(vod.vodId, '10086');
      expect(vod.vodName, '测试剧集');
      expect(vod.vodPic, 'https://img.example.com/a.jpg');
      expect(vod.vodRemarks, '更新至第 3 集');
      expect(vod.year, '2026');
      expect(vod.actor, '张三,李四');
      // dl/dd → playFrom/playUrl 用 \$\$\$ 组装，lines 解析复用 T4Vod
      expect(vod.playFrom, r'线路一$$$线路二');
      expect(vod.lines.length, 2);
      expect(vod.lines[0].name, '线路一');
      expect(vod.lines[0].episodes.length, 2);
      expect(vod.lines[0].episodes[0].name, '第1集');
      expect(vod.lines[0].episodes[0].url, 'https://a.example.com/m3u8/1.m3u8');
      expect(vod.lines[1].episodes.length, 1);
      // MacCMS 分页属性名（pagesize/recordcount）映射 limit/total
      expect(page.pagecount, 12);
      expect(page.limit, 20);
      expect(page.total, 233);
    });

    test('裸 & 容错：首解失败补转义重试成功', () {
      const bad = '<rss><list><video><id>1</id>'
          '<name>A&B 剧</name></video></list></rss>';
      final page = CmsClient.parseXml(bad);
      expect(page, isNotNull);
      expect(page!.vods.first.vodName, 'A&B 剧');
    });

    test('彻底坏文本返回 null 不抛', () {
      expect(CmsClient.parseXml('<rss><list><<<未闭合'), isNull);
      expect(CmsClient.parseXml('this is not xml at all'), isNull);
    });
  });

  group('CMS JSON（t1）解析', () {
    test('分类 + 列表 + 顶层分页键', () {
      const json = '''
{"code":1,"page":1,"pagecount":5,"limit":"20","total":91,
 "class":[{"type_id":1,"type_name":"电影"},{"type_id":2,"type_name":"剧集"}],
 "list":[
   {"vod_id":2001,"vod_name":"甲片","vod_pic":"https://p/1.jpg","vod_remarks":"HD",
    "vod_play_from":"dbm3u8","vod_play_url":"第1集\$https://x/1.m3u8#第2集\$https://x/2.m3u8"},
   {"vod_id":2002,"vod_name":"乙片"}]}''';
      final page = CmsClient.parseJson(json)!;
      expect(page.classes.length, 2);
      expect(page.vods.length, 2);
      expect(page.vods[0].vodId, '2001');
      expect(page.vods[0].lines.length, 1);
      expect(page.vods[0].lines[0].episodes[1].name, '第2集');
      expect(page.pagecount, 5);
      expect(page.limit, 20); // 字符串数字也吃
      expect(page.total, 91);
    });

    test('坏 JSON 返回 null 不抛', () {
      expect(CmsClient.parseJson('{not json'), isNull);
    });
  });

  group('分页终止判定（hasNext）', () {
    CmsPage pg({int? pagecount, int? total, int? limit}) =>
        (classes: const <T4Category>[], vods: const <T4Vod>[],
            pagecount: pagecount, total: total, limit: limit);

    test('pagecount 优先', () {
      expect(CmsClient.hasNext(pg(pagecount: 3), const [], 2), isTrue);
      expect(CmsClient.hasNext(pg(pagecount: 3), const [], 3), isFalse);
    });

    test('total/limit 推算', () {
      // hasNext 语义：空列表即终止（先于 total/limit 判定），故传非空列表
      final one = [T4Vod(vodId: '1', vodName: 'n')];
      expect(CmsClient.hasNext(pg(total: 100, limit: 20), one, 4), isTrue);
      expect(CmsClient.hasNext(pg(total: 100, limit: 20), one, 5), isFalse);
    });

    test('无元数据：空列表终止，非空假定有下一页', () {
      expect(CmsClient.hasNext(pg(), const [], 1), isFalse);
      expect(
          CmsClient.hasNext(
              pg(), [T4Vod(vodId: '1', vodName: 'n')], 1),
          isTrue);
      expect(CmsClient.hasNext(null, const [], 1), isFalse);
    });
  });

  group('编码判定（GBK 字节）', () {
    test('charset 头声明 GBK → 正确中文', () {
      final bytes = gbk.encode('测试剧集');
      final text = CmsClient.decodeBytes(
          Uint8List.fromList(bytes), 'text/xml; charset=gbk');
      expect(text, '测试剧集');
    });

    test('无声明头：GBK 字节启发式兜底（非 UTF-8 序列）', () {
      final bytes = gbk.encode('中文名称');
      final text = CmsClient.decodeBytes(Uint8List.fromList(bytes), null);
      expect(text, '中文名称');
    });

    test('UTF-8 字节正确解出', () {
      expect(CmsClient.decodeBytes(Uint8List.fromList([0xE6, 0xB5, 0x8B]),
          'text/xml; charset=utf-8'), '测');
    });
  });

  group('播放分流（isCmsDirectMedia）', () {
    test('媒体后缀 → direct', () {
      expect(isCmsDirectMedia('https://a/x.m3u8'), isTrue);
      expect(isCmsDirectMedia('https://a/1.mp4?sign=1'), isTrue);
      expect(isCmsDirectMedia('https://a/v.flv#第1集'), isTrue);
      expect(isCmsDirectMedia('https://a/s.MP4'), isTrue); // 大小写不敏感
    });

    test('网页地址 → sniff（嗅探链）', () {
      expect(isCmsDirectMedia('https://a/play?id=1'), isFalse);
      expect(isCmsDirectMedia('https://a/index.html'), isFalse);
      expect(isCmsDirectMedia(''), isFalse);
    });
  });

  group('导入（_parseConfigInto 经 SiteController）', () {
    test('type=0/1 条目产出 cms0/cms1 源', () {
      const cfg = '''
{"sites":[
 {"key":"xml源","name":"XML 站","type":0,"api":"https://a.example.com/api.php/provide/vod/at/xml/","searchable":1},
 {"key":"json源","name":"JSON 站","type":1,"api":"https://b.example.com/api.php/provide/vod/at/json/"},
 {"key":"t4源","name":"T4 站","type":4,"api":"http://127.0.0.1:5757/api/x"}
]}''';
      final list = SiteController.parseConfigSitesForTest(cfg, '');
      expect(list, isNotNull);
      final byKey = {for (final s in list!) s.key: s};
      expect(byKey['xml源']!.sourceType, 'cms0');
      expect(byKey['xml源']!.isCms, isTrue);
      expect(byKey['xml源']!.cmsType, 0);
      expect(byKey['json源']!.sourceType, 'cms1');
      expect(byKey['json源']!.cmsType, 1);
      expect(byKey['t4源']!.sourceType, 't4');
      // CMS 源默认归类影视（未声明类型时）
      expect(byKey['xml源']!.category, '影视');
    });

    test('相对 api 以配置 URL 归一（CMS 同受益）', () {
      const cfg = '{"sites":[{"key":"k","name":"n","type":1,"api":"./api/json"}]}';
      final list =
          SiteController.parseConfigSitesForTest(cfg, 'https://host/cfg.json');
      expect(list![0].api, 'https://host/api/json');
    });

    test('ext 保守归一（FILE-PROXY §C2）：./ 归一成 file:// 绝对，JSON 串/对象不动',
        () {
      const cfg = r'''{"sites":[
 {"key":"dr2a","name":"D","type":3,"api":"./js/drpy2.min.js","ext":"./json/r.json"},
 {"key":"dr2b","name":"D2","type":3,"api":"https://x/drpy2.min.js","ext":"{\"flag\":\"a\"}"},
 {"key":"dr2c","name":"D3","type":3,"api":"https://y/drpy2.min.js","ext":{"a":1}}
]}''';
      final list = SiteController.parseConfigSitesForTest(
          cfg, 'file:///storage/emulated/0/cmplayer pro/cfg/config.json');
      final byKey = {for (final s in list!) s.key: s};
      expect(byKey['dr2a']!.api,
          'file:///storage/emulated/0/cmplayer pro/cfg/js/drpy2.min.js');
      expect(byKey['dr2a']!.ext,
          'file:///storage/emulated/0/cmplayer pro/cfg/json/r.json');
      // JSON 串 / 对象形态的 ext 与路径无关，绝不改写
      expect(byKey['dr2b']!.ext, '{"flag":"a"}');
      expect(byKey['dr2c']!.ext, '{"a":1}');
    });

    test('drpy3 分流（FILE-PROXY §C11）：-dr3.js 命名 / dr3 路径段 / 嗅探 / http 不嗅探',
        () async {
      // 嗅探兜底需要真实文件：无 -dr3 命名的 dr3 源（defineSource 声明式）
      final tmp = await Directory.systemTemp.createTemp('ds_dr3_sniff');
      addTearDown(() => tmp.delete(recursive: true));
      final f = File('${tmp.path}/yvgVideo.js')
        ..writeAsStringSync("import {defineSource} from 'drpy3'\ndefineSource({meta:{},rule:{}})");
      final fpath = f.path.startsWith('/')
          ? f.path
          : '/${f.path.replaceAll('\\', '/')}';

      const cfg = '''
{"sites":[
 {"key":"dr3a","name":"A","type":3,"api":"./央视频-dr3.js"},
 {"key":"dr3b","name":"B","type":3,"api":"./dr3/xx.js"},
 {"key":"dr3c","name":"C","type":3,"api":"./yvgVideo.js"},
 {"key":"cat","name":"CT","type":3,"api":"./js/cat.js"},
 {"key":"dr3d","name":"D","type":3,"api":"https://h/zz.js"}
]}''';
      final list = SiteController.parseConfigSitesForTest(
          cfg, 'file://$fpath'.replaceFirst('/yvgVideo.js', '/config.json'));
      // 嗅探目标文件必须落在配置同目录（相对归一基座）
      final byKey = {for (final s in list!) s.key: s};
      expect(byKey['dr3a']!.sourceType, 'drpy3-online'); // -dr3.js 命名快判
      expect(byKey['dr3b']!.sourceType, 'drpy3-online'); // /dr3/ 路径段
      expect(byKey['dr3c']!.sourceType, 'drpy3-online'); // defineSource 嗅探
      expect(byKey['cat']!.sourceType, 'qjs-online'); // cat 不受影响
      expect(byKey['dr3d']!.sourceType, 'qjs-online'); // http 不嗅探（现状）
    });
  });
}
