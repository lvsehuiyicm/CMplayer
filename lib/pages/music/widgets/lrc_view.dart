import 'package:ds_player/services/music/lrc.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

/// 歌词滚动视图（docs/music/MUSIC-PLAYER-DESIGN.md 歌词适配）：全屏播放页点按
/// 唱片切换显示。当前行朱红加粗并滚动居中，其余灰字；无歌词/未起播由
/// 调用方门控（本视图假定 lines 非空）。
class LrcView extends StatefulWidget {
  const LrcView({super.key, required this.lines});

  final List<LrcLine> lines;

  @override
  State<LrcView> createState() => _LrcViewState();
}

class _LrcViewState extends State<LrcView> {
  final _controller = ScrollController();
  int _lastIndex = -1;
  /// 当前行号（PERF B1-6 行号化）：ever 订 positionMs 派生——2Hz 进度流只在
  /// 行号变化（数秒一次）时 setState，替代原先整树 Obx 订 positionMs 的
  /// 2Hz 全量重建（ShaderMask + ListView）
  int _index = -1;
  Worker? _worker;
  /// 列表纵向 padding（上下各屏高×0.3，让首末行也能滚到中线）；
  /// build 时刷新，_sync 的目标位移必须计入它，否则当前行会低一个
  /// padding 掉进下缘淡出带（AUDIT §五 LrcView 待核项，2026-09-21 实修）
  double _pad = 0;

  @override
  void initState() {
    super.initState();
    final c = MusicController.to;
    _index = lrcIndexAt(widget.lines, c.positionMs.value);
    _worker = ever<int>(c.positionMs, (pos) {
      final idx = lrcIndexAt(widget.lines, pos);
      if (idx != _index) {
        _index = idx;
        if (mounted) setState(() {});
        WidgetsBinding.instance.addPostFrameCallback((_) => _sync(idx));
      }
    });
  }

  @override
  void dispose() {
    _worker?.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _sync(int index) {
    if (index == _lastIndex || !hasClients) return;
    _lastIndex = index;
    // 目标行滚动到视口约 42% 高度处（视觉中线略偏上，主流手感）；
    // 行 i 的内容坐标 = _pad + i×44，位移 = 内容坐标 - 0.42×视口
    final target = (_pad + index * _rowExtent - _viewport * 0.42)
        .clamp(0.0, _controller.position.maxScrollExtent);
    _controller.animateTo(
      target,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
    );
  }

  double get _rowExtent => 44;
  double get _viewport =>
      _controller.hasClients ? _controller.position.viewportDimension : 0;
  bool get hasClients => _controller.hasClients;

  @override
  Widget build(BuildContext context) {
    {
      final index = _index;
      _pad = MediaQuery.sizeOf(context).height * 0.3;
      return ShaderMask(
        // 上下边缘淡出（歌词区与页面渐融）
        shaderCallback: (bounds) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0x00000000),
            Color(0xFF000000),
            Color(0xFF000000),
            Color(0x00000000),
          ],
          stops: [0, 0.12, 0.86, 1],
        ).createShader(bounds),
        blendMode: BlendMode.dstIn,
        child: ListView.builder(
          controller: _controller,
          padding: EdgeInsets.symmetric(vertical: _pad),
          itemCount: widget.lines.length,
          itemExtent: _rowExtent,
          itemBuilder: (context, i) {
            final active = i == index;
            return Container(
              alignment: Alignment.center,
              child: Text(
                widget.lines[i].text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: (active ? 15 : 13.5) * Pref.musicLyricFontScale,
                  fontWeight: active ? FontWeight.w700 : FontWeight.w400,
                  color: active
                      ? AppColors.primary
                      : AppColors.text2.withValues(alpha: 0.75),
                ),
              ),
            );
          },
        ),
      );
    }
  }
}
