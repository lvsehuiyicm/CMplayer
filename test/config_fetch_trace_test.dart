import 'package:ds_player/http/init.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('T4Request.configHostForTrace', () {
    test('只取 host，不带账号密码与路径', () {
      expect(
        T4Request.configHostForTrace(
          'https://dav.jianguoyun.com/dav/TVBox/api.json',
        ),
        'dav.jianguoyun.com',
      );
    });

    test('解析不出 host 时回 ?', () {
      expect(T4Request.configHostForTrace('not a url'), '?');
      expect(T4Request.configHostForTrace(''), '?');
    });
  });
}
