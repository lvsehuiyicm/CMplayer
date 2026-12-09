import 'package:ds_player/services/diag/jar_exporter.dart';
import 'package:flutter_test/flutter_test.dart';

/// 导出嗷呜二阶段 jar 的契约（2.2.39，诊断取证）：
/// 文件名是启动器 dex 里写死的，导出根目录是用户被告知的固定落点，
/// 两处改了就等于改了与用户的约定，所以用常量断言钉住。
/// findDownloadedJar() 触 path_provider（平台通道），不在纯 Dart 测试里跑。
void main() {
  group('JarExporter 导出约定', () {
    test('二阶段 jar 文件名与启动器 dex 写死的名字一致', () {
      expect(JarExporter.jarFileName, 'woshinidie.jar');
    });

    test('导出根目录与日志/catLib 同根（文件管理器可见）', () {
      expect(JarExporter.sdcardDir, '/storage/emulated/0/cmplayer');
    });
  });
}
