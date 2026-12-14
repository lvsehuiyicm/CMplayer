import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/gateway/t4_export.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:flutter_test/flutter_test.dart';

/// 壳转 T4 纯函数单测（docs/lab/SHELL-TO-T4-DESIGN.md §九 P0）：
/// 请求判定 / 序列化器 / play url 回写 / web 源四形态重写。
/// HTTP 层（handleConfig/handleSite）依赖 SiteController+GStorage 环境，
/// 由真机验收覆盖（§十）。
void main() {
  const host = 'http://192.0.2.5:9978';

  group('routeOf 请求判定（drpyS api.js 分发顺序）', () {
    test('play 键最优先（不带 ac）', () {
      expect(T4Export.routeOf({'play': 'x', 'ac': 'detail', 'ids': '1'}), 'play');
    });
    test('wd → search', () {
      expect(T4Export.routeOf({'wd': '关键词'}), 'search');
      expect(T4Export.routeOf({'wd': 'k', 'pg': '2'}), 'search');
    });
    test('ids → detail（ac=detail 或裸 ids）', () {
      expect(T4Export.routeOf({'ac': 'detail', 'ids': 'a,b'}), 'detail');
      expect(T4Export.routeOf({'ids': 'a'}), 'detail');
    });
    test('分类三种 ac 写法等价 + 裸 t 键', () {
      expect(T4Export.routeOf({'ac': 'videolist', 't': '1', 'pg': '2'}), 'category');
      expect(T4Export.routeOf({'ac': 'list', 't': '1'}), 'category');
      expect(T4Export.routeOf({'ac': 'category', 't': '1'}), 'category');
      expect(T4Export.routeOf({'t': '1'}), 'category');
    });
    test('无参 / filter=1 → home', () {
      expect(T4Export.routeOf({}), 'home');
      expect(T4Export.routeOf({'filter': '1'}), 'home');
      // t 空串 = 推荐流，仍走分类分支（T4Client 内部处理）
      expect(T4Export.routeOf({'ac': 'list', 'pg': '1'}), 'category');
    });
  });

  group('序列化器', () {
    test('vodJson 全字段', () {
      final j = T4Export.vodJson(T4Vod(
        vodId: '1',
        vodName: '名',
        vodPic: 'http://p',
        vodRemarks: '更新至2集',
        content: '简介',
        year: '2026',
        area: '大陆',
        lang: '国语',
        actor: '甲',
        director: '乙',
        vodClass: '喜剧',
        score: '8.5',
        playFrom: r'线路A$$$线路B',
        playUrl: r'1$u1#2$u2$$$1$uA',
        vodTag: 'folder',
      ));
      expect(j['vod_id'], '1');
      expect(j['vod_play_from'], r'线路A$$$线路B');
      expect(j['vod_tag'], 'folder');
      expect(j.keys, containsAll(const [
        'vod_id', 'vod_name', 'vod_pic', 'vod_remarks', 'vod_content',
        'vod_year', 'vod_area', 'vod_lang', 'vod_actor', 'vod_director',
        'vod_class', 'vod_score', 'vod_play_from', 'vod_play_url', 'vod_tag',
      ]));
    });

    test('pageJson：hasNext 推 pagecount=pg+1，终止=pg', () {
      final next = T4Export.pageJson(
          T4Page(list: [T4Vod(vodId: 'a', vodName: 'n')], page: 2, hasNext: true), 2);
      expect(next['pagecount'], 3);
      expect((next['list'] as List).length, 1);
      final end = T4Export.pageJson(
          const T4Page(list: [], page: 5, hasNext: false), 5);
      expect(end['pagecount'], 5);
      expect(end['list'], isEmpty);
    });

    test('homeJson：class/filters/list 三段', () {
      final j = T4Export.homeJson((
        classes: const [T4Category(typeId: '1', name: '电影')],
        filters: const {
          '1': [
            T4FilterGroup(key: 'class', name: '类型', options: [
              T4FilterOption(value: '喜剧', label: '喜剧'),
            ]),
          ],
        },
        list: [T4Vod(vodId: 'x', vodName: '推荐')],
      ));
      expect((j['class'] as List).first, {'type_id': '1', 'type_name': '电影'});
      final filters = j['filters'] as Map<String, dynamic>;
      final group = (filters['1'] as List).first as Map<String, dynamic>;
      expect(group['key'], 'class');
      expect((group['value'] as List).first, {'v': '喜剧', 'n': '喜剧'});
      expect((j['list'] as List).length, 1);
    });

    test('decodeExtParam 与 encodeExt 往返 + 空格加号兼容 + 坏串静默', () {
      final b64 = T4Client.encodeExt({'class': '喜剧', 'year': '2026'});
      expect(T4Export.decodeExtParam(b64), {'class': '喜剧', 'year': '2026'});
      // query 解码把 + 变空格的形态
      expect(T4Export.decodeExtParam(b64.replaceAll('+', ' ')),
          {'class': '喜剧', 'year': '2026'});
      expect(T4Export.decodeExtParam(''), isEmpty);
      expect(T4Export.decodeExtParam('!!!not-base64!!!'), isEmpty);
    });
  });

  group('play url 回写（仅网关路由前缀）', () {
    test('命中 /api/ 前缀重写为请求 Host', () {
      expect(
        T4Export.rewriteLoopback(
            'http://127.0.0.1:9978/api/siteA/proxy?do=py&url=x', host),
        'http://192.0.2.5:9978/api/siteA/proxy?do=py&url=x',
      );
    });
    test('命中 /mediaProxy、/file/ 前缀（端口顺延形态同样命中）', () {
      expect(
        T4Export.rewriteLoopback('http://127.0.0.1:9981/mediaProxy?url=x', host),
        'http://192.0.2.5:9978/mediaProxy?url=x',
      );
      expect(
        T4Export.rewriteLoopback('http://127.0.0.1:9978/file/sdcard/a.m3u8', host),
        'http://192.0.2.5:9978/file/sdcard/a.m3u8',
      );
    });
    test('其余 127.0.0.1（本机服务如 drpyS:5757，监听 0.0.0.0）换 host 段保端口', () {
      expect(T4Export.rewriteLoopback('http://127.0.0.1:5757/proxy/x?do=h5e', host),
          'http://192.0.2.5:5757/proxy/x?do=h5e');
      expect(T4Export.rewriteLoopback('http://localhost:5757/proxy/', host),
          'http://192.0.2.5:5757/proxy/');
    });
    test('不误伤：外部直链原样返回', () {
      expect(T4Export.rewriteLoopback('https://cdn.x.com/v.m3u8', host),
          'https://cdn.x.com/v.m3u8');
    });
    test('rewritePlayMap：字符串与多画质数组双形态', () {
      final m = <String, dynamic>{
        'url': 'http://127.0.0.1:9978/api/k/proxy?u=1',
        'play_url': ['高清', 'http://127.0.0.1:9981/mediaProxy?u=2', '标清', 'https://c.x/v.m3u8'],
      };
      T4Export.rewritePlayMap(m, host);
      expect(m['url'], 'http://192.0.2.5:9978/api/k/proxy?u=1');
      final arr = m['play_url'] as List;
      expect(arr[1], 'http://192.0.2.5:9978/mediaProxy?u=2');
      expect(arr[3], 'https://c.x/v.m3u8'); // 偶数位名称与外部直链不动
      expect(arr[0], '高清');
    });
  });

  group('webRewrite 四形态（§4.1）', () {
    test('web://http://127.0.0.1:7888 → host 段换 LAN 保端口（服务监听 0.0.0.0）', () {
      expect(T4Export.webRewrite('web://http://127.0.0.1:7888', host),
          'web://http://192.0.2.5:7888');
      expect(T4Export.webRewrite('web://http://localhost:7888/index.html', host),
          'web://http://192.0.2.5:7888/index.html');
    });
    test('非回环在线地址原样透传', () {
      expect(T4Export.webRewrite('web://http://www.x.com/a.html', host),
          'web://http://www.x.com/a.html');
      expect(T4Export.webRewrite('https://cdn.y.com/', host), 'https://cdn.y.com/');
    });
    test('file:///sdcard/… → 网关 /file 真实根 + 百分号编码', () {
      expect(
        T4Export.webRewrite('file:///sdcard/cmplayer pro/web/页 面.html', host),
        '$host/file/storage/emulated/0/cmplayer pro/web/%E9%A1%B5%20%E9%9D%A2.html',
      );
    });
    test('web://file://… 剥外层前缀后同 file 形态', () {
      expect(T4Export.webRewrite('web://file:///sdcard/cmplayer pro/a.html', host),
          '$host/file/storage/emulated/0/cmplayer pro/a.html');
    });
    test('裸本地路径形态（真机 local_web 存储态，无 file:// 头）同款转 /file', () {
      expect(
        T4Export.webRewrite('/storage/emulated/0/cmplayer pro/spider/html/a.html', host),
        '$host/file/storage/emulated/0/cmplayer pro/spider/html/a.html',
      );
    });
    test('无前缀回环 http（在线形态但指向本机服务）同款换 host 段', () {
      expect(T4Export.webRewrite('http://127.0.0.1:5757/push', host),
          'http://192.0.2.5:5757/push');
    });
  });
}
