import 'dart:convert' show utf8;
import 'dart:typed_data' show Uint8List;

import 'package:archive/archive.dart' show Archive, ArchiveFile, ZipDecoder;
import 'package:ds_player/services/book/local_book_parse.dart';
import 'package:path/path.dart' as p;

/// EPUB 本地导入解析：container.xml 定位 OPF → metadata（书名/作者/
/// 封面）+ manifest + spine 顺序逐章 XHTML 转纯文本，章节名优先取
/// nav/ncx 目录，其次章内 title/h1。DRM 加密（META-INF/encryption.xml
/// 且正文不可读）与损坏包抛中文异常，调用方 toast。
abstract final class EpubImport {
  /// 解析 epub 字节。fallbackTitle = 文件名（OPF 无 dc:title 时用）
  static ParsedLocalBook parse(List<int> bytes, {required String fallbackTitle}) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      throw const LocalBookParseException('不是有效的 epub 文件（解压失败）');
    }
    final files = <String, ArchiveFile>{};
    for (final f in archive) {
      if (!f.isFile) continue;
      files[_normalize(f.name)] = f;
    }
    if (files.isEmpty) {
      throw const LocalBookParseException('epub 里没有文件');
    }
    final opfPath = _findOpfPath(files);
    final opf = _readText(files[opfPath]);
    if (opf == null) {
      throw const LocalBookParseException('epub 缺少 OPF 目录文件，无法导入');
    }
    final opfDir = p.posix.dirname(opfPath);

    final title = xmlElementText(opf, 'title');
    final author = xmlElementText(opf, 'creator');

    // manifest: id → (href, media-type, properties)
    final manifest = <String, ({String href, String type, String props})>{};
    for (final m in RegExp(r'<item\b[^>]*>', caseSensitive: false)
        .allMatches(opf)) {
      final tag = m.group(0)!;
      final id = xmlAttr(tag, 'id') ?? '';
      final href = xmlAttr(tag, 'href') ?? '';
      if (id.isEmpty || href.isEmpty) continue;
      manifest[id] = (
        href: href,
        type: xmlAttr(tag, 'media-type') ?? '',
        props: xmlAttr(tag, 'properties') ?? '',
      );
    }
    // spine: idref 顺序 = 阅读顺序；toc 属性指向 ncx
    final spineIds = <String>[];
    var ncxId = '';
    final spineTag =
        RegExp(r'<spine\b[^>]*>', caseSensitive: false).firstMatch(opf);
    if (spineTag != null) {
      ncxId = xmlAttr(spineTag.group(0)!, 'toc') ?? '';
    }
    for (final m in RegExp(r'<itemref\b[^>]*>', caseSensitive: false)
        .allMatches(opf)) {
      final idref = xmlAttr(m.group(0)!, 'idref') ?? '';
      if (idref.isNotEmpty) spineIds.add(idref);
    }
    if (spineIds.isEmpty) {
      throw const LocalBookParseException('epub 没有章节目录（spine 为空）');
    }

    // 目录名表：nav（epub3）优先，ncx（epub2）兜底；key = 包内路径
    final tocNames = <String, String>{};
    for (final item in manifest.values) {
      if (!item.props.split(RegExp(r'\s+')).contains('nav')) continue;
      final navPath = _resolve(opfDir, item.href);
      final nav = _readText(files[navPath]);
      if (nav != null) _parseNav(nav, p.posix.dirname(navPath), tocNames);
    }
    if (tocNames.isEmpty && ncxId.isNotEmpty && manifest[ncxId] != null) {
      final ncxPath = _resolve(opfDir, manifest[ncxId]!.href);
      final ncx = _readText(files[ncxPath]);
      if (ncx != null) _parseNcx(ncx, p.posix.dirname(ncxPath), tocNames);
    }

    final chapters = <({String title, String content})>[];
    for (final id in spineIds) {
      final item = manifest[id];
      if (item == null) continue;
      if (!item.type.contains('html') && !item.type.contains('xml')) continue;
      final path = _resolve(opfDir, item.href);
      final html = _readText(files[path]);
      if (html == null) continue;
      final text = htmlToPlainText(html);
      if (text.trim().isEmpty) continue;
      var name = tocNames[path] ?? '';
      if (name.isEmpty) name = htmlChapterTitle(html);
      if (name.isEmpty) name = '第 ${chapters.length + 1} 章';
      chapters.add((title: name, content: text));
    }
    if (chapters.isEmpty) {
      final encrypted = files.keys
          .any((k) => k.toLowerCase() == 'meta-inf/encryption.xml');
      throw LocalBookParseException(
        encrypted ? '该 epub 有 DRM 加密，无法导入' : 'epub 里没有可读的章节正文',
      );
    }

    final cover = _findCover(opf, manifest, opfDir, files);
    return ParsedLocalBook(
      title: title.isEmpty ? fallbackTitle : title,
      author: author,
      chapters: chapters,
      coverBytes: cover?.bytes,
      coverExt: cover?.ext ?? 'jpg',
    );
  }

  static String _normalize(String name) =>
      name.replaceAll('\\', '/').replaceFirst(RegExp(r'^\./'), '');

  /// container.xml 的 rootfile full-path；缺失时包内找第一个 .opf
  static String _findOpfPath(Map<String, ArchiveFile> files) {
    final container = _readText(files['META-INF/container.xml'] ??
        files['meta-inf/container.xml']);
    if (container != null) {
      for (final m in RegExp(r'<rootfile\b[^>]*>', caseSensitive: false)
          .allMatches(container)) {
        final full = xmlAttr(m.group(0)!, 'full-path') ?? '';
        if (full.isNotEmpty && files.containsKey(_normalize(full))) {
          return _normalize(full);
        }
      }
    }
    for (final name in files.keys) {
      if (name.toLowerCase().endsWith('.opf')) return name;
    }
    return '';
  }

  /// href（可能带 #fragment、百分号编码）→ 包内规范路径
  static String _resolve(String baseDir, String href) {
    var h = href.split('#').first;
    try {
      h = Uri.decodeComponent(h);
    } catch (_) {}
    final joined = (baseDir == '.' || baseDir.isEmpty) ? h : '$baseDir/$h';
    return p.posix.normalize(joined).replaceFirst(RegExp(r'^\./'), '');
  }

  static String? _readText(ArchiveFile? file) {
    if (file == null) return null;
    try {
      return utf8.decode(file.content as List<int>, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  /// epub3 nav：a 标签 href → 链接文本
  static void _parseNav(String nav, String navDir, Map<String, String> out) {
    final re = RegExp(
      r'<a\b[^>]*href\s*=\s*(?:"([^"]*)"|' "'([^']*)'" r')[^>]*>(.*?)</a\s*>',
      caseSensitive: false,
      dotAll: true,
    );
    for (final m in re.allMatches(nav)) {
      final href = m.group(1) ?? m.group(2) ?? '';
      final name = stripHtmlTags(m.group(3)!);
      if (href.isEmpty || name.isEmpty) continue;
      out.putIfAbsent(_resolve(navDir, href), () => name);
    }
  }

  /// epub2 ncx：navPoint 内 text + content src 配对
  static void _parseNcx(String ncx, String ncxDir, Map<String, String> out) {
    final pointRe = RegExp(
      r'<navPoint\b[^>]*>(.*?)</navPoint\s*>',
      caseSensitive: false,
      dotAll: true,
    );
    for (final m in pointRe.allMatches(ncx)) {
      final body = m.group(1)!;
      final name = xmlElementText(body, 'text');
      final srcTag =
          RegExp(r'<content\b[^>]*>', caseSensitive: false).firstMatch(body);
      final src =
          srcTag == null ? '' : (xmlAttr(srcTag.group(0)!, 'src') ?? '');
      if (name.isEmpty || src.isEmpty) continue;
      out.putIfAbsent(_resolve(ncxDir, src), () => name);
    }
  }

  /// 封面：manifest properties=cover-image 优先，其次 metadata
  /// meta name=cover 的 content 指向的 manifest id，再其次文件名含 cover 的图
  static ({Uint8List bytes, String ext})? _findCover(
    String opf,
    Map<String, ({String href, String type, String props})> manifest,
    String opfDir,
    Map<String, ArchiveFile> files,
  ) {
    String? coverHref;
    for (final item in manifest.values) {
      if (item.props.split(RegExp(r'\s+')).contains('cover-image')) {
        coverHref = item.href;
        break;
      }
    }
    if (coverHref == null) {
      for (final m in RegExp(r'<meta\b[^>]*>', caseSensitive: false)
          .allMatches(opf)) {
        final tag = m.group(0)!;
        if ((xmlAttr(tag, 'name') ?? '').toLowerCase() != 'cover') continue;
        final id = xmlAttr(tag, 'content') ?? '';
        coverHref = manifest[id]?.href;
        break;
      }
    }
    if (coverHref == null) {
      for (final item in manifest.values) {
        if (item.type.startsWith('image/') &&
            item.href.toLowerCase().contains('cover')) {
          coverHref = item.href;
          break;
        }
      }
    }
    if (coverHref == null) return null;
    final file = files[_resolve(opfDir, coverHref)];
    if (file == null) return null;
    final bytes = file.content as List<int>;
    if (bytes.isEmpty) return null;
    var ext = p.posix.extension(coverHref).replaceFirst('.', '').toLowerCase();
    if (ext.isEmpty || ext.length > 5) ext = 'jpg';
    return (bytes: Uint8List.fromList(bytes), ext: ext);
  }
}
