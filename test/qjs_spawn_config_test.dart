import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart'
    show QjsSpawnConfig;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('QjsSpawnConfig 验证记账（3.0.3）', () {
    test('authHost/authHeader 经 JSON 往返不丢', () {
      const cfg = QjsSpawnConfig(
        libPath: '/lib.so',
        cacheDir: '/cache',
        proxyBaseUrl: 'http://127.0.0.1:9978',
        api: 'https://dav.example.com/js/a.js',
        authHost: 'dav.example.com',
        authHeader: 'Basic dXNlcjpwYXNz',
      );
      final back = QjsSpawnConfig.fromJson(cfg.toJson());
      expect(back.authHost, 'dav.example.com');
      expect(back.authHeader, 'Basic dXNlcjpwYXNz');
      expect(back.api, cfg.api);
    });

    test('旧 JSON 无 auth 字段时回落空串（旧会话配置兼容）', () {
      final back = QjsSpawnConfig.fromJson(const {
        'libPath': '/lib.so',
        'cacheDir': '/cache',
        'proxyBaseUrl': '',
        'api': 'https://example.com/a.js',
      });
      expect(back.authHost, '');
      expect(back.authHeader, '');
    });
  });
}
