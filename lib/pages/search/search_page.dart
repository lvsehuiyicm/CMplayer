import 'package:ds_player/utils/breakpoints.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/common/widgets/tv_keyboard.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:flutter/services.dart'
    show LogicalKeyboardKey, SystemChannels, SystemUiOverlayStyle;
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/widgets/vod_card.dart';
import 'package:ds_player/common/widgets/vod_grid.dart';
import 'package:ds_player/pages/shared/vod_layout_sheet.dart';
import 'package:ds_player/pages/shared/vod_entry.dart';
import 'package:ds_player/pages/search/search_controller.dart';
import 'package:ds_player/pages/search/search_failure_card.dart';
import 'package:ds_player/pages/search/search_source_sheet.dart';
import 'package:ds_player/services/site/detail_prefetcher.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/vod_name_text.dart';
import 'package:material_ui/material_ui.dart' hide SearchController;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/paged.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  // shell tab 与 /search 路由共用同一控制器；必须 permanent：常驻 tab 的
  // SearchPage 可能挂在 IndexedStack 里、直到某个临时路由（如设置页）栈顶
  // 时才因开关开启而首次 put，此时控制器被挂靠到该临时路由，路由一 pop 就被
  // SmartManagement 连带删除 → 指定搜索源面板 Get.find 直接 not found
  final SearchController controller = Get.isRegistered<SearchController>()
      ? Get.find<SearchController>()
      : Get.put(SearchController(), permanent: true);
  final TextEditingController _textController = TextEditingController();
  final ScrollController _gridScroll = ScrollController();

  // TV 键盘态（横屏形态，原型 20 · 屏 A）：输入框焦点（IME 键回填用）+
  // 键盘焦点域（输入框 OK 跳键盘首键的落点；scope 获焦后由键盘首键的
  // autofocus 接住）
  final FocusNode _inputFocus = FocusNode();
  final FocusScopeNode _kbScope = FocusScopeNode();

  /// IME 键解锁标志：用户显式选系统输入法后保持，OK 跳键盘/「返回自绘
  /// 键盘」时复位。readOnly 取值 = TV 语义 且 未解锁
  bool _imeUnlocked = false;
  bool get _inputReadOnly => isTvKeyboardSemantics && !_imeUnlocked;

  /// IME 占位卡按钮不参与 D-pad 焦点（外层 DsFocusable 持焦点防双 Focus
  /// 竞争，同 push_page 口径）
  final _noFocusNode = FocusNode(canRequestFocus: false, skipTraversal: true);

  /// 外部驱动搜索（手机推送 do=search 打在已在前台的搜索页：PushInbox
  /// 直接调 controller.search）时，输入框文本随 keyword 同步，否则页面
  /// 切了结果态输入框还留旧词
  Worker? _kwSyncWorker;
  Worker? _selScrollReset;

  /// 触底加载错峰闸门（滚动中挂起、停稳 300ms 后发，对齐分页基座；
  /// 原实现通知回调里直接发请求无错峰，AUDIT §H5）。
  /// 聚合视图（selectedIndex=-1）不自动翻页（保持现状，仅单源视图翻页）
  late final LoadMoreGate _loadMoreGate = LoadMoreGate(
    () {
      final sel = controller.selectedIndex.value;
      if (sel < 0 || sel >= controller.states.length) return Future.value();
      return controller.loadMore(controller.states[sel]);
    },
    endHint: ScrollEndHint(() {
      final sel = controller.selectedIndex.value;
      if (sel < 0 || sel >= controller.states.length) return true;
      return !controller.states[sel].hasNext;
    }),
  );

  @override
  void initState() {
    super.initState();
    controller
      ..loadHot()
      // 每次从入口新进搜索页都回到搜索首页（详情返回不受影响，State 不重建）
      ..clearKeyword();
    // 真机自动化：热搜布局切换
    UiActions.bindScope('search', {
      'search.source_picker': _showSourcePicker,
      'search.hot_layout': () =>
          controller.setHotLayout(switch (controller.hotLayout.value) {
            'list' => 'grid',
            'grid' => 'tag',
            _ => 'list',
          }),
      'search.result_layout': _pickResultLayout,
      'search.submit': () => _submit(_textController.text),
      // TV 键盘态唤回（结果态收起键盘后，AppBar 键盘钮/自动化回到键盘态）
      'search.keyboard': controller.clearKeyword,
      // TV 键盘相关（自动化禁坐标，功能键的 UiActions 等价入口）
      'search.ime': _openSystemIme,
      'search.ime_back': _backToSoftKeyboard,
      'search.push': () => Get.toNamed(Routes.push),
    });
    _kwSyncWorker = ever<String>(controller.keyword, (kw) {
      if (_textController.text != kw) _textController.text = kw;
    });
    // 切聚合/单源视图回顶：两视图共用 _gridScroll，继承的深滚动位置落在
    // 短列表边界会触发 Clamping 修正链（滚动事件恒贴底），曾被闸门当作
    // 触底信号每 330ms 自续翻页直至坏源报错（2026-09-25 真机实锤）
    _selScrollReset = ever<int>(controller.selectedIndex, (_) {
      if (_gridScroll.hasClients) _gridScroll.jumpTo(0);
    });
    // action __self_search__ 预填跳转：arguments = 关键词
    final preset = Get.arguments?.toString();
    if (preset != null && preset.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _textController.text = preset;
        _submit(preset);
      });
    }
  }

  @override
  void dispose() {
    UiActions.unbindOwner('search');
    _kwSyncWorker?.dispose();
    _selScrollReset?.dispose();
    _loadMoreGate.dispose();
    _textController.dispose();
    _gridScroll.dispose();
    _inputFocus.dispose();
    _kbScope.dispose();
    _noFocusNode.dispose();
    super.dispose();
  }

  void _submit(String kw) => controller.search(kw);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDesktop =
        MediaQuery.sizeOf(context).width > Bp.tablet || isLandscapeUiForm;
    // 横屏形态双态（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md §5.2，原型 20）：
    // 关键词空 = 键盘态（左键盘右词区）；有词 = 结果态（键盘收起、结果
    // 占满，AppBar 留键盘唤回钮）。竖屏形态与现状逐像素一致。
    final landscape = isLandscapeUiForm;
    return Scaffold(
      // 背景图启用时页底/顶栏透明透出壳子背景层（AppBackground）
      backgroundColor: AppBackground.scaffoldColor,
      // Obx 非 PreferredSizeWidget，套 PreferredSize 供 Scaffold.appBar
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(kToolbarHeight),
        child: Obx(() {
          final kwEmpty = controller.keyword.value.isEmpty;
          return _appBar(
            context,
            cs,
            landscape: landscape,
            hideField: landscape && kwEmpty,
            keyboardBtn: landscape && !kwEmpty,
          );
        }),
      ),
      // 背景图启用时内容四周留白（画框式透出背景，不贴边）
      body: SafeArea(
        top: false,
        child: Padding(
          padding: AppBackground.pageInset(context),
          child: Obx(() {
            final kwEmpty = controller.keyword.value.isEmpty;
            if (landscape && kwEmpty) return _tvKeyboardView(context);
            if (kwEmpty) return _homeView(context);
            return _resultRow(isDesktop);
          }),
        ),
      ),
    );
  }

  /// 顶栏。横屏键盘态把输入框让位给 body 左列（hideField）；结果态有词
  /// 时保留输入框并加「键盘」唤回钮（替代 FongMi 的 BACK 唤回——TV 形态
  /// 壳无 PopScope 返回链是既有事实，按钮路径等价且可自动化）
  PreferredSizeWidget _appBar(
    BuildContext context,
    ColorScheme cs, {
    required bool landscape,
    required bool hideField,
    required bool keyboardBtn,
  }) {
    return AppBar(
      // 顶栏全透明：玻璃白条会在浅背景上读成「白色覆盖带」，
      // 搜索框直接浮在背景上（未启用背景时透出的也是 scaffold 白，无差）
      backgroundColor: Colors.transparent,
      // 透明 AppBar 会被 Material 按 backgroundColor 亮度推断状态栏
      // 图标色（透明≈黑 → 推断白色图标），浅色背景上状态栏就看不清了
      // （另一台设备实锤）。透明透出的全局背景亮度跟随主题 → 显式按
      // 主题亮度声明图标色
      systemOverlayStyle: cs.brightness == Brightness.dark
          ? SystemUiOverlayStyle.light
          : SystemUiOverlayStyle.dark,
      titleSpacing: 16,
      title: hideField
          ? Text(
              '搜索',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: AppColors.text1,
              ),
            )
          : _resultInputField(cs, landscape: landscape),
      actions: [
        IconButton(
          tooltip: '指定搜索源',
          icon: const Icon(Icons.tune, size: 18),
          onPressed: _showSourcePicker,
        ),
        if (keyboardBtn)
          IconButton(
            tooltip: '键盘输入',
            icon: const Icon(Icons.keyboard_alt_outlined, size: 19),
            onPressed: controller.clearKeyword,
          ),
        // 「搜索」按钮已移除（回车 TextInputAction.search 即提交，
        // 2026-09-19 收敛 actions 给搜索框让宽）；自动化触发走 search.submit
        Obx(
          () => IconButton(
            tooltip: '结果布局',
            icon: Icon(controller.resultLayout.value.icon, size: 18),
            onPressed: _pickResultLayout,
          ),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  /// 结果态顶栏输入行：TV 键盘语义下只读（不弹系统 IME）且 OK = 清词回
  /// 键盘态（「改关键词」的 TV 路径，与 AppBar「键盘」钮等价）；竖屏/
  /// 触摸 tap 弹 IME 照旧
  Widget _resultInputField(ColorScheme cs, {required bool landscape}) {
    final tvSemantics = landscape && isTvKeyboardSemantics;
    final field = ClearableTextField(
      controller: _textController,
      focusNode: _inputFocus,
      readOnly: tvSemantics,
      // 自家整屏键盘态已自管，避让组件级 TV 键盘接管（勿双接管）
      tvKeyboard: false,
      textInputAction: TextInputAction.search,
      style: const TextStyle(fontSize: 13),
      onClear: controller.clearKeyword,
      decoration: InputDecoration(
        hintText: '请输入内容搜索',
        hintStyle: TextStyle(
          fontSize: 13,
          color: cs.outline.withValues(alpha: 0.9),
        ),
        isDense: true,
        filled: true,
        // 背景启用时玻璃填充（半透明透底），否则常规灰面
        fillColor:
            AppBackground.glassSurface(cs.brightness) ??
            cs.surfaceContainerHigh,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        // 胶囊造型：默认无边框，静态细描边，聚焦主题色亮边
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(
            color: cs.outline.withValues(alpha: 0.28),
            width: 0.8,
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(
            color: cs.primary.withValues(alpha: 0.55),
            width: 1.1,
          ),
        ),
        prefixIcon: const Icon(Icons.search_rounded, size: 18),
        prefixIconColor: cs.outline,
      ),
      onSubmitted: _submit,
    );
    if (!tvSemantics) return field;
    return Shortcuts(
      shortcuts: const <SingleActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          // TV 语义下 OK 在结果态输入行 = 清词回键盘态（改关键词路径）
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _imeUnlocked = false;
              controller.clearKeyword();
              return null;
            },
          ),
        },
        child: field,
      ),
    );
  }

  /// 结果区布局（关键词非空）：源侧栏 + 结果网格，横竖屏同构（宽度档不同）
  Widget _resultRow(bool isDesktop) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: isDesktop ? 220 : 150, child: _sourceSidebar()),
        const VerticalDivider(width: 1, thickness: 1),
        Expanded(child: _resultArea(context)),
      ],
    );
  }

  /// TV 键盘态（原型 20 · 屏 A）：左列输入行 + 自绘键盘，右列历史/热搜
  /// 词区（点选即搜）。焦点流：输入行 OK（TV 语义）跳键盘首键；键盘行 0
  /// ↑ 几何遍历自然回输入行；键盘↔词区左右方向几何遍历自然跨区
  Widget _tvKeyboardView(BuildContext context) {
    // 两键盘互斥（UI 硬性约束）：系统 IME 可见时自绘键盘绝不渲染——
    // 否则 Scaffold 底部避让把自绘键盘的 Expanded 行压成细条（tv34 实锤）
    final softImeVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 336,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 10, 4, 8),
                child: _tvInputField(context),
              ),
              Expanded(
                child: softImeVisible
                    ? _imeFallbackCard(context)
                    : FocusScope(
                        node: _kbScope,
                        child: TvKeyboard(
                          controller: _textController,
                          onSearch: () => _submit(_textController.text),
                          onPush: () => Get.toNamed(Routes.push),
                          onIme: _openSystemIme,
                        ),
                      ),
              ),
            ],
          ),
        ),
        const VerticalDivider(width: 1, thickness: 1),
        Expanded(child: _homeView(context)),
      ],
    );
  }

  /// 系统 IME 使用中的占位卡（与自绘键盘同容器风格）：系统键盘关闭
  ///（insets 归 0，含系统返回键收起）后自绘键盘自动恢复
  Widget _imeFallbackCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outline.withValues(alpha: 0.22)),
      ),
      // 「不足居中、超出可滚」：IME 占位后键盘卡剩余高度可能很小
      child: LayoutBuilder(
        builder: (context, cons) {
          return SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: cons.maxHeight),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.keyboard_alt_outlined,
                    size: 30,
                    color: AppColors.text3,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '正在使用系统输入法',
                    style: TextStyle(fontSize: 13, color: AppColors.text2),
                  ),
                  Text(
                    '收起后自绘键盘自动恢复',
                    style: TextStyle(fontSize: 11, color: AppColors.text3),
                  ),
                  const SizedBox(height: 10),
                  DsFocusable(
                    borderRadius: 999,
                    autofocus: true,
                    showBadge: false,
                    onActivate: _backToSoftKeyboard,
                    child: OutlinedButton.icon(
                      focusNode: _noFocusNode,
                      onPressed: _backToSoftKeyboard,
                      icon: const Icon(Icons.keyboard_hide_outlined, size: 16),
                      label: const Text('返回自绘键盘'),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// IME 回退通道：解锁只读并显式唤起系统输入法（readOnly 时
  /// requestKeyboard 是 no-op）；IME 弹出后自绘键盘自动让位（insets 判定）
  void _openSystemIme() {
    if (mounted) setState(() => _imeUnlocked = true);
    _inputFocus.requestFocus();
    SystemChannels.textInput.invokeMethod('TextInput.show');
  }

  /// 收起系统输入法并复位解锁标志 → 自绘键盘恢复
  void _backToSoftKeyboard() {
    if (!mounted) return;
    setState(() => _imeUnlocked = false);
    _inputFocus.unfocus();
  }

  /// 键盘态的输入行：TV 语义（isTv 或调试开关）下 OK 覆盖为「跳键盘首键」，
  /// D-pad 聚焦不弹系统 IME；触摸设备 tap 弹 IME 照旧（双通道并存）
  Widget _tvInputField(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final field = ClearableTextField(
      controller: _textController,
      focusNode: _inputFocus,
      readOnly: _inputReadOnly,
      // 自家整屏键盘态已自管，避让组件级 TV 键盘接管（勿双接管）
      tvKeyboard: false,
      textInputAction: TextInputAction.search,
      style: const TextStyle(fontSize: 14),
      onClear: controller.clearKeyword,
      decoration: InputDecoration(
        hintText: '拼音/英文/数字 · 中文可点右侧热词或手机推送',
        hintStyle: TextStyle(
          fontSize: 11.5,
          color: cs.outline.withValues(alpha: 0.9),
        ),
        isDense: true,
        filled: true,
        fillColor:
            AppBackground.glassSurface(cs.brightness) ??
            cs.surfaceContainerHigh,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 11,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: BorderSide(
            color: cs.outline.withValues(alpha: 0.28),
            width: 0.8,
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: BorderSide(
            color: cs.primary.withValues(alpha: 0.55),
            width: 1.1,
          ),
        ),
        prefixIcon: const Icon(Icons.search_rounded, size: 18),
        prefixIconColor: cs.outline,
      ),
      onSubmitted: _submit,
    );
    if (!isTvKeyboardSemantics) return field;
    return Shortcuts(
      shortcuts: const <SingleActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _imeUnlocked = false;
              _kbScope.requestFocus();
              return null;
            },
          ),
        },
        child: field,
      ),
    );
  }

  /// 无关键词首页：搜索历史卡 + 热搜榜
  Widget _homeView(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Obx(() {
          final history = controller.searchHistory;
          if (history.isEmpty) return const SizedBox.shrink();
          return _historyCard(context, history);
        }),
        const SizedBox(height: 4),
        _hotSection(context),
      ],
    );
  }

  Widget _historyCard(BuildContext context, List<String> history) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppBackground.glassSurface(cs.brightness) ?? AppColors.bgSurface,
        gradient: AppBackground.glassGradient(cs.brightness),
        borderRadius: BorderRadius.circular(12),
        border: AppBackground.glassBorder(cs.brightness),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '搜索历史',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: AppColors.text1,
                ),
              ),
              const Spacer(),
              DsFocusBox(
                borderRadius: 4,
                onActivate: () async {
                  final ok = await confirmAction(
                    context,
                    content: '确定清空全部搜索历史？清空后不可恢复。',
                    confirmText: '清空',
                  );
                  if (ok) controller.clearHistory();
                },
                child: InkWell(
                  onTap: () async {
                    final ok = await confirmAction(
                      context,
                      content: '确定清空全部搜索历史？清空后不可恢复。',
                      confirmText: '清空',
                    );
                    if (ok) controller.clearHistory();
                  },
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.clear_all,
                          size: 16,
                          color: AppColors.text3,
                        ),
                        const SizedBox(width: 2),
                        Text(
                          '清空',
                          style: TextStyle(
                            fontSize: 13,
                            color: AppColors.text3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TagChipFlow(
            tags: history,
            dsFocus: isLandscapeUiForm,
            onTap: (kw) {
              _textController.text = kw;
              _submit(kw);
            },
            // 长按删单条（SearchController.removeHistory 早已实现，此前零调用）；
            // 不用行内 ✕：历史词最多 20 个，每个挂删除钮会把卡片弄脏
            onLongPress: (kw) {
              controller.removeHistory(kw);
              SmartDialog.showToast('已删除「$kw」');
            },
          ),
        ],
      ),
    );
  }

  Widget _hotSection(BuildContext context) {
    return Obx(() {
      final site = controller.hotSite.value;
      final hot = controller.hot;
      final layout = controller.hotLayout.value;
      final hasList = hot.isNotEmpty && site != null;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 10, 4, 8),
            child: Row(
              children: [
                Text(
                  '热搜',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text1,
                  ),
                ),
                const Spacer(),
                // 布局切换：7 种点播卡片布局 + 标签云（热搜独有），面板选择持久化
                IconButton(
                  tooltip: '热搜布局',
                  icon: Icon(
                    layout == 'tag'
                        ? Icons.label_outline
                        : vodCardLayoutFromPref(layout).icon,
                    size: 18,
                    color: AppColors.text3,
                  ),
                  onPressed: _pickHotLayout,
                ),
              ],
            ),
          ),
          if (hasList)
            // 标签云（热搜独有）或 7 种点播卡片布局（副标题=源名）。
            // layoutOverride 必传：VodLayoutView 默认读点播全局布局，
            // 热搜 hotLayout 是独立键，不传则七档切换渲染纹丝不动
            layout == 'tag'
                ? _hotTags(hot)
                : VodLayoutView(
                    items: hot,
                    maxCount: 30,
                    layoutOverride: vodCardLayoutFromPref(
                      controller.hotLayout.value,
                    ),
                    subtitleOf: (_) => site.name,
                    // 热搜=搜索词入口：卡片点击与标签布局同款就地按名搜索，
                    // 不进详情（首页源推荐内容当热搜展示时用户期望是搜词，
                    // 实锤 2026-10-03；msearch 词条在 openVod 的就地重搜
                    // 只兜搜索结果区场景，此处卡片一律搜词）
                    onTap: (vod) {
                      final kw = stripNameHtml(vod.vodName).trim();
                      if (kw.isEmpty) return;
                      _textController.text = kw;
                      _submit(kw);
                    },
                  )
          else
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.bgSurface,
                borderRadius: BorderRadius.circular(12),
              ),
              child: TagChipFlow(
                tags: kHotSearchWords,
                dsFocus: isLandscapeUiForm,
                onTap: (kw) {
                  _textController.text = kw;
                  _submit(kw);
                },
              ),
            ),
        ],
      );
    });
  }

  /// 热搜布局切换面板：7 种点播卡片布局 + 标签云（热搜独有），持久化
  Future<void> _pickHotLayout() async {
    final current = controller.hotLayout.value;
    final picked = await showVodLayoutPicker<Object>(
      context,
      current: current == 'tag' ? null : vodCardLayoutFromPref(current),
      extraEntries: const [('tag', Icons.label_outline, '标签云')],
      extraCurrent: current == 'tag' ? 'tag' : null,
    );
    if (picked == null) return;
    final value = picked is VodCardLayout ? picked.name : picked.toString();
    if (value == current) return;
    controller.setHotLayout(value);
  }

  /// 热搜标签布局：仅标题胶囊，点击直接发起搜索
  Widget _hotTags(List<T4Vod> hot) {
    return TagChipFlow(
      tags: [for (final vod in hot.take(30)) stripNameHtml(vod.vodName)],
      dsFocus: isLandscapeUiForm,
      onTap: (kw) {
        // 热词直接回填搜索框：剥掉源插的 HTML 标签防脏关键词
        _textController.text = kw;
        _submit(kw);
      },
    );
  }

  void _showSourcePicker() {
    // 容器归一（AUDIT §N1）：SearchSourceSheet 本体已是 AppSheetScaffold
    //（自带标题/底栏结构），此处只供 modal 壳——拖动条/圆角/高度；
    // 不能用 showAppSheet（其骨架会与面板骨架叠出双标题），也不能保持
    // backgroundColor: transparent（原自画 bgApp 容器删除后会露透明底）
    showAppSheetBox<void>(
      context,
      // 底部垫键盘高度（viewInsets）做避让：过滤框聚焦弹输入法时整个
      // 面板压到键盘上方，搜索框不被遮挡（列表区随之变矮可滚）；
      // maxHeight 60% 屏，内容少时自适应收缩
      builder: (sheetCtx) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(sheetCtx).viewInsets.bottom,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.65,
          ),
          child: const SearchSourceSheet(),
        ),
      ),
    );
  }

  /// 左侧源列表：全部（聚合）+ 各源，含结果计数。
  /// 搜索中顶部显示进度（已搜 x/y）；完成且 0 结果的源自动隐藏
  /// （失败源保留可重试）。条目传 states 原下标，过滤不重排、映射不错位
  /// 2.1.9：ListView.builder 惰性建行 + 每行自带小 Obx——此前外层 Obx 包
  /// 非 builder ListView，每完成一个源就把 390 行全重建一遍，搜索中途
  /// 滑动掉帧。外层 Obx 只算聚合（进度/总数/可见下标），行内容由各行
  /// 自己的 Obx 跟，滚动只建可见行。
  Widget _sourceSidebar() {
    return Obx(() {
      final states = controller.states;
      final loading = states.any((s) => s.status.value == 1);
      final searched = states.where((s) => s.status.value >= 2).length;
      final total = states.fold<int>(0, (n, s) => n + s.results.length);
      // 可见行下标：-1 = 全部；完成且 0 结果的源隐藏（失败源保留）
      final visible = <int>[-1];
      for (var i = 0; i < states.length; i++) {
        if (!(states[i].status.value == 2 && states[i].results.isEmpty)) {
          visible.add(i);
        }
      }
      return ListView.builder(
        padding: const EdgeInsets.symmetric(vertical: 4),
        // 首行 = 进度头（外层 Obx 快照值），其余行按 visible 下标建行
        itemCount: visible.length + 1,
        itemBuilder: (context, row) {
          if (row == 0) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
              child: Text(
                loading
                    ? '已搜 $searched/${states.length}'
                    : '${states.length} 个源 · $total 个结果',
                style: TextStyle(
                  fontSize: 11,
                  color: loading ? AppColors.primary : AppColors.text3,
                ),
              ),
            );
          }
          final index = visible[row - 1];
          if (index == -1) {
            return _sideEntry(
              index: -1,
              icon: Icons.all_inclusive,
              name: '全部',
              countText: loading ? '搜索中…' : '$total 个结果',
            );
          }
          return _sideEntry(
            index: index,
            icon: Icons.subscriptions_outlined,
            name: states[index].site.name,
            state: states[index],
          );
        },
      );
    });
  }

  /// 侧栏单行（自带小 Obx）：选中态 + 计数文案由本行自己跟，某源完成/
  /// 失败只重建本行，不再整列重建。传 state 的行（各源）计数文案由
  /// state 现算；不传 state 的行（「全部」）用外层 Obx 快照的 countText。
  /// Obx 同步段必读 selectedIndex，分支再读 state——零依赖红屏无门。
  Widget _sideEntry({
    required int index,
    required IconData icon,
    required String name,
    String? countText,
    SiteSearchState? state,
  }) {
    return Obx(() {
      final selected = controller.selectedIndex.value == index;
      final text = state == null
          ? (countText ?? '')
          : switch (state.status.value) {
              1 => '搜索中…',
              3 => '失败',
              _ => '${state.results.length} 个结果',
            };
      return DsFocusBox(
        onActivate: () => controller.selectedIndex.value = index,
        child: InkWell(
          onTap: () => controller.selectedIndex.value = index,
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
            decoration: BoxDecoration(
              color: selected
                  ? AppColors.primary.withValues(alpha: 0.08)
                  : Colors.transparent,
              border: Border(
                left: BorderSide(
                  color: selected ? AppColors.primary : Colors.transparent,
                  width: 3,
                ),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 15,
                  color: selected ? AppColors.primary : AppColors.text3,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        // 单行省略：选中态加粗曾收窄可用宽度，两行上限致
                        // 长名选中时折行、条目高度跳动（2026-09-25 实锤）
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.25,
                          fontWeight: selected
                              ? FontWeight.bold
                              : FontWeight.w500,
                          color: selected ? AppColors.text1 : AppColors.text2,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        text,
                        style: TextStyle(
                          fontSize: 11,
                          color: selected ? AppColors.primary : AppColors.text3,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    });
  }

  Widget _resultArea(BuildContext context) {
    return Obx(() {
      final states = controller.states;
      if (states.isEmpty) {
        return Center(
          child: Text(
            '无可用站点，请先配置 T4 源',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      }
      final sel = controller.selectedIndex.value;
      if (sel == -1) {
        // 聚合视图：结算行 + 失败汇总卡在上，结果网格/列表在下
        //（2.1.27；单源视图失败态仍走 _singleGrid 的 ErrorRetry）
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _aggregateSummary(),
            Expanded(child: _allGrid(context, states)),
          ],
        );
      }
      final state = states[sel.clamp(0, states.length - 1)];
      return _singleGrid(context, state);
    });
  }

  /// 聚合搜索结算行 + 失败汇总卡（2.1.27）：仅聚合视图、仅本轮结算后
  /// 出现（搜索中由左侧栏显示进度）；读 controller 的结算快照，
  /// 重试进行中快照冻结、结算后一次刷新。零失败时只留状态行、不出卡。
  Widget _aggregateSummary() {
    return Obx(() {
      if (!controller.summaryVisible.value) return const SizedBox.shrink();
      final failed = controller.failedSites;
      final elapsed =
          (controller.summaryElapsedMs.value / 1000).toStringAsFixed(1);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Text(
              '已搜 ${controller.summaryDone.value} / ${controller.summaryTotal.value} · 找到 ${controller.summaryResults.value} 个结果 · 用时 $elapsed 秒',
              style: TextStyle(fontSize: 12, color: AppColors.text3),
            ),
          ),
          if (failed.isNotEmpty)
            SearchFailureCard(
              failedNames: [for (final site in failed) site.name],
              retrying: controller.retryingFailed.value,
              onRetry: controller.retryFailed,
              onShowAll: () =>
                  _showFailedSources(List<T4Site>.of(failed)),
            ),
        ],
      );
    });
  }

  /// 全部失败源列表（失败汇总卡「查看全部失败源 ›」）：只列源名，
  /// 不复用搜索源面板（那是勾选面板，不是失败清单）
  void _showFailedSources(List<T4Site> failed) {
    showAppSheet<void>(
      context,
      title: '${failed.length} 个源搜索失败',
      child: ListView.builder(
        shrinkWrap: true,
        itemCount: failed.length,
        itemBuilder: (context, i) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                Icon(Icons.warning, size: 16, color: AppColors.warning),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    failed[i].name,
                    style: TextStyle(fontSize: 14, color: AppColors.text1),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 全部聚合：多源结果混排，卡片带源名标注。
  /// Obx 粒度收窄（AUDIT §M2）：外层 Obx 只订阅各源结果总数（O(1) 累加，
  /// 不再重拼 entries 列表 O(n) 分配），任一源并发返回仅触发总数变化；
  /// 条目由 itemBuilder 惰性定位（append-only 场景内容不换，安全）
  Widget _allGrid(BuildContext context, List<SiteSearchState> states) {
    return Obx(() {
      final total = states.fold<int>(0, (n, s) => n + s.results.length);
      final loading = states.any((s) => s.status.value == 1);
      if (total == 0) {
        return Center(
          child: loading
              ? const CircularProgressIndicator()
              : const Text('无结果'),
        );
      }
      // 前缀和（2.1.9）：entryAt 原来每卡线性扫 390 个源定位（结果上千条
      // 时每卡 O(n)）；前缀和一次 O(n) 算好，定位二分 O(log n)。
      // 前缀和在外层 Obx 同步段算（订阅各源结果总数），itemBuilder 闭包
      // 只读快照——append-only 场景内容不换，安全。
      final prefix = <int>[];
      var acc = 0;
      for (final s in states) {
        acc += s.results.length;
        prefix.add(acc);
      }
      MapEntry<T4Site, T4Vod> entryAt(int i) {
        var lo = 0;
        var hi = prefix.length - 1;
        while (lo < hi) {
          final mid = (lo + hi) >> 1;
          if (prefix[mid] > i) {
            hi = mid;
          } else {
            lo = mid + 1;
          }
        }
        final base = lo == 0 ? 0 : prefix[lo - 1];
        final s = states[lo];
        return MapEntry(s.site, s.results[i - base]);
      }

      return Obx(
        () => _layoutIsGrid
            ? _resultGrid(
                context,
                total,
                (i) {
                  final e = entryAt(i);
                  return _resultCard(e.key, e.value, showSource: true);
                },
              )
            : _resultList(
                context,
                total,
                (i) {
                  final e = entryAt(i);
                  return _resultCard(e.key, e.value, showSource: true);
                },
              ),
      );
    });
  }

  Widget _singleGrid(BuildContext context, SiteSearchState state) {
    return Obx(() {
      if (state.status.value == 1 && state.results.isEmpty) {
        return const Center(child: CircularProgressIndicator());
      }
      if (state.status.value == 3 && state.results.isEmpty) {
        return ErrorRetry(
          state.errorMsg.value,
          onRetry: () => controller.retry(state),
        );
      }
      if (state.results.isEmpty) {
        return const Center(child: Text('无结果'));
      }
      return Obx(
        () => _layoutIsGrid
            ? _resultGrid(
                context,
                state.results.length,
                (i) => _resultCard(
                  state.site,
                  state.results[i],
                  showSource: false,
                ),
              )
            : _resultList(
                context,
                state.results.length,
                (i) => _resultCard(
                  state.site,
                  state.results[i],
                  showSource: false,
                ),
              ),
      );
    });
  }

  /// 搜索结果布局切换面板：七档点播卡片布局（与热搜/点播同方式），持久化
  Future<void> _pickResultLayout() async {
    final picked = await showVodLayoutPicker<VodCardLayout>(
      context,
      current: controller.resultLayout.value,
    );
    if (picked == null) return;
    controller.setResultLayout(picked);
  }

  /// 网格类布局（grid/posterLarge/still 走 GridView），其余走列表流
  bool get _layoutIsGrid => switch (controller.resultLayout.value) {
    VodCardLayout.grid ||
    VodCardLayout.posterLarge ||
    VodCardLayout.still => true,
    _ => false,
  };

  /// 单卡工厂：网格类走通用布局工厂；列表流中 list 布局保留关键词高亮
  /// 横卡（_listCard），compact/text/wide 走通用工厂
  Widget _resultCard(
    T4Site site,
    T4Vod vod, {
    required bool showSource,
  }) {
    final layout = controller.resultLayout.value;
    final subtitle = showSource ? site.name : null;
    return switch (layout) {
      VodCardLayout.grid => VodCard(
        vod: vod,
        subtitle: subtitle,
        onTap: () => _openResult(site, vod),
        onFocusChange: (focused) {
          if (focused) _onFocusResult(site, vod);
        },
      ),
      VodCardLayout.list => _listCard(
        context,
        site,
        vod,
        showSource: showSource,
      ),
      // 网格类（posterLarge/still）走网格工厂；列表类（compact/text/wide）
      // 必须走列表流工厂——vodGridCardOf 对它们回落 VodCard 海报卡，
      // 曾致「紧凑/文字/宽幅切了没变化」（2026-09-17 真机实锤）
      VodCardLayout.posterLarge || VodCardLayout.still => vodGridCardOf(
        layout,
        vod,
        subtitle: subtitle,
        onTap: (v) => _openResult(site, v),
        onFocusCard: (v) => _onFocusResult(site, v),
        marquee: false,
      ),
      _ => vodListCardOf(
        layout,
        vod,
        subtitle: subtitle,
        onTap: (v) => _openResult(site, v),
        onFocusCard: (v) => _onFocusResult(site, v),
        marquee: false,
      ),
    };
  }

  Widget _resultGrid(
    BuildContext context,
    int itemCount,
    Widget Function(int index) builder,
  ) {
    final width = MediaQuery.sizeOf(context).width;
    return NotificationListener<ScrollNotification>(
      onNotification: _loadMoreGate.onNotification,
      child: GridView.builder(
        controller: _gridScroll,
        padding: const EdgeInsets.all(8),
        gridDelegate: vodLayoutDelegate(
          controller.resultLayout.value,
          width,
          padding: const EdgeInsets.all(8),
        ),
        itemCount: itemCount,
        itemBuilder: (context, i) => builder(i),
      ),
    );
  }

  /// 列表布局：单列流（list 布局为横卡（封面左 + 标题/源名/remarks），
  /// compact/text/wide 走通用工厂）；padding 对齐热搜区 12 体系
  Widget _resultList(
    BuildContext context,
    int itemCount,
    Widget Function(int index) builder,
  ) {
    return NotificationListener<ScrollNotification>(
      onNotification: _loadMoreGate.onNotification,
      child: ListView.separated(
        controller: _gridScroll,
        padding: const EdgeInsets.all(12),
        itemCount: itemCount,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (context, i) => builder(i),
      ),
    );
  }

  Widget _listCard(
    BuildContext context,
    T4Site site,
    T4Vod vod, {
    bool showSource = false,
  }) {
    // 复用共享横卡（自带 cacheWidth 解码限宽，原手写版缺——AUDIT §J2
    // 性能回归点）；关键词高亮经 titleSpans 保留，源名/remarks 合并副标题
    return VodCardListItem(
      vod: vod,
      titleSpans: buildNameSpans(
        vod.vodName,
        base: TextStyle(
          fontSize: 14,
          height: 1.25,
          fontWeight: FontWeight.w600,
          color: AppColors.text1,
        ),
      ),
      subtitle: showSource
          ? (vod.vodRemarks.isEmpty
                ? site.name
                : '${site.name} · ${vod.vodRemarks}')
          : null,
      onTap: () => _openResult(site, vod),
      onFocusChange: (focused) {
        if (focused) _onFocusResult(site, vod);
      },
    );
  }

  /// 搜索结果详情预取（2.1.9）：卡片获焦停留 400ms 后，后台拉详情进
  /// DetailCache；点开时详情页直接命中，不再等冷引擎。只预取停留过
  /// 的卡，不扫全列表；与首页预取共用一次一个/失败静默的约束。
  void _onFocusResult(T4Site site, T4Vod vod) {
    DetailPrefetcher.onFocusedSearchResult(site, vod);
  }

  void _openResult(T4Site site, T4Vod vod) {
    // 搜索页现状丢弃 action 信号（handleVodTap 后无 .then）：传空闭包
    // 保持现状，勿顺手「修复」成跳搜索（docs/t4/FOLDER-DESIGN.md §3.2）
    openVod(context, site, vod, onAction: (_) {});
  }
}

/// 标签胶囊流（历史词/兜底热词/热搜标签三处逐字复制的收敛，AUDIT §J3）：
/// Wrap + InkWell + 胶囊底色，点击回调携带标签文本
class TagChipFlow extends StatelessWidget {
  const TagChipFlow({
    super.key,
    required this.tags,
    required this.onTap,
    this.onLongPress,
    this.dsFocus = false,
  });

  final List<String> tags;
  final ValueChanged<String> onTap;

  /// 可选长按（搜索历史用：长按删单条，见 _historyCard）；
  /// 热搜档不传，行为不变
  final ValueChanged<String>? onLongPress;

  /// TV 焦点视觉（横屏形态词区）：胶囊包 DsFocusable，OK 三键激活同
  /// onTap；竖屏默认关（Material 默认焦点高亮，与现状零差异）
  final bool dsFocus;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        for (final kw in tags)
          dsFocus
              ? GestureDetector(
                  // TV 焦点态下保留触摸长按（横屏手机调试模式删历史）
                  onLongPress: onLongPress == null
                      ? null
                      : () => onLongPress!(kw),
                  child: DsFocusable(
                    borderRadius: 8,
                    showBadge: false,
                    onActivate: () => onTap(kw),
                    child: _chip(context, kw),
                  ),
                )
              : InkWell(
                  onTap: () => onTap(kw),
                  onLongPress: onLongPress == null
                      ? null
                      : () => onLongPress!(kw),
                  borderRadius: BorderRadius.circular(8),
                  child: _chip(context, kw),
                ),
      ],
    );
  }

  Widget _chip(BuildContext context, String kw) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.bgHover,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        kw,
        style: TextStyle(fontSize: 14, color: AppColors.text1),
      ),
    );
  }
}
