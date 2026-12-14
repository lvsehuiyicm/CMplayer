import 'dart:async' show unawaited;

import 'package:ds_player/models/t4/t4.dart' show parseT4PicUrl;
import 'package:ds_player/common/widgets/app_sheet.dart'
    show showAppSheet, sheetScrollBody;
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/plugin/player_kernel/utils/fullscreen.dart'
    show recoverSystemBarsToShellDefault;
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:saver_gallery/saver_gallery.dart';

/// 详情页封面交互（点开放大 + 长按菜单）。范式照搬漫画阅读器
/// _ImageViewer/_showImageMenu（comic_reader_view.dart，勿合并——那边
/// 耦合 ComicImage 多图翻页，此处单图）；保存通道与页面显示同源：
/// parseT4PicUrl 拆防盗链头 + T4ImageCache.fetch（已加载直命中缓存）。

/// 全屏放大查看封面：黑底 + 双击 2x/复原 + 单击关闭 + 长按操作菜单。
Future<void> openCoverViewer(
  BuildContext context, {
  required String rawUrl,
  String title = '',
}) {
  return Navigator.of(context, rootNavigator: true).push(
    PageRouteBuilder(
      opaque: false,
      pageBuilder: (_, _, _) => _CoverViewer(rawUrl: rawUrl, title: title),
      transitionsBuilder: (_, anim, _, child) =>
          FadeTransition(opacity: anim, child: child),
    ),
  );
}

/// 封面操作菜单：复制链接/保存到相册。viewer 内长按时须传 viewer 自己的
/// context（弹层才能盖在其独立路由上）。
Future<void> showCoverMenu(
  BuildContext context, {
  required String rawUrl,
}) async {
  final url = parseT4PicUrl(rawUrl).url;
  void copy() {
    Navigator.pop(context);
    Clipboard.setData(ClipboardData(text: url));
    SmartDialog.showToast('封面链接已复制');
  }

  void save() {
    Navigator.pop(context);
    unawaited(saveCoverToGallery(rawUrl));
  }

  // 自动化 id（scope 与播放设置面板的 'sheet' 隔离）：menu.copy / menu.save
  UiActions.bindScope('cover_menu', {
    'cover_menu.copy': copy,
    'cover_menu.save': save,
  });
  try {
    // 必须 await 完成（弹层关闭）后再 unbind——非 await 的 try/finally
    // 会在 Future 返回瞬间复位，自动化 id 随即失效
    await showAppSheet<bool>(
      context,
      title: '封面操作',
      heightFactor: 0.26,
      child: sheetScrollBody(
        context,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.link_rounded),
              title: const Text('复制封面链接'),
              onTap: copy,
            ),
            ListTile(
              leading: const Icon(Icons.save_alt_rounded),
              title: const Text('保存到相册'),
              onTap: save,
            ),
          ],
        ),
      ),
    );
  } finally {
    UiActions.unbindOwner('cover_menu');
  }
}

/// 保存封面到相册：下载 vodPic → saver_gallery（移动端；桌面无相册设施）。
/// 竖屏海报长按菜单与播放设置面板（播放地址弹窗）共用此入口。
Future<void> saveCoverToGallery(String rawUrl) async {
  if (rawUrl.isEmpty) {
    SmartDialog.showToast('该影片没有封面');
    return;
  }
  if (!PlatformUtils.isMobile) {
    SmartDialog.showToast('保存到相册仅支持移动端');
    return;
  }
  final (:url, :headers) = parseT4PicUrl(rawUrl);
  SmartDialog.showLoading(msg: '正在保存封面');
  try {
    final bytes = await T4ImageCache.fetch(url, headers);
    if (bytes == null || bytes.isEmpty) throw '封面下载为空';
    final res = await SaverGallery.saveImage(
      bytes,
      fileName:
          'cmplayer_cover_${DateTime.now().millisecondsSinceEpoch}.${_extOf(url)}',
      albumPath: 'CMplayer Pro',
      skipIfExists: false,
    );
    SmartDialog.showToast(res.isSuccess ? '已保存到相册' : '保存失败');
  } catch (e) {
    SmartDialog.showToast('保存失败：$e');
  } finally {
    SmartDialog.dismiss(status: SmartStatus.loading);
  }
}

String _extOf(String url) {
  final clean = url.split('?').first;
  final dot = clean.lastIndexOf('.');
  if (dot < 0 || dot < clean.lastIndexOf('/')) return 'jpg';
  final e = clean.substring(dot + 1).toLowerCase();
  return e.length <= 5 ? e : 'jpg';
}

class _CoverViewer extends StatefulWidget {
  const _CoverViewer({required this.rawUrl, required this.title});

  final String rawUrl;
  final String title;

  @override
  State<_CoverViewer> createState() => _CoverViewerState();
}

class _CoverViewerState extends State<_CoverViewer> {
  late final _pic = parseT4PicUrl(widget.rawUrl);
  final TransformationController _transform = TransformationController();
  Uint8List? _bytes;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    T4ImageCache.fetch(_pic.url, _pic.headers).then((b) {
      if (mounted) {
        setState(() {
          _bytes = b;
          _failed = b == null;
        });
      }
    });
  }

  @override
  void dispose() {
    _transform.dispose();
    // 盖层退出强制恢复壳子标准系统栏：本路由 opaque:false 盖住详情页，
    // 下层不 paint、AnnotatedRegion 不重发，系统栏残留蒙雾（漫画实锤）
    unawaited(recoverSystemBarsToShellDefault());
    super.dispose();
  }

  void _doubleTap(TapDownDetails details) {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.2;
    if (zoomed) {
      _transform.value = Matrix4.identity();
      return;
    }
    const s = 2.0;
    final p = details.localPosition;
    _transform.value = Matrix4.identity()
      ..translateByDouble((1 - s) * p.dx, (1 - s) * p.dy, 0, 1)
      ..scaleByDouble(s, s, 1, 1);
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Color(0x00000000),
        systemNavigationBarColor: Color(0x00000000),
        systemNavigationBarDividerColor: Color(0x00000000),
        statusBarBrightness: Brightness.dark,
        statusBarIconBrightness: Brightness.light,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
      child: Scaffold(
        backgroundColor: Colors.black,
        // TV：OK 关闭（与点按/BACK 同语义）+ 菜单键呼出长按菜单（缩放为
        // 触摸双击专属，遥控不做——低危已知项）。autofocus 落本页
        body: DsFocusable(
          autofocus: true,
          showBadge: false,
          onActivate: () => Navigator.of(context).pop(),
          onMenu: () =>
              unawaited(showCoverMenu(context, rawUrl: widget.rawUrl)),
          child: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  onTap: () => Navigator.of(context).pop(),
                  child: InteractiveViewer(
                    transformationController: _transform,
                    maxScale: 4,
                    boundaryMargin: const EdgeInsets.all(32),
                    child: GestureDetector(
                      onDoubleTapDown: _doubleTap,
                      onDoubleTap: () {},
                      onLongPress: () => unawaited(
                        showCoverMenu(context, rawUrl: widget.rawUrl),
                      ),
                      child: Center(
                        child: bytes == null
                            ? SizedBox(
                                width: 32,
                                height: 32,
                                child: _failed
                                    ? const Icon(
                                        Icons.broken_image_outlined,
                                        color: Colors.white38,
                                      )
                                    : const CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                              )
                            : Image.memory(bytes, fit: BoxFit.contain),
                      ),
                    ),
                  ),
                ),
              ),
              // 顶部标题浮层（渐变 scrim 上白字，纯展示）
              if (widget.title.isNotEmpty)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: IgnorePointer(
                    child: Container(
                      padding: EdgeInsets.fromLTRB(
                        16,
                        MediaQuery.paddingOf(context).top + 10,
                        16,
                        14,
                      ),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.black54, Colors.transparent],
                        ),
                      ),
                      child: Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
