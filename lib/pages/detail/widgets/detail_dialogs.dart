import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/category/category_controller.dart'
    show openClickerCategory;
import 'package:ds_player/common/widgets/clicker_spans.dart';
import 'package:ds_player/pages/detail/widgets/play_link_dialog.dart'
    show playLinkSection;
import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/utils/clicker_text.dart';
import 'package:ds_player/utils/vod_name_text.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 详情页弹窗集合（纯 UI；业务应用在 DetailController）

/// 影片信息弹窗：T4Vod 全字段展示（线路/选集等播放数据除外），每个字段
/// 带复制钮（布局同播放链接信息弹窗的 playLinkSection 卡片）。
/// 入口：① 头部「导演：/主演：」小字与 tags 点击；② 简介文本点击；
/// ③ 简介超长时「展开」改弹这里看全文。
/// 导演/主演/简介支持 cr 跳转词条（主色+下划线可点），点击关弹窗直接跳
/// 该源分类页；[fromRoute] 透传给分类页驱动「下钻销毁旧详情」语义
Future<void> showVodInfoDialog(T4Vod vod, {T4Site? site, Route? fromRoute}) {
  return showDialog<void>(
    context: Get.context!,
    builder: (context) {
      final cs = Theme.of(context).colorScheme;
      // cr 跳转词条字段：弹窗内同样可点（词条主色+下划线）；复制取剥标记纯文本
      Widget crBody(String raw) {
        final segs = parseClickerText(raw);
        final clickable = site != null && segs.any((s) => s is ClickerLink);
        if (!clickable) {
          return Text(stripClicker(raw),
              style: TextStyle(
                  fontSize: 12, height: 1.5, color: cs.onSurfaceVariant));
        }
        return ClickerRichText(
          segs,
          baseStyle: TextStyle(
              fontSize: 12, height: 1.5, color: cs.onSurfaceVariant),
          linkColor: cs.primary,
          onWord: (link, word) {
            Get.back<void>();
            openClickerCategory(site, link.items,
                initial: word.index, title: word.text, fromRoute: fromRoute);
          },
        );
      }

      Widget crField(String label, String raw) => playLinkSection(
            context,
            label: label,
            copyText: stripClicker(raw),
            child: crBody(raw),
          );

      Widget field(String label, String value) => playLinkSection(
            context,
            label: label,
            text: value,
            copyText: value,
          );

      final rows = <Widget>[
        field('片名', stripNameHtml(vod.vodName)),
        if (vod.score.isNotEmpty) field('评分', vod.score),
        if (vod.vodRemarks.isNotEmpty) field('备注', vod.vodRemarks),
        if (vod.vodClass.isNotEmpty) field('分类', vod.vodClass),
        if (vod.year.isNotEmpty) field('年份', vod.year),
        if (vod.area.isNotEmpty) field('地区', vod.area),
        if (vod.lang.isNotEmpty) field('语言', vod.lang),
        if (vod.director.isNotEmpty) crField('导演', vod.director),
        if (vod.actor.isNotEmpty) crField('主演', vod.actor),
        if (vod.content.isNotEmpty) crField('简介', vod.content),
        if (vod.vodId.isNotEmpty) field('影片 ID', vod.vodId),
        if (vod.vodPic.isNotEmpty) field('封面地址', vod.vodPic),
      ];
      return AlertDialog(
        title: Text(
          stripNameHtml(vod.vodName),
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        content: ConstrainedBox(
          // 高度随视口收缩（横屏矮视口 ~342dp 下固定 420 必溢出）
          constraints: BoxConstraints(
            maxWidth: 360,
            maxHeight: MediaQuery.sizeOf(Get.context!).height * 0.55,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: rows,
            ),
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Get.back<void>(),
            child: const Text('关闭'),
          ),
        ],
      );
    },
  );
}

/// 跳过片头/片尾设置弹窗（点选行，不要滑条）。
/// 点「片头」行把当前播放时间记成片头，点「片尾」行把到结尾还剩的时间记成片尾
/// （2026-12-03 用户定：视频播到哪里，点下就自动记录当前的时间）；
/// 行上直接显示记下的秒数，点确定才存回本片设置，点取消不要。
/// 长按行清零（2026-12-05）：同样点确定才存回。
/// positionSeconds / durationSeconds 在点下那一刻才读，保证记的是当前时间。
/// 取消返回 (null, null)；确定返回新值。
Future<(int?, int?)> showSkipPromptDialog(
  int head,
  int tail, {
  required int Function() positionSeconds,
  required int Function() durationSeconds,
}) async {
  var newHead = head;
  var newTail = tail;
  final ok = await showDialog<bool>(
    context: Get.context!,
    builder: (context) => AlertDialog(
      title: const Text('跳过片头/片尾（本片）'),
      content: StatefulBuilder(
        builder: (context, setState) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _skipRecordRow('片头', newHead, () {
              final pos = positionSeconds();
              if (durationSeconds() <= 0) return;
              if (pos > 180) {
                SmartDialog.showToast('当前不在片头范围内');
                return;
              }
              setState(() => newHead = pos);
            }, onLongPress: () {
              // 长按清零（2026-12-05）：只改待提交的值，点确定才存回，
              // 点取消不要——与点选行的「确定才存」口径一致
              if (newHead == 0) return;
              setState(() => newHead = 0);
              SmartDialog.showToast('片头已清零，点确定保存');
            }),
            _skipRecordRow('片尾', newTail, () {
              final pos = positionSeconds();
              final dur = durationSeconds();
              if (dur <= 0) return;
              if (dur - pos > 180) {
                SmartDialog.showToast('当前不在片尾范围内');
                return;
              }
              setState(() => newTail = dur - pos);
            }, onLongPress: () {
              if (newTail == 0) return;
              setState(() => newTail = 0);
              SmartDialog.showToast('片尾已清零，点确定保存');
            }),
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Get.back<bool>(result: false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Get.back<bool>(result: true),
          child: const Text('确定'),
        ),
      ],
    ),
  );
  if (ok != true) return (null, null);
  return (newHead, newTail);
}

/// 跳过时间点选行：整行可点，点一下记当前播放时间（值直接显示在行上）。
/// 长按清零（2026-12-05）：把值清成 0，点确定才存回。
/// 180 秒是上限：以前滑条就是 0–180 秒，超过这个范围的值本来也设不进去。
Widget _skipRecordRow(
  String label,
  int value,
  VoidCallback onTap, {
  VoidCallback? onLongPress,
}) {
  return InkWell(
    onTap: onTap,
    onLongPress: onLongPress,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          SizedBox(width: 32, child: Text(label, style: const TextStyle(fontSize: 13))),
          const Expanded(
            child: Text('点一下记当前时间', style: TextStyle(fontSize: 12)),
          ),
          SizedBox(
            width: 44,
            child: Text('$value 秒', style: const TextStyle(fontSize: 12)),
          ),
        ],
      ),
    ),
  );
}

/// 换源多候选选择弹窗：取消返回 null
Future<T4Vod?> showSwitchCandidateDialog(
  String siteName,
  List<T4Vod> candidates,
) {
  return showDialog<T4Vod>(
    context: Get.context!,
    builder: (_) => AlertDialog(
      title: Text('在 $siteName 中选择'),
      // 高度随视口收缩（原固定 320：横屏矮视口 342dp 下加标题/按钮必溢出），
      // 宽度保 320 让列表稳定两列留白
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(Get.context!).height * 0.55,
        ),
        child: SizedBox(
          width: 320,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: candidates.length,
            itemBuilder: (context, i) {
              final c = candidates[i];
              return ListTile(
                dense: true,
                autofocus: i == 0,
                leading: c.vodPic.isEmpty
                    ? const Icon(Icons.movie_outlined)
                    : T4Image(c.vodPic, width: 36, height: 48),
                title: Text(c.vodName,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(c.vodRemarks,
                    style: const TextStyle(fontSize: 11)),
                onTap: () => Get.back<T4Vod>(result: c),
              );
            },
          ),
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Get.back<void>(),
          child: const Text('取消'),
        ),
      ],
    ),
  );
}
