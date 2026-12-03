# 首页/点播页加载动画自定义设计

> 状态：背景资料 ｜ 最后更新：2026-12-03 ｜ 关联代码：lib/common/widgets/states.dart（加载动画功能已删除，见 v2.0.2 档案）

## 一、背景与现状

首页/点播页首屏加载占位当前是**内置动图硬编码**：

- `lib/pages/common/states.dart` 的 `LoadingDance`：读 `assets/images/dance_loading.gif`（270×270、950KB），`LayoutBuilder` 自适应尺寸（`min(240, 剩余高)`，横屏/矮视口不裁切）；
- 经 `PagedVodScrollView.loadingPlaceholder` 传入（仅 `home_page.dart` / `vod_page.dart` 两处调用），占位容器 = `SliverToBoxAdapter + SizedBox(滚动区精确高) + Center`（**勿回退 `SliverFillRemaining`**——TV/横屏布局 Null check 崩溃整帧废弃，2026-09-29 盒子实锤）；
- `browserMode`（文件浏览器式源）恒走 `FileBrowserSkeleton`，不吃占位动图——路径层 UI 的组成部分；
- 自愈窗口 `loading` 恒 true（home_controller.reload 尾部 / vod_controller._initFromSite catch，3/6/12s 退避）保证 GIF **不拆装重播**——GIF 动画连续性原理：widget 重建不打断（同 provider 复用 ImageStream），只有 Element 卸载重挂才从头播；
- 内置三张动图（2026-09-30 用户拍板）：dance（`dance_loading.webp`，q75 转自原 GIF 950KB→337KB）+ hudie（`assets/images/hudie.gif`，35KB）+ dance4（`dance4.webp`，q65 转自原 GIF 557KB→477KB）。

问题：动图是写死的，用户不能关掉（嫌吵）也不能换成自己喜欢的。

## 二、目标 / 非目标

**目标**（用户拍板）：

1. 设置 → 外观新增「加载动画」配置：**关闭 / 内置 / 自定义** 三态；
2. **内置动图三张可选**：dance（现默认）/ hudie / dance4（2026-09-30 拍板；dance 已换 q75 WebP、dance4 为 q65 WebP）；
3. 自定义支持**添加多个**动图素材、**选中**其一生效、**删除**不需要的；
4. 关闭 = 回退原骨架屏（SkeletonGrid），给「嫌动画吵」的用户出口；
5. 首页/点播共用一份配置，导入即生效。

**非目标**：

- 不做逐页独立配置（首页/点播各一套）——同一心智，配置面翻倍无收益；
- 不做在线动画市场/下载——本地导入已覆盖 DIY 诉求；
- 不动 browserMode 骨架、不动自愈窗口 loading 恒 true 逻辑、不动占位容器结构。

## 三、方案总览

```
外观 tab「加载动画」节
├─ 选择行（5 卡平铺，点选即生效）：
│   [关闭] [dance缩略] [hudie缩略] [自定义:当前选中缩略/＋引导]
│    └骨架屏  └── 内置三张（点选切换） ──┘   └库空时显示添加引导
├─ 当前动画实时预览条（所见即所得，同背景图预览容器范式）
└─ 选中「自定义」时展开素材管理条（横向缩略列表）
   ├─ 每项：首帧缩略 + 选中描边 + 删除角标（长按/角标→确认删除）
   └─ 末尾「＋添加」格 → SAF 选 gif/动图webp → 拷入 app 目录 → 即选中即生效
```

内置与自定义统一为「素材选择」心智：dance/hudie/dance4 是随包分发的三张免配置素材，自定义是用户自己的素材库——选择行 5 卡平铺，无需「内置/自定义」二级导航。

消费链分叉点唯一化：`LoadingAnim.resolve()` 静态解析，home/vod 传参处一行替换，两页同时生效。

## 四、数据与存储

### 4.1 Pref 新键（`SettingBoxKey` + `storage_pref.dart`，四键同批）

| 键 | 类型 | 默认 | 语义 |
|---|---|---|---|
| `loadingAnimMode` | String | `'builtin'` | `'off'`（关闭→骨架屏）/ `'builtin'`（内置动图，按 `loadingAnimBuiltin` 选张）/ `'custom'`（自定义选中项） |
| `loadingAnimBuiltin` | String | `'dance'` | 内置素材 id：`'dance'` → `assets/images/dance_loading.webp`、`'hudie'` → `assets/images/hudie.gif`、`'dance4'` → `assets/images/dance4.webp`（新增内置只需在此表加一行映射） |
| `loadingAnimPaths` | List\<String\>（JSON） | `[]` | 自定义素材库（文件绝对路径有序表） |
| `loadingAnimPath` | String | `''` | 当前选中项路径；mode=custom 且**非空且文件存在**才生效，否则回落内置 dance |

### 4.2 文件落位与命名

- 目录：`getApplicationSupportDirectory()/loading_anims/`（同背景图 `backgrounds/` 惯例，卸载随 app 消失、不占 sdcard 公区）；
- 文件名：`loading_<毫秒时间戳><原扩展名小写>`——**路径必须每次不同**：Flutter 图片缓存按路径键控，固定路径换内容会命中旧缓存（背景图实锤，`app_background.dart` 注释）；
- 导入 = SAF `FilePicker.pickFiles(type: FileType.image)` 拷贝（复用 `AppBackground.pickCustomImage` 同款链路），选完不依赖原文件。

### 4.3 格式与校验（信任边界）

- 接受扩展名：`.gif` / `.webp`（Flutter 内建帧解码；APNG 不支持，选了按静态图处理不拦）；
- 大小上限 **10MB**（超限 toast 拒绝；内置 dance_loading 950KB 为体量基线）；
- 解码校验：拷入后 `dart:ui` `instantiateImageCodec` 解首帧，失败 toast「文件无法解码」并删除残留——防垃圾文件进库后每帧解码报错刷屏。

## 五、消费链改动（分叉点唯一化）

### 5.1 `lib/pages/common/states.dart` 新增 `LoadingAnim`

```dart
/// 加载动画占位解析（外观 tab「加载动画」配置的唯一消费口）：
/// 返回 null = 走调用方骨架屏回退；非 null = 占位 widget。
/// home/vod 的 loadingPlaceholder 传 `LoadingAnim.resolved()` 一处生效两页。
abstract final class LoadingAnim {
  /// 内置素材表：新增内置动图 = 资产入 assets/images/ + 此表加一行
  static const _builtins = {
    'dance': 'assets/images/dance_loading.gif',
    'hudie': 'assets/images/hudie.gif',
  };

  static Widget? resolved() {
    switch (Pref.loadingAnimMode) {
      case 'off':
        return null;                       // 关闭 → PagedVodScrollView 落 SkeletonGrid
      case 'custom':
        final p = Pref.loadingAnimPath;
        if (p.isNotEmpty && File(p).existsSync()) {
          return _CustomAnim(File(p));     // Image.file + LayoutBuilder 自适应
        }
        return const LoadingDance();       // 路径失效静默回落内置 dance（不重写 Pref）
      default:
        // dance 走现有 LoadingDance；其余内置走通用资产壳（表驱动，新增内置
        // = 资产入 assets/images/ + _builtins 加一行 + 此处一个分支）
        return Pref.loadingAnimBuiltin == 'hudie'
            ? const _BuiltinAnim(_builtins['hudie']!)
            : const LoadingDance();
    }
  }
}
```

- `_CustomAnim` 沿用 `LoadingDance` 的 `LayoutBuilder` 口径（`min(240, h)`）+ `fit: BoxFit.contain` 防超大自定义图撑爆；`_BuiltinAnim` 同口径的资产图通用壳（hudie 用），二者可合并为一个带 `ImageProvider` 参数的内部组件；
- 现有 `LoadingDance` 保持不动（dance 分支复用）；
- **实施记录（2026-09-30）**：`_BuiltinAnim`/`_CustomAnim` 已合并为 `_AnimImage(provider)`；`_builtins` map 因 const 限制改为 `_hudieAsset`/`_dance4Asset` 常量 + default 分支 switch 三选（hudie/dance4/回落 dance）；`LoadingDance` 类保留、资产换 `dance_loading.webp`；
- **null 回退语义是现成的**：`PagedVodScrollView` 本就 `ph != null` 才走占位分支，传 null 自然落骨架屏，零结构改动。

### 5.2 调用点（各一行）

`home_page.dart` / `vod_page.dart`：`loadingPlaceholder: const LoadingDance()` → `loadingPlaceholder: LoadingAnim.resolved()`。

> 注意：`resolved()` 非 const，传入时机 = 页面 build。模式切换后外壳需重建到位——外观页改动后 `ThemeUtils.bumpRevision()` 已有的刷新链是否覆盖 PagedVodScrollView 需实施时验证；不覆盖则在模式落盘处对两页做轻量通知（同页 setState 即可，页面常驻 IndexedStack 会在下次进入时重建，多数场景自然生效）。

### 5.3 不变量（回归红线）

- **自愈动画连贯**：自愈窗口 loading 恒 true 的两处逻辑不动——自定义动图同样享受「重试不重播」；
- **占位容器结构不动**：仍 `SliverToBoxAdapter + SizedBox(max(160, 滚动区高)) + Center`，勿回退 SliverFillRemaining（TV/横屏崩溃教训）；
- **browserMode 恒骨架**：`browserMode` 分支优先级高于 placeholder，现逻辑已保证，配置对其无效果属预期。

## 六、外观 tab UI（`appearance_tab.dart` 新节）

- 节位置：「背景图」节之后（同为视觉装饰类），节标题「加载动画」；
- 结构（对齐背景图节范式 `_backgroundSection`）：
  1. **实时预览条**：110 高 ClipRRect 容器内真实渲染当前动画（关闭态显示骨架占位示意），所见即所得；
  2. **选择行**：横向 `ListView`（64 高，同 `_bgOption` 卡片）**5 卡平铺**——「关闭」（block 图标）/「dance」缩略 /「hudie」缩略 /「dance4」缩略（内置三卡点选 = mode=builtin + 切 builtin id）/「自定义」（选中素材缩略，库空时 add_photo_alternate 引导）；
  3. **素材管理条**（仅 mode=custom 展开）：横向缩略列表（首帧 `Image.file` + 选中描边 + 右上角删除角标），末尾「＋添加」格；
- 交互：点缩略=选中即生效（toast「已切换」）；删除双通道——**触摸**：缩略卡右上角删除角标直点→confirm 弹窗；**TV**：焦点选中卡后按**菜单键**（`DsFocusable.onMenu`，现有能力）弹同一确认弹窗（对齐 tv-menu-anchor-pattern「长按废弃改菜单键展开」口径——角标热区小遥控难点）；删文件+移出列表；**删除当前选中项** → 选中指针移到剩余首项，列表空 → mode 回落 `builtin`（dance）并 toast 说明；

### 6.1 TV/遥控焦点适配（铁律级，对齐现有实现）

全节可点控件**必须接 DsFocusable 共享外壳**，范式照抄本文件同页成熟先例 `_colorSwatch`/背景卡（appearance_tab.dart:870/963）：

1. **接法**：`DsFocusable(onActivate: 点选逻辑, focusFill: true, showBadge: false, borderRadius: 10)` + 缩略/色块作实底 child——**实底 child 会完全盖住 InkWell 的焦点底衬**（「28 色块焦点切不动实为焦点在动视觉全无」实锤），焦点描边/光晕必须画外层（DsFocusable 职责）；
2. **选择行/素材条遥控**：背景图横滑选择行是**已验收先例**——同结构照抄即天然可遥控：方向键左右行内遍历 + 行自动滚动跟随（ensureVisible），上下走 SDK 内建几何遍历（ReadingOrderTraversalPolicy band 相交），OK 激活=onActivate；
3. **方向键边界**：分区级方向键语义必须挂 `Focus.onKeyEvent`，**勿依赖 `DsFocusScope.onBoundary`**（2026-09-26 盒子实锤：焦点项的 DsFocusable 自带 DirectionalFocusAction，方向键在焦点项层就被消费，scope 级收不到边界事件）——素材条滚到边缘按左/右的逃逸或困域语义在实施时按设置页「按右取消」先例（a248873）对齐；
4. **焦点视觉仅 isTv 启用**：DsFocusable 全形态统一结构、视觉分支内置——触摸形态无键盘源零影响（红线「焦点框可有但不抢触摸」），勿自写 `if (isTv)` 分叉结构；
5. **焦点色**统一 `AppColors.focusRing`（外观页可覆盖项，与全壳一致）；
6. **id 与焦点分离**：`appearance.loadanim.*` UiActions 是自动化通道（直驱回调，不依赖焦点态），焦点是遥控通道——两套都齐全，自动化验收不经过焦点链路；
7. **验收环境铁律**：isTv 分支行为（焦点框/菜单键删除/行遍历）以 **TV 盒子 盒子真机**为准；tv34 模拟器 isTv 恒 false，只验布局与键事件消费。
- 横屏矮视口：确认弹窗内容限高（`tv-dialog-overflow-fixes` 规范）；本节全部横向滚动列表，无纵向溢出面。

### 6.2 UiActions id（铁律：新控件必须注册）

| id | 语义 |
|---|---|
| `appearance.loadanim.off` | 关闭（骨架屏） |
| `appearance.loadanim.dance` / `.hudie` | 内置两卡点选 |
| `appearance.loadanim.custom` | 切自定义（当前选中项） |
| `appearance.loadanim.add` | 打开 SAF 导入 |
| `appearance.loadanim.item.<i>` | 选中第 i 项自定义素材 |
| `appearance.loadanim.del.<i>` | 删除第 i 项自定义素材（直驱，免确认，自动化通道） |

对齐现有 `focuscolor.*` / `childlock.*` 注册形态（`bindScope`，外观 tab State 持有）。

## 七、边界与降级

| 场景 | 行为 |
|---|---|
| 自定义文件被外部删除 | `resolved()` `existsSync` 失败静默回落内置 dance；下次打开外观页素材条时清理失效路径 |
| mode=custom 但库为空 | 等价内置 dance（`loadingAnimPath` 空串短路） |
| 内置 hudie 资产缺失 | 不可能——随包分发，pubspec `assets/images/` 目录声明保证在包内 |
| 超大 GIF（>10MB） | 导入时拒绝；已入库的不再二次限制——低端盒子帧解码开销由导入门槛兜底 |
| 换模式后首页正在加载 | 页面 build 时才消费 resolved()，当次加载保持旧动画到结束，下次进页生效（可接受，不做热切换） |
| 桌面（Windows） | 配置节照常渲染、功能可用（纯 Flutter 层无平台分支）；桌面冻结条款不涉及——非桌面专属代码 |

## 八、实施清单

1. 资产：`assets/images/hudie.gif` 已就位（`assets/images/` 全量入包目录声明自动覆盖，pubspec 零改动）；
2. `lib/utils/storage_key.dart`（SettingBoxKey 常量）+ `lib/utils/storage_pref.dart`：四键 + setter；
3. `lib/pages/common/states.dart`：`LoadingAnim` + `_BuiltinAnim` + `_CustomAnim`；
4. `lib/pages/home/home_page.dart` / `lib/pages/vod/vod_page.dart`：传参一行替换；
5. `lib/pages/settings/tabs/appearance_tab.dart`：新节 UI（5 卡选择行 + 素材管理条）+ 导入/选中/删除 + UiActions 注册（实施时先 `grep -rn bindScope lib` 查重）；
6. 测试：`test/loading_anim_resolve_test.dart`——resolve() 语义（off→null / dance→LoadingDance / hudie→_BuiltinAnim / custom 有效路径→_CustomAnim / 路径失效→dance 回落）；Pref 键默认值断言。

## 九、验收清单

- [ ] 关闭：首页/点播加载期显示骨架屏（回退形态与历史一致）；
- [ ] 内置 dance：现状动图不变；**内置 hudie**：点选后加载期显示蝴蝶动图（两卡切换即时生效）；
- [ ] 横屏/TV 居中不崩（SliverFillRemaining 教训回归项），dance/hudie/自定义三形态都验；
- [ ] 导入：SAF 选 gif → 立即选中生效；重复导入同名文件各自独立成项；
- [ ] 管理：多素材切换选中；删除非选中项不影响当前；删除选中项回落首项/内置 dance；
- [ ] 自愈：加载失败自愈重试期间动画不从头播（连贯性回归，dance/hudie/自定义都验）；
- [ ] browserMode 源加载仍走文件行骨架，配置不干扰；
- [ ] UiActions 全流程可驱动：关闭/dance/hudie/自定义/添加/选中/删除 id 均命中；
- [ ] **TV/遥控（TV 盒子 真机）**：选择行与素材条方向键遍历+行跟随、OK 选中、菜单键弹删除确认、焦点框视觉可辨（DsFocusable 外层描边）、触摸形态无焦点框抢触摸；
- [ ] `flutter analyze` 0 error + 全量测试绿。
