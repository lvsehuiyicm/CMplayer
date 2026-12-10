/// zip 本地包导入（2.2.57）：选 zip → 按原目录结构解到应用
/// 私有目录 packs/<包名>/ → 找到配置文件登记为本地包接口。
///
/// 文件名解码顺序（VOX 包实锤，2026-12-09 核实）：zip 条目名
/// 原始字节常为 GBK 且未置 UTF-8 标志，但带 Info-ZIP Unicode
/// Path 附加字段（0x7075）存正确 UTF-8 名；系统 unzip 把名字
/// 写成 `#Uxxxx` 字面量才造成「文件对不上」的假象。解码：
/// 0x7075 → UTF-8 标志 → UTF-8 严格试解 → GBK 表 → `#Uxxxx`
/// 字面量解码兜底。
library;

import 'dart:convert' show utf8;
import 'dart:io' show Directory, File, ZLibCodec;
import 'dart:typed_data' show ByteData, Endian, Uint8List;

import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart'
    show getApplicationSupportDirectory;

/// zip 导入失败（message 直接给用户看）。
class ZipPackException implements Exception {
  final String message;
  const ZipPackException(this.message);
  @override
  String toString() => message;
}

/// 一条 zip 条目（中央目录解析结果）。
class ZipEntryInfo {
  final String name;
  final int method;
  final int compressedSize;
  final int uncompressedSize;
  final int localOffset;
  const ZipEntryInfo({
    required this.name,
    required this.method,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localOffset,
  });
  bool get isDirectory => name.endsWith('/');
}

/// GBK 双字节解码（纯函数，契约测试覆盖）：[table] 为
/// gbk_table.bin 内容（小端 uint16 对：GBK 码, Unicode 码点，
/// 按 GBK 码升序）。ASCII 直通，0x80→€，查不到换 U+FFFD。
String decodeGbk(List<int> bytes, ByteData table) {
  final out = StringBuffer();
  var i = 0;
  while (i < bytes.length) {
    final b = bytes[i];
    if (b < 0x80) {
      out.writeCharCode(b);
      i++;
      continue;
    }
    if (b == 0x80) {
      out.writeCharCode(0x20AC);
      i++;
      continue;
    }
    if (i + 1 >= bytes.length) {
      out.writeCharCode(0xFFFD);
      break;
    }
    final code = (b << 8) | bytes[i + 1];
    final uni = _gbkLookup(table, code);
    out.writeCharCode(uni ?? 0xFFFD);
    i += 2;
  }
  return out.toString();
}

int? _gbkLookup(ByteData table, int code) {
  var lo = 0;
  var hi = table.lengthInBytes ~/ 4 - 1;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    final c = table.getUint16(mid * 4, Endian.little);
    if (c == code) return table.getUint16(mid * 4 + 2, Endian.little);
    if (c < code) {
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return null;
}

/// `#Uxxxx` 字面量解码（纯函数，契约测试覆盖）：部分解压工具
/// 把非 ASCII 文件名写成 `#U9177` 形式；路径段里出现该形态
/// 时解回原字。无此形态原样返回。
String decodeHashU(String name) {
  if (!name.contains('#U')) return name;
  return name.replaceAllMapped(RegExp(r'#U([0-9A-Fa-f]{4})'), (m) {
    final cp = int.tryParse(m.group(1)!, radix: 16);
    return cp == null ? m.group(0)! : String.fromCharCode(cp);
  });
}

/// zip 条目名解码（纯函数，契约测试覆盖）：0x7075 附加字段
/// （版本 1 字节 + 原名 CRC32 4 字节 + UTF-8 名）优先；其次
/// 通用标志 bit11 的 UTF-8；再 UTF-8 严格试解；最后 GBK 表。
/// [gbkTable] 为 null 时 GBK 步跳过（回落 UTF-8 宽容解码）。
String decodeZipName(
  List<int> nameBytes,
  int flags,
  List<int> extra, {
  ByteData? gbkTable,
}) {
  var j = 0;
  while (j + 4 <= extra.length) {
    final tag = extra[j] | (extra[j + 1] << 8);
    final len = extra[j + 2] | (extra[j + 3] << 8);
    if (tag == 0x7075 && len > 5 && j + 4 + len <= extra.length) {
      try {
        return decodeHashU(utf8.decode(extra.sublist(j + 9, j + 4 + len)));
      } catch (_) {
        // 附加字段损坏则继续走常规解码
      }
    }
    j += 4 + len;
  }
  if (flags & 0x800 != 0) {
    return decodeHashU(utf8.decode(nameBytes, allowMalformed: true));
  }
  try {
    return decodeHashU(utf8.decode(nameBytes));
  } catch (_) {
    // 非 UTF-8 字节：GBK
  }
  if (gbkTable != null) return decodeHashU(decodeGbk(nameBytes, gbkTable));
  return decodeHashU(utf8.decode(nameBytes, allowMalformed: true));
}

/// 解析 zip 中央目录（纯函数，契约测试覆盖）。找不到结束记录
/// 或中央目录损坏抛 [ZipPackException]。
List<ZipEntryInfo> parseZipCentralDirectory(
  Uint8List bytes, {
  ByteData? gbkTable,
}) {
  final data = ByteData.sublistView(bytes);
  var eocd = -1;
  final minPos = bytes.length > 65557 ? bytes.length - 65557 : 0;
  for (var i = bytes.length - 22; i >= minPos; i--) {
    if (data.getUint32(i, Endian.little) == 0x06054b50) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) throw const ZipPackException('这个文件不是 zip 包');
  final count = data.getUint16(eocd + 10, Endian.little);
  var pos = data.getUint32(eocd + 16, Endian.little);
  final entries = <ZipEntryInfo>[];
  for (var n = 0; n < count; n++) {
    if (pos + 46 > bytes.length ||
        data.getUint32(pos, Endian.little) != 0x02014b50) {
      throw const ZipPackException('zip 包目录损坏，换一个包再试');
    }
    final flags = data.getUint16(pos + 8, Endian.little);
    final method = data.getUint16(pos + 10, Endian.little);
    final compSize = data.getUint32(pos + 20, Endian.little);
    final uncompSize = data.getUint32(pos + 24, Endian.little);
    final nameLen = data.getUint16(pos + 28, Endian.little);
    final extraLen = data.getUint16(pos + 30, Endian.little);
    final commentLen = data.getUint16(pos + 32, Endian.little);
    final localOffset = data.getUint32(pos + 42, Endian.little);
    final nameBytes = bytes.sublist(pos + 46, pos + 46 + nameLen);
    final extra =
        bytes.sublist(pos + 46 + nameLen, pos + 46 + nameLen + extraLen);
    entries.add(ZipEntryInfo(
      name: decodeZipName(nameBytes, flags, extra, gbkTable: gbkTable),
      method: method,
      compressedSize: compSize,
      uncompressedSize: uncompSize,
      localOffset: localOffset,
    ));
    pos += 46 + nameLen + extraLen + commentLen;
  }
  return entries;
}

/// 在解出的相对路径里挑配置文件（纯函数，契约测试覆盖）：
/// 先认 demo.json（同名取最浅）；否则最浅的、内容像配置
/// （[looksLikeConfig] 为真）的 .json。挑不到返回 null。
String? pickZipConfigPath(
  List<String> relPaths,
  bool Function(String relPath) looksLikeConfig,
) {
  int depth(String path) => path.split('/').length;
  final jsons = relPaths
      .where((e) => e.toLowerCase().endsWith('.json'))
      .toList()
    ..sort((a, b) {
      final d = depth(a).compareTo(depth(b));
      return d != 0 ? d : a.compareTo(b);
    });
  for (final e in jsons) {
    if (e.split('/').last.toLowerCase() == 'demo.json') return e;
  }
  for (final e in jsons) {
    if (looksLikeConfig(e)) return e;
  }
  return null;
}

/// 包名推导（纯函数，契约测试覆盖）：全部条目同属一个根目录
/// 时用根目录名；否则用 zip 文件名（去扩展名）。
String zipPackName(List<String> relPaths, String zipStem) {
  String? root;
  for (final e in relPaths) {
    final first = e.split('/').first;
    if (first.isEmpty) continue;
    if (root == null) {
      root = first;
    } else if (root != first) {
      return zipStem;
    }
  }
  return (root == null || root.isEmpty) ? zipStem : root;
}

String _sanitizeDirName(String name) {
  final cleaned = name.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_').trim();
  return cleaned.isEmpty ? 'pack' : cleaned;
}

/// 导入 zip 本地包：解到应用私有目录 packs/<包名>/，返回
/// (包名, 配置文件绝对路径)。失败抛 [ZipPackException]。
Future<({String name, String configPath})> importZipPack(
    String zipPath) async {
  final zipFile = File(zipPath);
  if (!zipFile.existsSync()) {
    throw const ZipPackException('找不到这个 zip 文件');
  }
  final bytes = await zipFile.readAsBytes();
  ByteData? gbkTable;
  try {
    final raw = await rootBundle.load('assets/gbk_table.bin');
    gbkTable = raw;
  } catch (_) {
    // 表缺失时 GBK 名回落宽容解码，不阻断导入
  }
  final entries = parseZipCentralDirectory(bytes, gbkTable: gbkTable);
  if (entries.length > 5000) {
    throw const ZipPackException('这个包文件太多，不像是源包');
  }
  var totalUncomp = 0;
  for (final e in entries) {
    totalUncomp += e.uncompressedSize;
  }
  if (totalUncomp > 200 * 1024 * 1024) {
    throw const ZipPackException('这个包太大了，不像是源包');
  }
  final relPaths = [
    for (final e in entries)
      if (!e.isDirectory) e.name.replaceAll('\\', '/'),
  ];
  final name = zipPackName(relPaths, p.basenameWithoutExtension(zipPath));
  final support = await getApplicationSupportDirectory();
  final dest = Directory(p.join(support.path, 'packs', _sanitizeDirName(name)));
  if (dest.existsSync()) await dest.delete(recursive: true);
  await dest.create(recursive: true);

  final data = ByteData.sublistView(bytes);
  final extracted = <String>[];
  for (final e in entries) {
    if (e.isDirectory) continue;
    final rel = e.name.replaceAll('\\', '/');
    final segs = rel.split('/').where((s) => s.isNotEmpty && s != '.').toList();
    if (segs.isEmpty || segs.contains('..')) continue;
    final outPath = p.joinAll([dest.path, ...segs]);
    final off = e.localOffset;
    if (off + 30 > bytes.length ||
        data.getUint32(off, Endian.little) != 0x04034b50) {
      continue;
    }
    final lNameLen = data.getUint16(off + 26, Endian.little);
    final lExtraLen = data.getUint16(off + 28, Endian.little);
    final start = off + 30 + lNameLen + lExtraLen;
    final end = start + e.compressedSize;
    if (end > bytes.length) continue;
    final comp = bytes.sublist(start, end);
    final List<int> content;
    if (e.method == 0) {
      content = comp;
    } else if (e.method == 8) {
      content = ZLibCodec(raw: true).decode(comp);
    } else {
      continue;
    }
    final outFile = File(outPath);
    await outFile.parent.create(recursive: true);
    await outFile.writeAsBytes(content);
    extracted.add(segs.join('/'));
  }
  if (extracted.isEmpty) {
    throw const ZipPackException('包里没有能解出来的文件');
  }
  final configRel = pickZipConfigPath(extracted, (rel) {
    try {
      final text = File(p.joinAll([dest.path, ...rel.split('/')]))
          .readAsStringSync();
      return text.contains('"sites"');
    } catch (_) {
      return false;
    }
  });
  if (configRel == null) {
    throw const ZipPackException('包里没找到配置文件（demo.json）');
  }
  return (
    name: name,
    configPath: p.joinAll([dest.path, ...configRel.split('/')]),
  );
}
