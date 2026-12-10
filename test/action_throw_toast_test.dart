import 'package:ds_player/services/jar_plugin/jar_spider_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('isSpiderInternalThrow', () {
    test('桥透传的 Java 异常类名打头算蜘蛛内部抛错', () {
      expect(
        isSpiderInternalThrow(
          const JarSpiderException(
            "NullPointerException: Attempt to invoke virtual method "
            "'java.lang.Class java.lang.Object.getClass()' on a null "
            'object reference',
          ),
        ),
        isTrue,
      );
      expect(
        isSpiderInternalThrow(
          const JarSpiderException('NoClassDefFoundError: com.x.Y'),
        ),
        isTrue,
      );
    });

    test('咱们自己的装载失败文案不算', () {
      expect(
        isSpiderInternalThrow(const JarSpiderException('jar 加载失败')),
        isFalse,
      );
      expect(
        isSpiderInternalThrow(const JarSpiderException('该源未配置 jar')),
        isFalse,
      );
      expect(
        isSpiderInternalThrow(const JarSpiderException('引擎调用超时')),
        isFalse,
      );
    });

    test('非 JarSpiderException 不算', () {
      expect(isSpiderInternalThrow(Exception('boom')), isFalse);
      expect(isSpiderInternalThrow('NullPointerException: x'), isFalse);
    });
  });
}
