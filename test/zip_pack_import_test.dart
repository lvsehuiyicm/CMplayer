import 'dart:convert' show utf8;
import 'dart:typed_data' show ByteData, BytesBuilder, Endian, Uint8List;

import 'package:ds_player/services/site/zip_pack_import.dart';
import 'package:flutter_test/flutter_test.dart';

/// 组一个最小 zip（stored 法）：一条条目，可带 0x7075 附加字段。
Uint8List buildZip({
  required List<int> nameBytes,
  required int flags,
  List<int> extra = const [],
  required List<int> content,
}) {
  final b = BytesBuilder();
  void u16(int v) => b.add([v & 0xFF, (v >> 8) & 0xFF]);
  void u32(int v) =>
      b.add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
  // local header
  u32(0x04034b50);
  u16(20);
  u16(flags);
  u16(0); // method stored
  u16(0);
  u16(0);
  u32(0); // crc
  u32(content.length);
  u32(content.length);
  u16(nameBytes.length);
  u16(0);
  b
    ..add(nameBytes)
    ..add(content);
  final cdStart = b.length;
  // central directory
  u32(0x02014b50);
  u16(20);
  u16(20);
  u16(flags);
  u16(0);
  u16(0);
  u16(0);
  u32(0);
  u32(content.length);
  u32(content.length);
  u16(nameBytes.length);
  u16(extra.length);
  u16(0);
  u16(0);
  u16(0);
  u32(0);
  u32(0); // local offset
  b
    ..add(nameBytes)
    ..add(extra);
  final cdSize = b.length - cdStart;
  // EOCD
  u32(0x06054b50);
  u16(0);
  u16(0);
  u16(1);
  u16(1);
  u32(cdSize);
  u32(cdStart);
  u16(0);
  return b.toBytes();
}

void main() {
  group('decodeGbk', () {
    test('双字节查表 + ASCII 直通', () {
      // 旺 = GBK 0xCDFA → U+65FA
      final table = ByteData(4)
        ..setUint16(0, 0xCDFA, Endian.little)
        ..setUint16(2, 0x65FA, Endian.little);
      expect(decodeGbk([0xCD, 0xFA, 0x61], table), '旺a');
      expect(decodeGbk([0x81, 0x40], table), '\uFFFD');
    });
  });

  group('decodeHashU', () {
    test('#Uxxxx 解回原字，无形态原样', () {
      expect(decodeHashU('#U9177#U9177'), '酉酉');
      expect(decodeHashU('demo.json'), 'demo.json');
    });
  });

  group('decodeZipName', () {
    test('0x7075 附加字段优先于 GBK 原名', () {
      final nameBytes = [0xCD, 0xFA]; // GBK 旺
      final utf8Name = utf8.encode('韩剧');
      final extra = [
        0x75, 0x70, // tag 0x7075 小端
        (5 + utf8Name.length) & 0xFF, ((5 + utf8Name.length) >> 8) & 0xFF,
        1, 0, 0, 0, 0, // version + crc
        ...utf8Name,
      ];
      expect(decodeZipName(nameBytes, 0, extra), '韩剧');
    });

    test('UTF-8 标志走 UTF-8', () {
      expect(decodeZipName(utf8.encode('旺旺.json'), 0x800, const []),
          '旺旺.json');
    });

    test('无标志非 UTF-8 走 GBK 表', () {
      final table = ByteData(4)
        ..setUint16(0, 0xCDFA, Endian.little)
        ..setUint16(2, 0x65FA, Endian.little);
      expect(decodeZipName([0xCD, 0xFA], 0, const [], gbkTable: table), '旺');
    });
  });

  group('parseZipCentralDirectory', () {
    test('解析一条条目', () {
      final zip = buildZip(
        nameBytes: utf8.encode('pro/demo.json'),
        flags: 0x800,
        content: utf8.encode('{"sites":[]}'),
      );
      final entries = parseZipCentralDirectory(zip);
      expect(entries, hasLength(1));
      expect(entries.single.name, 'pro/demo.json');
      expect(entries.single.method, 0);
      expect(entries.single.uncompressedSize, 12);
    });

    test('非 zip 抛 ZipPackException', () {
      expect(() => parseZipCentralDirectory(Uint8List.fromList([1, 2, 3])),
          throwsA(isA<ZipPackException>()));
    });
  });

  group('pickZipConfigPath', () {
    test('优先 demo.json', () {
      expect(
        pickZipConfigPath(
            ['pro/json/a.json', 'pro/demo.json'], (_) => true),
        'pro/demo.json',
      );
    });

    test('无 demo.json 时挑最浅的像配置的 json', () {
      expect(
        pickZipConfigPath(['a/b/c.json', 'a/x.json', 'a/y.json'],
            (rel) => rel == 'a/y.json'),
        'a/y.json',
      );
      expect(pickZipConfigPath(['a/x.json'], (_) => false), isNull);
    });
  });

  group('zipPackName', () {
    test('单根目录用根目录名，多根用 zip 名', () {
      expect(zipPackName(['vox包/pro/demo.json', 'vox包/pro/jar/a.jar'], 'x'),
          'vox包');
      expect(zipPackName(['a/demo.json', 'b/x.json'], 'mypack'), 'mypack');
    });
  });
}
