// 轮询编排 / json 直解 / 探活行为域（T5 拆自 parser_manage_test.dart，断言零改动）。
// ignore_for_file: cascade_invocations
import 'dart:async' show Completer;
import 'dart:convert' show jsonEncode;
import 'dart:io' show HttpServer, HttpRequest, HttpStatus;

import 'package:ds_player/services/t4/parse_manager.dart';
import 'package:ds_player/services/t4/parser_service.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';

import 'common.dart';

void main() {
  setUpAll(parserTestSetup);
  setUp(parserTestReset);

  group('轮询编排（ParserPoller）', () {
    const target = 'https://v.qq.com/x/cover/abc';

    test('官源专用池空 → 回落全池正常触发解析（新平台未声明 flag 场景）', () async {
      final called = <String>[];
      final r = await ParserPoller.poll(
        parseUrl: 'https://v.ixigua.com/7xxx',
        pool: [
          // 未声明 ixigua flag 的通用解析器
          T4Parser.newId(name: '通用', url: 'https://a/', type: 0),
        ],
        platformFlag: 'ixigua',
        sniff: (url, {timeout, headers = const {}}) async {
          called.add(url);
          return 'https://hit.m3u8';
        },
      );
      expect(r, isA<ParserPollHit>());
      expect(called, hasLength(1), reason: '回落全池正常触发解析');
    });

    test('官源专用池优先：flag 声明匹配的排在未声明之前', () async {
      final called = <String>[];
      final r = await ParserPoller.poll(
        parseUrl: target,
        pool: [
          T4Parser.newId(name: '通用', url: 'https://a/', type: 0),
          T4Parser.newId(
              name: '专用', url: 'https://b/', type: 0, flags: ['qq']),
        ],
        platformFlag: 'qq',
        sniff: (url, {timeout, headers = const {}}) async {
          called.add(url);
          return 'https://hit.m3u8';
        },
      );
      expect(r, isA<ParserPollHit>());
      expect(called, hasLength(1));
      expect(called.first.startsWith('https://b/'), isTrue,
          reason: 'flag 声明匹配的专用解析器优先');
    });

    test('内置解析带全平台 flag：官源专用池非空时仍参与竞速', () async {
      // 2.2.63 回归：内置解析若空 flag，poll 在 flagged 非空时
      // 收窄候选会把它排除，播种等于没播（trace_169 场景）。
      final builtin = ParseManager.builtin77flvParser();
      expect(builtin.flags, OfficialPlatforms.presetFlags);
      final called = <String>[];
      final r = await ParserPoller.poll(
        parseUrl: 'https://www.iqiyi.com/v_abc.html',
        pool: [
          T4Parser.newId(
              name: '专用失败', url: 'https://a/', type: 0, flags: ['iqiyi']),
          builtin,
        ],
        platformFlag: 'iqiyi',
        sniff: (url, {timeout, headers = const {}}) async {
          called.add(url);
          return url.startsWith('https://jx.77flv.cc/')
              ? 'https://hit.m3u8'
              : null;
        },
      );
      expect(r, isA<ParserPollHit>());
      expect((r as ParserPollHit).parser.name, '内置解析·77flv');
      expect(called.any((u) => u.startsWith('https://jx.77flv.cc/')), isTrue,
          reason: '内置解析必须真的被试到');
    });

    test('内置解析播种：无标记时播一次，删后不复活', () async {
      await GStorage.setting.delete(SettingBoxKey.builtinParsersSeeded);
      final m = newManager();
      final seeded =
          m.parsers.where((p) => p.url.contains('77flv.cc')).toList();
      expect(seeded, hasLength(1), reason: '首次启动应播入内置解析');
      expect(seeded.first.flags, OfficialPlatforms.presetFlags);
      m.remove(seeded.first.id);
      final m2 = newManager();
      expect(m2.parsers.where((p) => p.url.contains('77flv.cc')), isEmpty,
          reason: '播种标记已落库，删除后不得复活');
    });

    test('全池为空 + 官源 → NeedConfig（禁兜底）', () async {
      final r = await ParserPoller.poll(
        parseUrl: 'https://jx/?url=x',
        pool: const [],
        platformFlag: 'qq',
      );
      expect(r, isA<ParserPollNeedConfig>());
    });

    test('官源顺序轮询：第一个失败第二个命中', () async {
      final called = <String>[];
      final r = await ParserPoller.poll(
        parseUrl: target,
        pool: [
          T4Parser.newId(name: '嗅A', url: 'https://a/', type: 0, flags: ['qq']),
          T4Parser.newId(name: '嗅B', url: 'https://b/', type: 0, flags: ['qq']),
        ],
        platformFlag: 'qq',
        sniff: (url, {timeout, headers = const {}}) async {
          called.add(url);
          return called.length == 2 ? 'https://hit.m3u8' : null;
        },
      );
      expect(r, isA<ParserPollHit>());
      final hit = r as ParserPollHit;
      expect(hit.direct.url, 'https://hit.m3u8');
      expect(hit.parser.name, '嗅B',
          reason: '命中结果携带解析器，供宿主 toast 提示');
      expect(called, hasLength(2));
    });

    test('嗅探型拼 URL 后交嗅探（含 {url} 占位）', () async {
      String? received;
      await ParserPoller.poll(
        parseUrl: target,
        pool: [
          T4Parser.newId(name: '嗅', url: 'https://jx/?u={url}', type: 0),
        ],
        sniff: (url, {timeout, headers = const {}}) async {
          received = url;
          return null;
        },
      );
      expect(
          received, 'https://jx/?u=https%3A%2F%2Fv.qq.com%2Fx%2Fcover%2Fabc');
    });

    test('官源全失败 → AllFailed（禁兜底）', () async {
      final r = await ParserPoller.poll(
        parseUrl: target,
        pool: [
          T4Parser.newId(name: '嗅', url: 'https://a/', type: 0, flags: ['qq']),
        ],
        platformFlag: 'qq',
        sniff: (url, {timeout, headers = const {}}) async => null,
      );
      expect(r, isA<ParserPollAllFailed>());
    });

    test('非官源池空 / 全失败 → Exhausted（宿主走现状兜底）', () async {
      final empty = await ParserPoller.poll(
        parseUrl: target,
        pool: const [],
      );
      expect(empty, isA<ParserPollExhausted>());
      final failed = await ParserPoller.poll(
        parseUrl: target,
        pool: [
          T4Parser.newId(name: '嗅', url: 'https://a/', type: 0),
        ],
        sniff: (url, {timeout, headers = const {}}) async => null,
      );
      expect(failed, isA<ParserPollExhausted>());
    });

    test('手选单跑：命中即回，失败不轮询（SingleFailed）', () async {
      final m = newManager();
      final a = T4Parser.newId(name: 'A', url: 'https://a/', type: 0);
      final b = T4Parser.newId(name: 'B', url: 'https://b/', type: 0);
      m.parsers.addAll([a, b]);
      var sniffCalls = 0;
      final hit = await ParserPoller.poll(
        parseUrl: target,
        pool: m.resolvePool(),
        manualId: b.id,
        sniff: (url, {timeout, headers = const {}}) async {
          sniffCalls++;
          return 'https://hit.mp4';
        },
      );
      expect(hit, isA<ParserPollHit>());
      expect(sniffCalls, 1, reason: '手选只跑选中项');
      expect((hit as ParserPollHit).direct.url, 'https://hit.mp4');
      final miss = await ParserPoller.poll(
        parseUrl: target,
        pool: m.resolvePool(),
        manualId: a.id,
        sniff: (url, {timeout, headers = const {}}) async {
          sniffCalls++;
          return null;
        },
      );
      expect(miss, isA<ParserPollSingleFailed>());
      expect(sniffCalls, 2, reason: '失败不轮询下一个');
    });

    test('手选不受官源 flag 过滤限制（明确指定语义优先）', () async {
      final m = newManager();
      final generic = T4Parser.newId(name: '通用', url: 'https://a/', type: 0);
      m.parsers.addAll([generic]);
      var sniffCalls = 0;
      final r = await ParserPoller.poll(
        parseUrl: target,
        pool: m.resolvePool(),
        platformFlag: 'qq',
        manualId: generic.id,
        sniff: (url, {timeout, headers = const {}}) async {
          sniffCalls++;
          return 'https://hit.mp4';
        },
      );
      expect(r, isA<ParserPollHit>());
      expect(sniffCalls, 1, reason: '手选的未声明 flag 解析器仍被采用');
    });

    test('嗅探挂起按注入超时截断，进下一个（15s 硬顶语义）', () async {
      final r = await ParserPoller.poll(
        parseUrl: target,
        pool: [
          T4Parser.newId(name: '挂', url: 'https://a/', type: 0),
          T4Parser.newId(name: '好', url: 'https://b/', type: 0),
        ],
        sniff: (url, {timeout, headers = const {}}) {
          if (url.startsWith('https://a/')) {
            return Completer<String?>().future; // 永不完成
          }
          return Future.value('https://ok.m3u8');
        },
        perParserTimeout: const Duration(milliseconds: 80),
      );
      expect(r, isA<ParserPollHit>());
      expect((r as ParserPollHit).direct.url, 'https://ok.m3u8');
    });

    test('嗅探抛异常按失败处理不炸编排', () async {
      final r = await ParserPoller.poll(
        parseUrl: target,
        pool: [
          T4Parser.newId(name: '炸', url: 'https://a/', type: 0),
          T4Parser.newId(name: '好', url: 'https://b/', type: 0),
        ],
        sniff: (url, {timeout, headers = const {}}) {
          if (url.startsWith('https://a/')) throw Exception('boom');
          return Future.value('https://ok.mp4');
        },
      );
      expect(r, isA<ParserPollHit>());
    });
  });

  group('json 型直解（本地 HTTP，TVBox header 透传）', () {
    late HttpServer server;
    late String base;

    setUp(() async {
      server = await HttpServer.bind('127.0.0.1', 0);
      base = 'http://127.0.0.1:${server.port}';
    });

    tearDown(() async {
      await server.close(force: true);
    });

    /// 起一个 json 解析响应：响应体/请求头回显由 [handler] 定制
    void serve(void Function(HttpRequest req) handler) {
      server.listen((req) => handler(req));
    }

    test('取 url 字段 + header 字段透传（D7）', () async {
      String? ua;
      String? referer;
      serve((req) async {
        ua = req.headers.value('user-agent');
        referer = req.headers.value('referer');
        req.response.statusCode = HttpStatus.ok;
        req.response.write(jsonEncode({
          'code': 200,
          'url': '$base/video.m3u8',
          'header': {'Referer': 'https://live.example.com', 'X-Token': 'abc'},
        }));
        await req.response.close();
      });
      final p = T4Parser.newId(
          name: '直', url: '$base/jx?url=', type: 1);
      final direct = await ParserService.tryParseWith(p, 'https://v.qq.com/x');
      expect(direct, isNotNull);
      expect(direct!.url, '$base/video.m3u8');
      expect(direct.headers['Referer'], 'https://live.example.com');
      expect(direct.headers['X-Token'], 'abc');
      // 默认请求头：桌面 Chrome UA + Referer 完整解析地址
      expect(ua, contains('Chrome/120'));
      expect(referer, '$base/jx?url=https%3A%2F%2Fv.qq.com%2Fx');
    });

    test('p.header 逐键覆盖默认头', () async {
      String? ua;
      serve((req) async {
        ua = req.headers.value('user-agent');
        req.response.write(jsonEncode({'url': '$base/v.mp4'}));
        await req.response.close();
      });
      final p = T4Parser.newId(
        name: '头',
        url: '$base/jx?url=',
        type: 1,
        header: {'User-Agent': 'MyUA/1.0'},
      );
      await ParserService.tryParseWith(p, 'https://x.com');
      expect(ua, 'MyUA/1.0');
    });

    test('无 {url} 占位尾拼 enc；{url} 占位替换', () async {
      final seen = <String>[];
      serve((req) async {
        seen.add(req.uri.toString());
        req.response.write(jsonEncode({'url': '$base/v.mp4'}));
        await req.response.close();
      });
      final plain = T4Parser.newId(name: '拼', url: '$base/p?url=', type: 1);
      final holder = T4Parser.newId(
          name: '占', url: '$base/h?u={url}&t=1', type: 1);
      await ParserService.tryParseWith(plain, 'https://a.com/b?c=1');
      await ParserService.tryParseWith(holder, 'https://a.com/b?c=1');
      expect(seen[0], '/p?url=https%3A%2F%2Fa.com%2Fb%3Fc%3D1');
      expect(seen[1], '/h?u=https%3A%2F%2Fa.com%2Fb%3Fc%3D1&t=1');
    });

    test('响应无 http 直链 → null；挂起按超时截断', () async {
      serve((req) async {
        if (req.uri.path.startsWith('/bad')) {
          req.response.write(jsonEncode({'code': 200, 'url': 'not-http'}));
        } else {
          await Future<void>.delayed(const Duration(seconds: 30));
        }
      });
      final bad = T4Parser.newId(name: '坏', url: '$base/bad?url=', type: 1);
      expect(await ParserService.tryParseWith(bad, 'https://x.com'), isNull);
      // 超时截断由编排层兜底（kParserTimeout=15s），此处用小窗口验证 Future 语义
      final hang = T4Parser.newId(name: '挂', url: '$base/hang?url=', type: 1);
      final f = ParserService.tryParseWith(hang, 'https://x.com');
      expect(
        await f.timeout(const Duration(milliseconds: 100),
            onTimeout: () => null),
        isNull,
      );
    });
  });

  group('探活（probe / probeAll，2026-09-08 一键探活裁决）', () {
    late HttpServer server;
    late String base;

    setUp(() async {
      server = await HttpServer.bind('127.0.0.1', 0);
      base = 'http://127.0.0.1:${server.port}';
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('probe：2xx 存活，非 2xx/异常/超时均失败', () async {
      server.listen((req) async {
        if (req.uri.path.startsWith('/ok')) {
          req.response.statusCode = 200;
          await req.response.close();
        } else if (req.uri.path.startsWith('/bad')) {
          req.response.statusCode = 404;
          await req.response.close();
        } else {
          await Future<void>.delayed(const Duration(seconds: 30));
        }
      });
      const t = Duration(milliseconds: 400);
      expect(
          await ParserService.probe(
              T4Parser.newId(name: 'a', url: '$base/ok?url=', type: 1),
              timeout: t),
          isTrue);
      expect(
          await ParserService.probe(
              T4Parser.newId(name: 'b', url: '$base/bad?url=', type: 1),
              timeout: t),
          isFalse,
          reason: '非 2xx = 失败');
      expect(
          await ParserService.probe(
              T4Parser.newId(name: 'c', url: '$base/hang?url=', type: 1),
              timeout: t),
          isFalse,
          reason: '挂起按注入超时截断');
      // 非法 URL 直接失败不抛错
      expect(
          await ParserService.probe(
              T4Parser.newId(name: 'd', url: '::::', type: 1), timeout: t),
          isFalse);
    });

    test('probeAll：失败项停用（用户置 false、源配置进停用集），'
        '探活通过但手动停用的不被误开启', () async {
      final m = newManager();
      server.listen((req) async {
        if (req.uri.path.startsWith('/ok')) {
          await req.response.close(); // 默认 200
        } else {
          req.response.statusCode = 500;
          await req.response.close();
        }
      });
      m.add(T4Parser.newId(name: 'u_ok', url: '$base/ok1?url=', type: 1));
      m.add(T4Parser.newId(name: 'u_bad', url: '$base/dead1?url=', type: 1));
      ParseManager.storeProfileParses('prof_p', [
        {'name': 'p_ok', 'url': '$base/ok2?url=', 'type': 1},
        {'name': 'p_bad', 'url': '$base/dead2?url=', 'type': 1},
      ]);
      GStorage.site.put('activeProfileId', 'prof_p');
      m.applyProfileParses('prof_p');
      // 用户手动停用一条探活会通过的源配置项
      m.toggleProfileParser('prof_p', 'pc_$base/ok2?url=');

      final (total, disabled) = await m.probeAll(
        timeout: const Duration(milliseconds: 800),
      );
      expect(total, 4);
      expect(disabled, 2, reason: 'u_bad 与 p_bad 探活失败被停用');
      expect(m.parsers.firstWhere((p) => p.name == 'u_ok').enabled, isTrue);
      expect(m.parsers.firstWhere((p) => p.name == 'u_bad').enabled, isFalse);
      // p_ok：探活通过但手动停用记忆不被清除（只加不减）
      expect(
          m.profileParses.firstWhere((p) => p.name == 'p_ok').enabled,
          isFalse);
      expect(
          m.profileParses.firstWhere((p) => p.name == 'p_bad').enabled,
          isFalse);
      // 停用结果落库：重建服务后仍在
      final m2 = newManager();
      expect(m2.parsers.firstWhere((p) => p.name == 'u_bad').enabled,
          isFalse);
      expect(
          m2.profileParses.firstWhere((p) => p.name == 'p_bad').enabled,
          isFalse);
    });

    test('probeOne：失败直接停用并落库', () async {
      final m = newManager();
      server.listen((req) async {
        req.response.statusCode = 503;
        await req.response.close();
      });
      final p = T4Parser.newId(name: 'solo', url: '$base/x?url=', type: 1);
      m.add(p);
      expect(await m.probeOne(p, timeout: const Duration(milliseconds: 400)),
          isFalse);
      expect(m.parsers.first.enabled, isFalse);
    });

    test('全部启用/停用对源配置解析器同样生效，且落库', () {
      GStorage.site.put('activeProfileId', 'prof_s');
      final m = newManager();
      ParseManager.storeProfileParses('prof_s', [
        {'name': 'a', 'url': 'https://a/?url=', 'type': 1},
        {'name': 'b', 'url': 'https://b/?url=', 'type': 1},
      ]);
      m.applyProfileParses('prof_s');
      m.add(T4Parser.newId(name: 'u', url: 'https://u/?url=', type: 1));

      m.setAllEnabled(false);
      expect(m.parsers.every((p) => !p.enabled), isTrue);
      expect(m.profileParses.every((p) => !p.enabled), isTrue);
      expect(m.resolvePool(), isEmpty);
      // 落库：重建服务（模拟重启）后仍全停用
      final m2 = newManager();
      expect(m2.parsers.every((p) => !p.enabled), isTrue);
      expect(m2.profileParses.every((p) => !p.enabled), isTrue);

      m2.setAllEnabled(true);
      expect(m2.parsers.every((p) => p.enabled), isTrue);
      expect(m2.profileParses.every((p) => p.enabled), isTrue);
      expect(m2.resolvePool(), hasLength(3));
      GStorage.site.delete('activeProfileId');
    });
  });
}
