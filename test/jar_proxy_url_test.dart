import 'package:ds_player/services/jar_plugin/jar_spider_client.dart'
    show playUrlShape, rewriteJarProxyUrl;
import 'package:ds_player/services/t4/play_resolver.dart'
    show dashBySuffix, sniffHeadKind;
import 'package:flutter_test/flutter_test.dart';

/// jar 蜘蛛代理播放地址改写 + DASH 首字节终裁（2026-12-10 哔哩 jar
/// 源播放失败实锤链）：宿主 Proxy.set 全仓零调用 → 蜘蛛 proxyUrl()
/// 拼出 127.0.0.1:-1/proxy；网关分发只认 /api 不认 /proxy；proxy
/// 出的 DASH 清单无后缀，Exo 格式提示判不出。三处断链的纯函数面。
void main() {
  const base = 'http://127.0.0.1:9979/api/bili_jar/';

  group('rewriteJarProxyUrl', () {
    test('proxy:// 占位形态改写到网关基址，query 原样保留', () {
      expect(
        rewriteJarProxyUrl('proxy://do=bili&cid=123', base),
        '$base?do=bili&cid=123',
      );
    });

    test('端口 -1 的 proxyUrl 形态（Uri 解析不了）照样改写', () {
      expect(
        rewriteJarProxyUrl(
            'http://127.0.0.1:-1/proxy?do=jar&siteKey=bili_jar&cid=9', base),
        '$base?do=jar&siteKey=bili_jar&cid=9',
      );
    });

    test('写死 9978 的 loopback /proxy 改写到实际端口基址', () {
      expect(
        rewriteJarProxyUrl(
            'http://127.0.0.1:9978/proxy?do=jar&siteKey=k&ep=1', base),
        '$base?do=jar&siteKey=k&ep=1',
      );
    });

    test('format=dash 时路径补 x.mpd 段（选核/格式提示认后缀）', () {
      expect(
        rewriteJarProxyUrl('proxy://do=bili&cid=1', base,
            format: 'application/dash+xml'),
        '${base}x.mpd?do=bili&cid=1',
      );
    });

    test('format=hls 时路径补 x.m3u8 段', () {
      expect(
        rewriteJarProxyUrl('proxy://do=x', base, format: 'hls'),
        '${base}x.m3u8?do=x',
      );
    });

    test('直链与非 loopback 地址原样返回', () {
      expect(rewriteJarProxyUrl('https://a.com/x.mp4', base),
          'https://a.com/x.mp4');
      expect(rewriteJarProxyUrl('https://a.com/proxy?do=jar', base),
          'https://a.com/proxy?do=jar');
      expect(
          rewriteJarProxyUrl('http://127.0.0.1:9978/mediaProxy?url=x', base),
          'http://127.0.0.1:9978/mediaProxy?url=x');
    });

    test('无 query 的 proxy:// 不带问号', () {
      expect(rewriteJarProxyUrl('proxy://', base), base);
    });

    test('空主机 http://:9978/proxy 改写（getIp 取不到 IP 时蜘蛛拼的图址）',
        () {
      expect(
        rewriteJarProxyUrl('http://:9978/proxy?do=pic&id=3', base),
        '$base?do=pic&id=3',
      );
      expect(
        rewriteJarProxyUrl('http://:9983/proxy?do=input', base),
        '$base?do=input',
      );
    });

    test('局域网 IP + 网关端口的 /proxy 改写，端口不符的外部代理不动', () {
      expect(
        rewriteJarProxyUrl('http://192.168.1.8:9979/proxy?do=pic', base,
            gatewayPort: 9979),
        '$base?do=pic',
      );
      expect(
        rewriteJarProxyUrl('http://192.168.1.8:8080/proxy?do=pic', base,
            gatewayPort: 9979),
        'http://192.168.1.8:8080/proxy?do=pic',
      );
      expect(
        rewriteJarProxyUrl('http://192.168.1.8:9979/proxy?do=pic', base),
        'http://192.168.1.8:9979/proxy?do=pic',
        reason: '没给网关端口时不猜',
      );
    });
  });

  group('playUrlShape', () {
    test('端口 -1 畸形 URL 摘得出 head 与 query 键名', () {
      final s = playUrlShape(
          'http://127.0.0.1:-1/proxy?do=jar&siteKey=k&token=secret',
          'dash',
          true);
      expect(s, contains('127.0.0.1:-1/proxy'));
      expect(s, contains('qkeys=do,siteKey,token'));
      expect(s, isNot(contains('secret')), reason: '参数值不落追踪');
    });

    test('正常 URL 记 host/port/path', () {
      final s = playUrlShape('https://a.com/x.mp4?t=1', '', false);
      expect(s, contains('host=a.com'));
      expect(s, contains('path=/x.mp4'));
    });
  });

  group('DASH 探测纯函数', () {
    test('dashBySuffix：.mpd 真、已知容器假、无特征 null', () {
      expect(dashBySuffix('http://h/x.mpd'), true);
      expect(dashBySuffix('http://h/x.m3u8'), false);
      expect(dashBySuffix('http://h/proxy?do=bili'), null);
    });

    test('sniffHeadKind：#EXTM3U→HLS、<MPD→DASH、无签名双 null', () {
      expect(sniffHeadKind('#EXTM3U\n#EXT-X-VERSION:3'),
          (isHls: true, isDash: false));
      expect(
        sniffHeadKind('<?xml version="1.0"?><MPD xmlns="urn:mpeg:dash">'),
        (isHls: false, isDash: true),
      );
      expect(sniffHeadKind('hello'), (isHls: null, isDash: null));
    });
  });
}
