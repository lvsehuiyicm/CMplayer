import 'package:ds_player/common/widgets/lazy_indexed_stack.dart';
import 'package:ds_player/pages/music/lx_search_page.dart';
import 'package:ds_player/pages/music/music_playlist_page.dart';
import 'package:ds_player/pages/music/music_recommend_page.dart';
import 'package:ds_player/pages/music/music_library_page.dart';
import 'package:ds_player/pages/pro/pro_section.dart';
import 'package:ds_player/pages/book/book_explore_page.dart';
import 'package:ds_player/pages/book/book_mine_page.dart';
import 'package:ds_player/pages/book/book_search_page.dart';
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
  static const _icons = [
    Icons.play_circle_filled_rounded,
    Icons.music_note_rounded,
    Icons.menu_book_rounded,
  ];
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
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: _SectionButtons(
                labels: _labels,
                icons: _icons,
                accents: _accents,
                selected: section,
                onSelected: (i) => ProSection.current.value = i,
              ),
            ),
          ),
          Expanded(
            // 胶囊已在状态栏之下，分区页 AppBar 若再吃一遍状态栏
            // 高度，胶囊与工具栏之间会出现一整条空白带（xu 截图
            // 红框上方空白）。去掉顶边距，三分区一致紧贴胶囊。
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              child: LazyIndexedStack(
                index: section,
                children: const [
                  ShellPage(),
                  _MusicSection(),
                  _BookSection(),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 顶部三区切换（xu 2026-12-14）：去掉白色胶囊底，三个独立圆形
/// 图标钮（影视播放键/音乐音符/书籍书本），不写汉字；选中填分区色
/// 白图标，未选无底灰图标。无障碍标签保留中文名。
class _SectionButtons extends StatelessWidget {
  final List<String> labels;
  final List<IconData> icons;
  final List<Color> accents;
  final int selected;
  final ValueChanged<int> onSelected;

  const _SectionButtons({
    required this.labels,
    required this.icons,
    required this.accents,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).colorScheme.brightness == Brightness.dark;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < labels.length; i++) ...[
          if (i > 0) const SizedBox(width: 18),
          Semantics(
            button: true,
            selected: i == selected,
            label: labels[i],
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onSelected(i),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                width: 44,
                height: 40,
                decoration: BoxDecoration(
                  color: i == selected ? accents[i] : Colors.transparent,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Icon(
                  icons[i],
                  size: 24,
                  color: i == selected
                      ? Colors.white
                      : (isDark
                          ? const Color(0xFF9AA0AA)
                          : const Color(0xFF8C919B)),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// 音乐分区：二级菜单 推荐/搜索/歌单/本地/我的。
/// 推荐（酷我/QQ/网易云排行榜+推荐歌单）、搜索（洛雪音源搜歌
/// 点播，音源管理入口在搜索页右上）、歌单（自建歌单+平台浏览）、
/// 本地（自选文件夹/扫描/播放）、我的（收藏/历史）全通。
/// 默认停在本地。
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
          MusicRecommendPage(),
          LxSearchPage(),
          MusicPlaylistPage(),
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
/// 书架（本地 txt + 书源在线书）、发现/搜索（「阅读」书源）、
/// 我的（书源管理 + 阅读记录）全通。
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
          BookExplorePage(),
          BookSearchPage(),
          BookMinePage(),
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
