import 'package:ds_player/services/music/music_track.dart';
import 'package:material_ui/material_ui.dart';

/// 音质徽标文案（录屏同款 SQ/HQ/HR）：洛雪轨按所选音质，
/// 本地/直链轨按音频后缀粗分；判不出返回 null 不显示。
String? musicQualityLabel(MusicTrack track) {
  final q = track.lxQuality.toLowerCase();
  if (q.contains('flac') || q.contains('wav') || q.contains('ape')) {
    return 'HR';
  }
  if (q.contains('320')) return 'HQ';
  if (q.contains('128')) return 'SQ';
  switch (track.audioExt.toLowerCase()) {
    case 'flac':
    case 'wav':
    case 'ape':
    case 'dsf':
    case 'dff':
      return 'HR';
    case 'm4a':
    case 'aac':
    case 'ogg':
    case 'opus':
      return 'HQ';
    case 'mp3':
      return 'SQ';
  }
  return null;
}

/// 小音质徽标（SQ 绿 / HQ 橙 / HR 红描边，播放列表与播放页共用）
class QualityBadge extends StatelessWidget {
  const QualityBadge({super.key, required this.track, this.onDark = false});

  final MusicTrack track;

  /// 深色背景（全屏播放页）上提亮描边与文字
  final bool onDark;

  @override
  Widget build(BuildContext context) {
    final label = musicQualityLabel(track);
    if (label == null) return const SizedBox.shrink();
    final color = switch (label) {
      'HR' => const Color(0xFFE05252),
      'HQ' => const Color(0xFFE08A2E),
      _ => const Color(0xFF3FA46A),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: color.withValues(alpha: onDark ? 0.9 : 0.65),
          width: 0.8,
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 9,
          fontWeight: FontWeight.w700,
          height: 1.1,
          color: onDark ? color.withValues(alpha: 0.95) : color,
        ),
      ),
    );
  }
}
