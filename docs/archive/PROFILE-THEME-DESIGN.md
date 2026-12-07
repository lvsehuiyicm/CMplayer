# 「我的」页主题快捷设置设计（主题模式 + 主题色外置）

> 状态：背景资料 ｜ 最后更新：2026-12-07 ｜ 关联代码：lib/pages/profile/profile_page.dart
> 2.2.12（2026-12-07）已拿掉我的页主题卡：它是设置-外观的重复快捷方式，换主题改去设置 → 外观。本文件仅作历史存档，不再是实施依据。

## 一、背景与目标

- 主题模式与主题色属于**高频调节项**（换口味、白天/夜里切换、配合背景图试效果），目前唯一入口在 设置 → 外观 tab，路径深（我的 → 更多 → 设置 → 外观），参考竞品（影视仓类）均有浅层快捷入口。
- 「我的」页现状：Hero 品牌卡 + 快捷宫格在上、底部锚定菜单在下，**中部 Spacer 大片留白**，需要内容充实。
- 目标：在「我的」页内直接完成 主题模式（亮/暗/跟随系统）与 主题色（色板）两件事，一步直达、改动即生效；其余低频外观项（纯黑 OLED / 动态取色 / 推荐配置 / 界面密度 / 背景图）仍留在设置-外观，不搬家。

## 二、现状盘点（可复用面）

| 项 | 现状 | 位置 |
|---|---|---|
| 主题模式 | `Pref.themeMode`（int=ThemeMode.index）+ `Get.forceAppUpdate()`；SegmentedButton 三段 | `appearance_tab.dart:162-179` |
| 主题色 | `Pref.customColor`（colorThemeTypes 下标）+ `AppColors.applyThemeColor(i)` + forceAppUpdate；28 项（16 纯色 + 12 渐变） | `appearance_tab.dart:197-223`、`lib/models/common/theme/theme_color_type.dart` |
| 动态取色 | 开启时色板被系统色接管：`MyApp.dynamicColorActive` 置灰禁用（IgnorePointer+Opacity 0.45） | `appearance_tab.dart:202-247` |
| 卡片质感规则 | 背景图启用时切毛玻璃（`AppBackground.glassSurface`），文字回 onSurface 体系 | `profile_page.dart:_buildHero` |

## 三、方案

### 3.1 位置与形态（定稿：内联「主题」卡）

放在 **快捷宫格与底部菜单之间的 Spacer 区域**（`profile_page.dart` build 的 Column 中插入），一张卡片内联完成全部调节，**零弹层**：

```
┌──────────────────────────────────────┐
│ 🎨 主题                 更多外观设置 › │  ← 头部行：标题 + 跳设置-外观
│ ┌────────┬────────┬───────────┐      │
│ │ 亮色   │ 暗色   │ 跟随系统  │      │  ← 主题模式 SegmentedButton（同外观页）
│ └────────┴────────┴───────────┘      │
│ 主题色                                │
│ ● ● ● ● ● ● ● ● ◉ ● ● …   (›)     │  ← 单行横滑快速直选（纯色在前、
│                            ↑          │     渐变点画渐变、选中描边打勾）
│                       点 › 弹全量      │
└──────────────────────────────────────┘
      ┌─ 弹窗：居中紧凑圆角卡 ─────────────┐
      │ 🎨 主题色                       ✕  │
      │   ●  ●  ●  ●  ●  ●  ●              │
      │   ●  ●  ●  ●  ●  ●  ●  ← 7×4=28   │
      │   ●  ●  ●  ●  ●  ●  ●    全量      │
      │   ●  ●  ●  ●  ●  ●  ●  ◉=打勾选中  │
      └─────────────────────────────────────┘
       （点遮罩/✕/选中即关）
```

- 卡片质感对齐 Hero 规则：背景图启用时毛玻璃 + onSurface 文字，否则普通 surface 卡。
- **主题模式**：SegmentedButton 三段（亮色/暗色/跟随系统），`showSelectedIcon:false`，与外观页同款组件同款键（`themeMode`），点击 `forceAppUpdate`。
- **主题色双层（2026-09-18 二次拍板：平铺不好看，横滑+弹窗）**：
  - 卡片内 = **单行横滑色带**（色点 ~36，纯色在前、渐变项 `linear-gradient(135deg)` 双色，选中描边+右下角对勾），高频快速直选零跳转；
  - 色带行右侧圆形 **「›」按钮** → **居中紧凑圆角卡弹窗**（2026-09-18 三拍：按参考形态，无标题栏纯色点网格、点遮罩即关；Flutter 落地用 `showDialog` 自定义内容，非底部 sheet），**7 列 × 4 行全量 28 项**，选中打勾、点选即生效并自动关闭；
  - 两处共用同一选中态与写入三件套（put customColor → `AppColors.applyThemeColor` → forceAppUpdate）。
- **动态取色开启时**：色带整体置灰禁用（对齐外观页 IgnorePointer+Opacity），行尾小字「动态取色中 · 在外观设置中关闭」；点卡片该区域跳外观页。
- **「更多外观设置 ›」**：右上文字钮，`Routes.settings` arguments 定位外观 tab，承接纯黑/推荐配置/密度/背景图等低频项。

### 3.2 备选（否决记录）

- **参考图式两行 ListTile + 色板弹层**（主题模式行 trailing 显示当前值；主题色行弹底部色板）：与参考竞品一致，但多一层弹窗交互，且「充实页面」的诉求弱（两行列表占高小、中部依旧空）。不采用。
- **快捷宫格加「主题」磁贴**：入口仍要进二级弹层，一步直达性差；且宫格 4 格布局已满。不采用。

### 3.3 单一事实源约束

本卡**不建任何新状态/新 Pref**，直接读写外观页同键（`themeMode` / `customColor`），行为与外观页逐字一致（含 `AppColors.applyThemeColor` 副作用）。两处入口天然同步——外观页 setState 自刷 + forceAppUpdate 全树重建，「我的」页卡片再次进入时读到的就是最新值，无需同步层（框架发展原则：不为双入口造兼容层）。

## 四、实施要点

- 组件：`_buildThemeCard(context)` 页内私有方法放 `profile_page.dart`（预计 ~120 行，不新建文件）；色点 item 抽 `_colorDot` 私有 Widget。
- 色板选中判定与外观页一致：`Pref.customColor == i`（下标即 colorThemeTypes 序）。
- 卡片行高预算：头部 36 + 分段 40 + 「主题色」标签行 24 + 色带 52 + 内边距 ≈ **190px**（弹窗不占布局）；中部 Spacer 足够容纳。
- UiActions（profile scope 追加）：`profile.theme.more`（更多外观设置）、`profile.theme.mode.light/dark/system`（三段）、`profile.theme.picker`（色板弹窗入口）；色点不注册 id（自动化验收用既有 `theme color:<索引>` 通道驱动后观察，见下）。
- 色带滚动随选中：ScrollController 初始 offset 与 `_applyColor` 后 `animateTo` 都把选中项滚进可视区（选中项在色带中段时初滚可见，勿再让用户找勾）。
- 实施后微调（真机两轮）：底部菜单组「更 多」分组标题删除（用户拍板，为主题卡腾空间）；卡内 padding/间距/分段高/色点尺寸两轮收紧后回放至 10/12、36、35。
- 自动化验收通道复用：debug_automation 已有 `action theme --es arg light|system|dark`；色板验证用 `action tap --es arg theme.mode.dark` 切模式 + 截图对比 Hero/卡片/底栏主色。
- 验收矩阵：亮/暗 × 背景图开/关（卡片质感两态）× 动态取色开/关（色带置灰态）四象限 + 「更多外观设置」落点正确。

## 五、原型

[profile-theme-prototype.html](profile-theme-prototype.html)——可交互：点卡片内模式分段切亮/暗整页换肤；色带横滑直选或点「›」弹 4×7 全量网格，点选即时换全局主题色（Hero 渐变/选中徽标/底栏高亮跟随），右侧面板标注设计要点。原型令牌对齐 `AppColors` 双轨（日场 #E23E2B / 夜场提亮）。
