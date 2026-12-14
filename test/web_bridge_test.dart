import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart'
    show LocalGatewayPort;
import 'package:ds_player/services/web/web_bridge.dart';
import 'package:ds_player/services/web/web_ds_js.dart';
import 'package:ds_player/services/web/web_resolvers.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/services/gateway/local_gateway.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

import 'dart:io';

/// T1 DsBridge 纯函数测试（docs/web/WEB-SOURCE-DESIGN.md §4/§14）：
/// 信封/拍平/清洗/data: 解析/dash 判定/代理包装/ds.js 触点完整性。
/// （真机 JS 通道往返由标杆源验收覆盖，此处锁纯逻辑）
void main() {
  group('cleanWebEpToken（#/\$ 清洗）', () {
    test('清洗 # 与 \$ 为空格', () {
      expect(cleanWebEpToken('第1集#预告'), '第1集 预告');
      expect(cleanWebEpToken(r'1080P$x?url=1'), r'1080P x?url=1');
    });
    test('幂等（已清洗串原样）', () {
      expect(cleanWebEpToken('01 标题'), '01 标题');
      expect(cleanWebEpToken(cleanWebEpToken('a#b\$c')), 'a b c');
    });
  });

  group('flattenWebEpisodes（fm.vodInline 拍平）', () {
    test('resolve:true 换哨兵并回传原始 ep', () {
      final eps = [
        {'name': '01 第一集', 'url': 'https://page.example/1', 'resolve': true},
        {'name': '02 第二集', 'url': 'https://page.example/2', 'resolve': true},
      ];
      final sentinels = <String>[];
      final flat = flattenWebEpisodes(eps, (ep) {
        final s = 'webresolve://tok_${sentinels.length}';
        sentinels.add(s);
        return s;
      });
      expect(flat, hasLength(2));
      expect(flat[0].url, 'webresolve://tok_0');
      expect(flat[1].url, 'webresolve://tok_1');
      expect(flat[0].ep['url'], 'https://page.example/1'); // 原始 ep 保留
      expect(
        webEpisodesToPlayUrl(flat),
        '01 第一集\$webresolve://tok_0#02 第二集\$webresolve://tok_1',
      );
    });

    test('resolve:false 直链原样（直播 HLS/FLV 直推）', () {
      final flat = flattenWebEpisodes([
        {'name': '直播', 'url': 'https://cdn.example/live.m3u8'},
      ], (_) => null);
      expect(flat.single.url, 'https://cdn.example/live.m3u8');
    });

    test('name/url 清洗 # \$（meep:// 索引与长名不受影响）', () {
      final flat = flattenWebEpisodes([
        {'name': 'EP#1 \$特', 'url': 'meep://0', 'resolve': true},
      ], (_) => 'webresolve://t');
      expect(flat.single.name, 'EP 1 特');
      expect(flat.single.name.contains('#'), isFalse);
      expect(flat.single.name.contains(r'$'), isFalse);
    });

    test('非法条目跳过（name 空 / 直链空 / resolver 返回 null）', () {
      final flat = flattenWebEpisodes([
        {'name': '', 'url': 'x', 'resolve': true},
        {'name': 'a', 'url': 'x', 'resolve': true}, // resolver 返回 null → 跳过
        {'name': 'b', 'url': ''}, // 直链空 url → 跳过
        {'name': 'c', 'url': 'y', 'resolve': true},
      ], (ep) => ep['name'] == 'c' ? 'webresolve://tok' : null);
      expect(flat, hasLength(1));
      expect(flat.single.name, 'c');
      expect(flat.single.url, 'webresolve://tok');
    });
  });

  group('isDashPlayUrl / isDashFormat', () {
    test('.mpd 后缀命中（data: 落盘改写后恒此形态）', () {
      expect(
        isDashPlayUrl(
          'http://127.0.0.1:9978/file/storage/emulated/0/cmplayer pro/.cache/web/1.mpd',
        ),
        isTrue,
      );
      expect(isDashPlayUrl('http://x/live.m3u8'), isFalse);
      expect(isDashPlayUrl('http://x/video.mp4'), isFalse);
    });
    test('format 字段判定', () {
      expect(isDashFormat('application/dash+xml'), isTrue);
      expect(isDashFormat('DASH'), isTrue);
      expect(isDashFormat('application/x-mpegURL'), isFalse);
      expect(isDashFormat(null), isFalse);
    });
  });

  group('WebDataUrl.tryParse（data: URL 解析）', () {
    test('base64 形态解析（MPD 内联场景）', () {
      // 'hello' -> aGVsbG8=
      final r = WebDataUrl.tryParse('data:application/dash+xml;base64,aGVsbG8=');
      expect(r, isNotNull);
      expect(r!.mime, 'application/dash+xml');
      expect(r.ext, 'mpd');
      expect(r.bytes, 'hello'.codeUnits);
    });
    test('非法 base64 容错返回 null', () {
      expect(WebDataUrl.tryParse('data:text/plain;base64,!!!!'), isNull);
    });
    test('非 base64 data: 返回 null', () {
      expect(WebDataUrl.tryParse('data:text/plain,hello'), isNull);
    });
    test('非 data: URL 返回 null', () {
      expect(WebDataUrl.tryParse('https://example.com/x.mpd'), isNull);
    });
  });

  group('DsBridge.proxyHeaderedUrls（headers 经 /webResource 代理注入）', () {
    setUp(() {
      // resUrl 依赖网关端口（未启动时原样透传）——测试注入再还原
      LocalGatewayPort.value = 9978;
    });
    tearDown(() {
      LocalGatewayPort.value = null;
    });

    test('带 headers 直链统一包 /webResource（fm 形态）', () {
      final out = DsBridge.proxyHeaderedUrls(
        '1080P\$https://cdn.example/v.m3u8#720P\$https://cdn.example/v2.m3u8',
        {
          'User-Agent': 'UA',
          'Referer': 'https://www.bilibili.com/',
        },
      );
      final eps = out.split('#');
      expect(eps, hasLength(2));
      expect(
        eps[0].startsWith('1080P\$http://127.0.0.1:'),
        isTrue,
        reason: eps[0],
      );
      expect(eps[0].contains('/webResource?url='), isTrue);
      expect(
        eps[0].contains(Uri.encodeComponent('https://cdn.example/v.m3u8')),
        isTrue,
      );
      expect(eps[0].contains('headers='), isTrue);
    });

    test('无 headers 原样 / 已代理 URL 与 127.0.0.1 跳过 / 哨兵跳过', () {
      const gw = '1080P\$http://127.0.0.1:9978/webResource?url=x&headers=y';
      expect(DsBridge.proxyHeaderedUrls(gw, {'Referer': 'https://x/'}), gw);
      expect(
        DsBridge.proxyHeaderedUrls('01\$webresolve://tok', {
          'Referer': 'https://x/',
        }),
        '01\$webresolve://tok',
      );
      const bare = '01\$https://cdn.example/a.mp4';
      expect(DsBridge.proxyHeaderedUrls(bare, null), bare);
      expect(DsBridge.proxyHeaderedUrls(bare, const {}), bare);
    });
  });

  group('ds.js 触点完整性（§14 fm 兼容层矩阵锁）', () {
    final js = dsJsSource({
      'version': '9.9.9',
      'isTv': false,
      'gwPort': 9978,
      'theme': {'primary': '#FF512F', 'isDark': false},
      'safeInsets': {'top': 34},
    });

    test('全局对象同步定义（head polyfill 探测点）', () {
      expect(js.contains('window.fm = fm'), isTrue);
      expect(js.contains('window.fongmiBridge = fm'), isTrue);
      expect(
        js.contains(
            "window.fongmiClient = { isLeanback: !!ENV.isTv, mode: ENV.isTv ? 'leanback' : 'mobile' };"),
        isTrue,
      );
    });

    test('fm 方法矩阵（req/cache/res/play/vodInline/ui.setChrome）', () {
      expect(js.contains("callHandler('dsBridge'"), isTrue);
      expect(js.contains('vodInline: function(spec)'), isTrue);
      expect(js.contains("setChrome: function(cfg)"), isTrue);
      // setChrome 必须 resolve（标杆源 .['catch'] 调用——返回值须有 catch）
      expect(js.contains('ui: { setChrome:'), isTrue);
    });

    test('fm.res 走 /webResource 路径形态（gwUrl 探测语义）', () {
      expect(js.contains("'webResource'"), isTrue);
      expect(js.contains("'mediaProxy'"), isTrue);
    });

    test('就绪信号 + CSS 变量（§14.6）', () {
      expect(js.contains("new Event('dsready')"), isTrue);
      expect(js.contains("new Event('fmsdk')"), isTrue);
      expect(js.contains('--fm-safe-top'), isTrue);
      expect(js.contains('--fm-status-bar-height'), isTrue);
      expect(js.contains("--fm-chrome-mode', 'edge'"), isTrue);
      expect(js.contains('--fm-web-height'), isTrue);
      expect(js.contains('--ds-safe-top'), isTrue);
    });

    test('env 内联（网关端口/版本）', () {
      expect(js.contains('"gwPort":9978'), isTrue);
      expect(js.contains('"version":"9.9.9"'), isTrue);
    });

    test('dsback 钩子（cancelable Event，T4 批次消费）', () {
      expect(js.contains("new Event('dsback', { cancelable: true })"), isTrue);
    });
  });

  group('WebResolveRegistry（token 注册/摘除）', _resolveRegistryTests);

  group('WebVodRegistry 持久层（历史/收藏重启重进兜底）', () {
    setUpAll(() async {
      final temp = await Directory.systemTemp.createTemp('dsplayer_webvod_test');
      await GStorage.init(dir: temp.path);
    });
    tearDownAll(() async {
      await Hive.close();
    });

    test('put 落 webStore；内存清理后（模拟杀进程）lookup 从持久层还原', () {
      WebVodRegistry.put(
        's1',
        T4Vod(
          vodId: 'v1',
          vodName: '星河旅人',
          playFrom: '最高画质',
          playUrl: '第1集\$webresolve://tok',
        ),
      );
      // 内存命中
      expect(WebVodRegistry.lookup('s1', 'v1')?.vodName, '星河旅人');
      // 杀进程模拟：内存清空，持久层（webStore __vod__:: 前缀）兜住
      WebVodRegistry.clear();
      final restored = WebVodRegistry.lookup('s1', 'v1');
      expect(restored, isNotNull, reason: '历史重进必须能还原详情');
      expect(restored!.vodName, '星河旅人');
      expect(restored.playFrom, '最高画质');
      expect(restored.playUrl, contains('webresolve://'));
      // 未注册 id 不造数据
      expect(WebVodRegistry.lookup('s1', 'ghost'), isNull);
    });
  });
}

void _resolveRegistryTests() {
  String bare(String s) => s.substring('webresolve://'.length);
  test('detach 按 owner 摘除名下全部 token，不连坐', () {
    final o1 = Object(), o2 = Object();
    final t1 = WebResolveRegistry.registerForTest(o1, {
      'name': 'a',
      'url': 'u1',
    });
    final t2 = WebResolveRegistry.registerForTest(o2, {
      'name': 'b',
      'url': 'u2',
    });
    expect(WebResolveRegistry.lookup(bare(t1)), isNotNull);
    expect(WebResolveRegistry.lookup(bare(t2)), isNotNull);
    WebResolveRegistry.detach(o1);
    expect(WebResolveRegistry.lookup(bare(t1)), isNull, reason: 'dispose 摘除后明错');
    expect(
      WebResolveRegistry.lookup(bare(t2)),
      isNotNull,
      reason: '其他 WebView 的 token 不连坐',
    );
    WebResolveRegistry.detach(o2);
    WebResolveRegistry.clear();
  });

  group('isGatewayTarget（ds.req 网关自护，2026-10-20 桥面审计）', () {
    const own = {'127.0.0.1', '::1', 'localhost', '192.0.2.108'};

    test('回环/本机 IP + 网关端口 → 拦', () {
      expect(
        DsBridge.isGatewayTarget(
            Uri.parse('http://127.0.0.1:9978/t4.json'), 9978, own, const []),
        isTrue,
      );
      expect(
        DsBridge.isGatewayTarget(
            Uri.parse('http://localhost:9978/t4.json'), 9978, own, const []),
        isTrue,
      );
      expect(
        DsBridge.isGatewayTarget(
            Uri.parse('http://192.0.2.108:9998/remote/key/23'), 9998, own, const []),
        isTrue,
      );
    });

    test('域名重绑定形态（host 非字面量但解析到本机）→ 拦', () {
      expect(
        DsBridge.isGatewayTarget(Uri.parse('http://gw.evil.com:9978/t4.json'),
            9978, own, const ['127.0.0.1']),
        isTrue,
      );
      // 解析到外部 IP → 放行
      expect(
        DsBridge.isGatewayTarget(Uri.parse('http://api.example.com:9978/x'),
            9978, own, const ['8.8.8.8']),
        isFalse,
      );
    });

    test('端口不符（含默认端口）/网关未启动 → 放行', () {
      expect(
        DsBridge.isGatewayTarget(
            Uri.parse('http://127.0.0.1:5757/'), 9978, own, const []),
        isFalse,
        reason: '本机其它服务（drpyS 等）不受影响',
      );
      expect(
        DsBridge.isGatewayTarget(
            Uri.parse('http://127.0.0.1/t4.json'), 9978, own, const []),
        isFalse,
        reason: '无显式端口=80，必不等于网关端口',
      );
      expect(
        DsBridge.isGatewayTarget(
            Uri.parse('http://127.0.0.1:9978/t4.json'), null, own, const []),
        isFalse,
        reason: '网关未启动时无保护对象',
      );
    });

    test('外部地址 + 网关端口 → 放行（不误伤站点 API）', () {
      expect(
        DsBridge.isGatewayTarget(Uri.parse('https://api.example.com:9978/v'),
            9978, own, const ['1.2.3.4']),
        isFalse,
      );
    });
  });
  _gatewayOriginTests();
}

// ---- 网关跨源防护（2026-10-21 H-03 折中方案）----
//
// 网关绑 0.0.0.0 是产品需要（投屏/MCP/局域网代理），所以不能靠"不监听"
// 来防护。真实威胁是「局域网里有人打开恶意网页，页面 JS fetch 网关」。
// 浏览器跨源请求必带 Origin，原生客户端不带——据此分流。
void _gatewayOriginTests() {
  group('网关能力令牌（Web 源页面豁免跨源防护）', () {
    tearDown(() => LocalGatewayPort.gatewayToken = null);

    test('轮换产生新令牌且长度合理', () {
      LocalGatewayPort.rotateGatewayToken();
      final a = LocalGatewayPort.gatewayToken;
      expect(a, isNotNull);
      expect(a!.length, 32, reason: '16 字节 hex');
      LocalGatewayPort.rotateGatewayToken();
      expect(LocalGatewayPort.gatewayToken, isNot(a));
    });

    test('isTrustedToken：正确放行、错误/空/未初始化拒绝', () {
      LocalGatewayPort.gatewayToken = 'deadbeef';
      expect(LocalGatewayPort.isTrustedToken('deadbeef'), isTrue);
      expect(LocalGatewayPort.isTrustedToken('deadbeee'), isFalse);
      expect(LocalGatewayPort.isTrustedToken(''), isFalse);
      expect(LocalGatewayPort.isTrustedToken(null), isFalse);
      LocalGatewayPort.gatewayToken = null;
      expect(LocalGatewayPort.isTrustedToken('deadbeef'), isFalse,
          reason: '网关未启动（无令牌）时必须拒绝');
    });

    test('★ 回归守卫：Web 源页面的 resUrl 必须带 _gwTok', () {
      // 这条防的是「加了跨源防护导致 Web 源播放全挂」——Web 源页面在页面上
      // 下文直接请求 /webResource，会带源站 Origin，只能靠令牌豁免。
      LocalGatewayPort.value = 9978;
      LocalGatewayPort.rotateGatewayToken();
      final gwUrl = DsBridge.resUrl('https://cdn.example.com/a.m3u8',
          fmShape: true);
      expect(gwUrl, contains('_gwTok='));
      expect(gwUrl, contains(LocalGatewayPort.gatewayToken!),
          reason: 'URL 里的令牌必须是当前有效令牌');
      expect(gwUrl, contains('/webResource'));
      LocalGatewayPort.value = null;
    });

    test('网关未启动时 resUrl 原样返回（不拼空端口）', () {
      LocalGatewayPort.value = null;
      LocalGatewayPort.gatewayToken = null;
      const raw = 'https://cdn.example.com/a.m3u8';
      expect(DsBridge.resUrl(raw, fmShape: true), raw);
    });
  });

  group('网关跨源判定（isOriginAllowed）', () {
    bool ok(String? origin, {String? host = '192.168.1.5:9978',
      bool loopback = false}) =>
        LocalGateway.isOriginAllowed(
          origin: origin, hostHeader: host, fromLoopback: loopback);

    test('无 Origin（原生播放器/curl/局域网播放器）→ 放行', () {
      expect(ok(null), isTrue);
      expect(ok(''), isTrue);
    });

    test('Origin=null（file:// 页面）→ 拒绝', () {
      // 这是浏览器里成本最低的攻击形态：本地 html 文件 fetch 网关
      expect(ok('null'), isFalse);
    });

    test('同源（网关自己的遥控页 POST /remote/key）→ 放行', () {
      expect(ok('http://192.168.1.5:9978', host: '192.168.1.5:9978'), isTrue);
    });

    test('跨源网页 → 拒绝', () {
      expect(ok('https://evil.example.com'), isFalse);
      expect(ok('http://attacker.test', host: '192.168.1.5:9978'), isFalse);
    });

    test('回环页面访问回环网关 → 放行（本机调试）', () {
      expect(ok('http://127.0.0.1:9978', host: '127.0.0.1:9978',
          loopback: true), isTrue);
      expect(ok('http://localhost:9978', host: '127.0.0.1:9978',
          loopback: true), isTrue);
    });

    test('非回环来源却声称回环 Origin → 拒绝（防伪造）', () {
      expect(ok('http://127.0.0.1:9978', host: '192.168.1.5:9978',
          loopback: false), isFalse);
    });

    test('畸形 Origin / 缺 Host → 拒绝（fail closed）', () {
      expect(ok('not-a-url'), isFalse);
      expect(ok('http://x', host: ''), isFalse);
      expect(ok('http://x', host: null), isFalse);
    });
  });}
