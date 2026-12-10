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
  });
}
