import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tvbox_core/tvbox_core.dart';

/// 同步 HTTP 诊断日志契约（2.2.34）：`_http` 日志行里的 URL 与字节数。
/// 源把失败吞了只返回空，握手到底是连不上（0）、被拒（4xx/5xx）还是回了
/// 200 但解不开，全靠这行里的状态码 + 字节数定罪。
void main() {
  group('syncHttpLogUrl（诊断日志去 query/fragment，防 token 进日志）', () {
    test('带 query 的 URL 只留 path', () {
      expect(
        syncHttpLogUrl('http://103.45.132.22:19987/app/bn/v2?token=abc&x=1'),
        'http://103.45.132.22:19987/app/bn/v2',
      );
    });

    test('带 fragment 的 URL 去掉 fragment', () {
      expect(
        syncHttpLogUrl('https://example.com/a/b#frag'),
        'https://example.com/a/b',
      );
    });

    test('无 query/fragment 的 URL 原样', () {
      expect(
        syncHttpLogUrl('http://103.45.132.22:19987/app/bn/v2'),
        'http://103.45.132.22:19987/app/bn/v2',
      );
    });

    test('query 在 fragment 之前时两者都去掉', () {
      expect(
        syncHttpLogUrl('https://example.com/a?x=1#frag'),
        'https://example.com/a',
      );
    });
  });

  group('syncHttpResponseBytes（诊断日志响应字节数，近似值）', () {
    test('bytes 模式取 List 长度', () {
      final res = SyncHttpResponse(
        content: Uint8List.fromList([1, 2, 3, 4]),
        status: 200,
      );
      expect(syncHttpResponseBytes(res, HttpBufferMode.bytes), 4);
    });

    test('base64 模式按编码长度折算', () {
      // 'hello'（5 字节）的 base64 是 'aGVsbG8='（8 字符）→ 8*3/4=6，
      // 含 padding 误差 1 字节，诊断够用（0 与非 0 的区分不受影响）。
      final res = SyncHttpResponse(
        content: base64Encode(utf8.encode('hello')),
        status: 200,
      );
      expect(syncHttpResponseBytes(res, HttpBufferMode.base64), 6);
    });

    test('text 模式取字符数', () {
      const res = SyncHttpResponse(content: 'hello', status: 200);
      expect(syncHttpResponseBytes(res, HttpBufferMode.text), 5);
    });

    test('空响应为 0（网络失败 status=0 时 body 为空）', () {
      const res = SyncHttpResponse(content: '', status: 0);
      expect(syncHttpResponseBytes(res, HttpBufferMode.text), 0);
      expect(syncHttpResponseBytes(res, HttpBufferMode.base64), 0);
    });
  });
}
