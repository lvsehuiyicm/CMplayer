import 'package:ds_player/http/init.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('T4Request.withBasicAuthForTest', () {
    test('无 userinfo 原样返回', () {
      final r = T4Request.withBasicAuthForTest(
        'https://dav.jianguoyun.com/dav/TVBox/api.json',
      );
      expect(r.url, 'https://dav.jianguoyun.com/dav/TVBox/api.json');
      expect(r.headers, null);
    });

    test('带账号密码拆成 Basic 头并摘掉 userinfo', () {
      final r = T4Request.withBasicAuthForTest(
        'https://user%40qq.com:p%40ss@dav.jianguoyun.com/dav/TVBox/api.json',
      );
      expect(r.url, 'https://dav.jianguoyun.com/dav/TVBox/api.json');
      // user@qq.com:p@ss 的 base64
      expect(
        r.headers?['authorization'],
        'Basic dXNlckBxcS5jb206cEBzcw==',
      );
    });

    test('只有用户名没有密码', () {
      final r = T4Request.withBasicAuthForTest('https://user@host/a.json');
      expect(r.url, 'https://host/a.json');
      expect(r.headers?['authorization'], 'Basic dXNlcjo=');
    });

    test('非法 URL 原样返回', () {
      final r = T4Request.withBasicAuthForTest('不是地址');
      expect(r.url, '不是地址');
      expect(r.headers, null);
    });

    test('账号是邮箱（裸 @）按最后一个 @ 拆', () {
      // xu 坚果云地址形态：https://邮箱:应用密码@dav.jianguoyun.com/
      // Uri.tryParse 对这种地址返回 null（端口段非法），旧实现
      // 带不上验证头、主机名也解析不出（trace_127 实锤）。
      final r = T4Request.withBasicAuthForTest(
        'https://user@qq.com:afy7xczd@dav.jianguoyun.com/',
      );
      expect(r.url, 'https://dav.jianguoyun.com/');
      // user@qq.com:afy7xczd 的 base64
      expect(
        r.headers?['authorization'],
        'Basic dXNlckBxcS5jb206YWZ5N3hjemQ=',
      );
    });

    test('裸 @ 且密码含冒号：只按第一个冒号分账号密码', () {
      final r = T4Request.withBasicAuthForTest(
        'https://user@qq.com:p:a:ss@dav.jianguoyun.com/dav/api.json',
      );
      expect(r.url, 'https://dav.jianguoyun.com/dav/api.json');
      // user@qq.com:p:a:ss 的 base64
      expect(
        r.headers?['authorization'],
        'Basic dXNlckBxcS5jb206cDphOnNz',
      );
    });
  });
}
