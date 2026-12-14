import 'package:ds_player/common/widgets/lazy_indexed_stack.dart';
import 'package:ds_player/pages/music/music_library_page.dart';
import 'package:ds_player/pages/pro/pro_section.dart';
import 'package:ds_player/pages/shelf/shelf_page.dart';
import 'package:ds_player/pages/shell/shell_page.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:material_ui/material_ui.dart';

/// CMplayer Pro 顶层壳（xu 2026-12-14 定）：
/// 打开默认进影视（现有 CMplayer 壳原样，底部导航可自己设置）；
/// 上边切换影视/音乐/书籍，切到哪个，下边显示哪个的二级菜单。
///
/// 返回键：音乐/书籍按返回先回影视（ShellPage._onBackInvoked 读
/// [ProSection.current] 分层）；影视内仍是原来的双击退出。
class ProShellPage extends StatefulWidget {
  const ProShellPage({super.key});

  @override
  State<ProShellPage> createState() => _ProShellPageState();
}

class _ProShellPageState extends State<ProShellPage> {
  static const _labels = ['影视', '音乐', '书籍'];
  static const _accents = [
    Color(0xFF2EA05A), // 影视绿
    Color(0xFF466EC8), // 音乐蓝
    Color(0xFFBE823C), // 书籍橙
  ];

  @override
  void initState() {
    super.initState();
    ProSection.current.addListener(_onSectionChanged);
  }

  @override
  void dispose() {
    ProSection.current.removeListener(_onSectionChanged);
    super.dispose();
  }

  void _onSectionChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final section = ProSection.current.value;
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      resizeToAvoidBottomInset: false,
      body: Column(
        children: [
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
              child: _SegmentedBar(
                labels: _labels,
                accents: _accents,
                selected: section,
                onSelected: (i) => ProSection.current.value = i,
              ),
            ),
          ),
          Expanded(
            child: LazyIndexedStack(
              index: section,
              children: const [
                ShellPage(),
                _MusicSection(),
                _BookSection(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 顶部分段切换条：选中段填分区色，未选段灰字。
class _SegmentedBar extends StatelessWidget {
  final List<String> labels;
  final List<Color> accents;
  final int selected;
  final ValueChanged<int> onSelected;

  const _SegmentedBar({
    required this.labels,
    required this.accents,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).colorScheme.brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF24242C) : const Color(0xFFF0F2F4),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onSelected(i),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  decoration: BoxDecoration(
                    color: i == selected ? accents[i] : Colors.transparent,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    labels[i],
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight:
                          i == selected ? FontWeight.w600 : FontWeight.w400,
                      color: i == selected
                          ? Colors.white
                          : (isDark
                              ? const Color(0xFF9AA0AA)
                              : const Color(0xFF8C919B)),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 音乐分区：二级菜单 推荐/搜索/歌单/本地/我的。
/// 第一阶段：本地（扫描/添加/播放）与我的（收藏）可用；
/// 推荐/搜索/歌单等洛雪音源接入后开通，先占位。默认停在本地。
class _MusicSection extends StatefulWidget {
  const _MusicSection();

  @override
  State<_MusicSection> createState() => _MusicSectionState();
}

class _MusicSectionState extends State<_MusicSection> {
  int _tab = 3; // 默认本地

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      resizeToAvoidBottomInset: false,
      body: LazyIndexedStack(
        index: _tab,
        children: const [
          _ComingSoonPage(
            icon: Icons.star_outline,
            title: '推荐',
            message: '音源接入后，这里是排行榜和推荐歌单',
          ),
          _ComingSoonPage(
            icon: Icons.search,
            title: '搜索',
            message: '音源接入后，这里可以搜歌',
          ),
          _ComingSoonPage(
            icon: Icons.queue_music,
            title: '歌单',
            message: '音源接入后，这里是歌单',
          ),
          MusicLibraryPage(initialTab: 1),
          MusicLibraryPage(initialTab: 0),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.star_outline), label: '推荐'),
          NavigationDestination(icon: Icon(Icons.search), label: '搜索'),
          NavigationDestination(icon: Icon(Icons.queue_music), label: '歌单'),
          NavigationDestination(icon: Icon(Icons.folder_outlined), label: '本地'),
          NavigationDestination(icon: Icon(Icons.person_outline), label: '我的'),
        ],
      ),
    );
  }
}

/// 书籍分区：二级菜单 书架/发现/搜索/我的。
/// 第一阶段：书架（本地 txt 导入 + 阅读）可用；
/// 发现/搜索等书源引擎接入后开通，先占位。
class _BookSection extends StatefulWidget {
  const _BookSection();

  @override
  State<_BookSection> createState() => _BookSectionState();
}

class _BookSectionState extends State<_BookSection> {
  int _tab = 0; // 默认书架

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      resizeToAvoidBottomInset: false,
      body: LazyIndexedStack(
        index: _tab,
        children: const [
          ShelfPage(),
          _ComingSoonPage(
            icon: Icons.explore_outlined,
            title: '发现',
            message: '书源接入后，这里是分类和排行榜',
          ),
          _ComingSoonPage(
            icon: Icons.search,
            title: '搜索',
            message: '书源接入后，这里可以搜书',
          ),
          _ComingSoonPage(
            icon: Icons.person_outline,
            title: '我的',
            message: '阅读记录和书签在书架里看',
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.menu_book_outlined), label: '书架'),
          NavigationDestination(icon: Icon(Icons.explore_outlined), label: '发现'),
          NavigationDestination(icon: Icon(Icons.search), label: '搜索'),
          NavigationDestination(icon: Icon(Icons.person_outline), label: '我的'),
        ],
      ),
    );
  }
}

/// 占位页：功能下一版开通，先把菜单位置占住。
class _ComingSoonPage extends StatelessWidget {
  final IconData icon;
  final String title;
  final String message;

  const _ComingSoonPage({
    required this.icon,
    required this.title,
    required this.message,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).colorScheme.brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(title: Text(title)),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 56,
                color: isDark
                    ? const Color(0xFF5A6068)
                    : const Color(0xFFB8BDC4),
              ),
              const SizedBox(height: 16),
              Text(
                message,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 15,
                  color: isDark
                      ? const Color(0xFF9AA0AA)
                      : const Color(0xFF8C919B),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
