import 'package:flutter_test/flutter_test.dart';

import 'package:ds_player/common/t4_image.dart';

/// 2.2.59 字块图：取字与取色口径（xu 2026-12-10 定，照 OK影视样子）。
void main() {
  group('CharTile.charOf', () {
    test('中文名取第一个汉字', () {
      expect(CharTile.charOf('悬浮球'), '悬');
      expect(CharTile.charOf('界面主题'), '界');
    });

    test('跳过 emoji/符号前缀取第一个有效字', () {
      expect(CharTile.charOf('😊配置┃[设置]'), '配');
      expect(CharTile.charOf('🐶旺旺┃[XBPQ]'), '旺');
    });

    test('英文名取首字母大写', () {
      expect(CharTile.charOf('avatar'), 'A');
      expect(CharTile.charOf('123社区'), '1');
    });

    test('无有效字回落影', () {
      expect(CharTile.charOf(''), '影');
      expect(CharTile.charOf('┃[]'), '影');
    });
  });

  group('CharTile.colorOf', () {
    test('同名同色（稳定取色）', () {
      expect(CharTile.colorOf('悬浮球'), CharTile.colorOf('悬浮球'));
      expect(CharTile.palette.contains(CharTile.colorOf('界面主题')), isTrue);
    });
  });
}
