import 'dart:async' show unawaited;
import 'dart:io' show File;

import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfx/pdfx.dart';

/// PDF 阅读页（Pro 本地导入）：pdfx 逐页渲染（扫描版 PDF 即图片页，
/// 同样可读），左右滑动翻页 + 双指缩放，顶栏页码指示，进度
/// （当前页/总页数）落书架条目，下次打开续读到上次页。
class PdfReaderPage extends StatefulWidget {
  const PdfReaderPage({super.key, required this.item});

  final NovelShelfItem item;

  @override
  State<PdfReaderPage> createState() => _PdfReaderPageState();
}

class _PdfReaderPageState extends State<PdfReaderPage> {
  PdfControllerPinch? _controller;
  int _page = 1; // 1 起
  int _totalPages = 0;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _page = widget.item.lastReadChapter + 1;
    _totalPages = widget.item.chapterTotal;
    unawaited(_open());
  }

  Future<void> _open() async {
    final path = NovelDownloadService.pdfFilePath(widget.item.key);
    if (!File(path).existsSync()) {
      setState(() => _error = 'PDF 文件不见了，请删除后重新导入');
      return;
    }
    try {
      final document = await PdfDocument.openFile(path);
      if (!mounted) {
        await document.close();
        return;
      }
      final total = document.pagesCount;
      final startPage = _page.clamp(1, total < 1 ? 1 : total);
      setState(() {
        _totalPages = total;
        _page = startPage;
        _controller = PdfControllerPinch(
          document: Future.value(document),
          initialPage: startPage,
        );
      });
      NovelDownloadService.to
          .updatePdfProgress(widget.item.key, startPage - 1, total);
    } catch (e) {
      if (mounted) setState(() => _error = 'PDF 打开失败：$e');
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  void _onPageChanged(int page) {
    setState(() => _page = page);
    NovelDownloadService.to
        .updatePdfProgress(widget.item.key, page - 1, _totalPages);
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 48,
        titleSpacing: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: Get.back,
        ),
        title: Text(
          widget.item.vodName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15),
        ),
        actions: [
          if (_totalPages > 0)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Text(
                  '$_page / $_totalPages 页',
                  style: TextStyle(fontSize: 13, color: AppColors.text2),
                ),
              ),
            ),
        ],
      ),
      body: _error.isNotEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 14, color: AppColors.text2),
                ),
              ),
            )
          : controller == null
              ? const Center(child: CircularProgressIndicator())
              : Column(
                  children: [
                    Expanded(
                      child: PdfViewPinch(
                        controller: controller,
                        onPageChanged: _onPageChanged,
                      ),
                    ),
                    _pageBar(controller),
                  ],
                ),
    );
  }

  Widget _pageBar(PdfControllerPinch controller) {
    return Material(
      color: AppColors.bgSurface.withValues(alpha: 0.92),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 48,
          child: Row(
            children: [
              Expanded(
                child: TextButton(
                  onPressed: _page > 1
                      ? () => controller.previousPage(
                            duration: const Duration(milliseconds: 250),
                            curve: Curves.easeOut,
                          )
                      : null,
                  child: const Text('上一页', style: TextStyle(fontSize: 14)),
                ),
              ),
              Text(
                _totalPages > 0 ? '第 $_page / $_totalPages 页' : '第 $_page 页',
                style: TextStyle(fontSize: 13, color: AppColors.text2),
              ),
              Expanded(
                child: TextButton(
                  onPressed: _totalPages == 0 || _page < _totalPages
                      ? () => controller.nextPage(
                            duration: const Duration(milliseconds: 250),
                            curve: Curves.easeOut,
                          )
                      : null,
                  child: const Text('下一页', style: TextStyle(fontSize: 14)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
