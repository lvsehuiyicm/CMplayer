# 插件中心 UI 重构：AppBar 紧凑化 + 服务页摘要条对齐与主题色适配

> 状态：背景资料 ｜ 最后更新：2026-12-02
> ⚠️ **本文已退役（2026-12-02，Stage 5e）**：插件中心/市场已随单包化删除，机制不再存在——现行单包内置 py/QJS/MPV/IJK/FFmpeg，无插件安装入口。
> 原型：`docs/plugin/plugin-center-redesign-prototype.html`（与 services-prototype.html 同一设计语言，动态主题四档）

## 一、问题清单（现状实锤）

| # | 问题 | 定位 | 截图/代码证据 |
|---|---|---|---|
| P1 | **服务页摘要条与下方卡片宽度不对齐**：摘要条横向 margin 为 0（全宽贴边），卡片列表横向 padding 12dp | `services_tab.dart` `_summaryBar` `margin: fromLTRB(0, 12, 0, 12)` vs `ReorderableListView(padding: fromLTRB(12, 0, 12, 96))` | 真机截图：摘要条左右各比卡片宽 12dp |
| P2 | **摘要条缺乏主题色适配**：底色 `surfaceContainerLowest`（中性白/灰面板），与全页主题色语言（tonal 卡/主题色数字徽标）脱节 | 同上 `color: cs.surfaceContainerLowest` | 同上 |
| P3 | **AppBar 标题缺失感**：`title: Text('插件')`，右侧 5 个动作位（授权管理带字 + 4 图标）挤占，页面名称简短且返回键旁视觉重心在按钮堆 | `plugins_page.dart` build AppBar | 真机截图：左侧无标题观感 |
| P4 | **授权管理按钮形态突兀**：唯一带文字的 `TextButton.icon`（folder_open 16 + 「授权管理」12 号字，占 ~110dp），与右侧 4 个纯图标 IconButton 混排，宽度不齐且弱化 | 同上 `TextButton.icon(_manageStoragePermission)` | 同上 |

## 二、设计原则

1. **对齐体系单一事实**：页面横向 gutter 统一 **12dp**——摘要条、卡片列表、空态、横幅全部同边距（根除 P1 类问题；后续新组件照此）。
2. **主题色令牌化**：面板类组件（摘要条/横幅）一律 `cs.primaryContainer` 底 + `cs.onPrimaryContainer` 前景，强调数字用 `cs.primary`——四档动态主题（朱红/商务蓝/竹青/黛紫）下自然跟随，禁止写死中性白。
3. **AppBar 动作位节奏**：标题 + 「1 个突出主操作（tonal 填充）+ N 个等权图标操作」；纯图标操作统一 20dp 图标 + tooltip 保留文字语义（无障碍/长按提示）。
4. **交互零变更**：本重构纯视觉层——全部 UiActions 语义 id、按钮行为、弹层流程不动（`plugins.perm`/`plugins.saf`/`plugins.import`/`plugins.rescan` 等原样保留，仅宿主控件形态变化）。

## 三、AppBar 重构（解 P3/P4）

| 项 | 现状 | 重构后 |
|---|---|---|
| 标题 | `插件` | **`插件中心`**（返回键旁页面全名，与「我的 → 插件中心」入口文案一致） |
| 授权管理 | TextButton.icon 带文字（~110dp） | **`IconButton.filledTonal`**（40dp 圆形 tonal 底：`primaryContainer` 底 + `onPrimaryContainer` 图标，全页唯一填充态动作位——「明显突出」由形态对比实现，不靠文字）；图标 `Icons.folder_open`；tooltip「授权管理」 |
| 文件夹授权（SAF 手动） | IconButton `create_new_folder_outlined` | 保留，标准图标按钮（tooltip「文件夹授权（SAF）」） |
| 导入插件包 | IconButton `file_download_outlined` | 保留（tooltip「导入插件包」；导入中转圈态不变） |
| 重新检测 | IconButton `refresh` | 保留（tooltip「重新检测」） |
| 本地网关 | IconButton `lan_outlined` | 保留（tooltip「本地网关」） |

- 宽度核算：返回 48 + 标题「插件中心」(~76) + tonal 40 + 4×40 + 右边距 16 ≈ 340dp ≤ 392dp 视口 ✓（小屏 360dp 亦放下）
- 排序即优先级：**授权管理（tonal 突出）→ 导入 → 重新检测 → 本地网关 → SAF**（SAF 是授权管理的手动兜底入口，排末位；导入高频紧随主操作）
- 图标语义微调建议：授权管理与 SAF 两个 folder 系图标并列易混——授权管理改用 `Icons.verified_user`（授权语义），SAF 保留 `create_new_folder_outlined`（选目录语义），一并在此定稿

## 四、服务页摘要条重构（解 P1/P2）

| 维度 | 现状 | 重构后 |
|---|---|---|
| 宽度 | 全宽贴边（margin 0） | **横向 margin 12dp**（与卡片同 gutter，左右严格对齐） |
| 底色 | `surfaceContainerLowest` 中性白 | **`cs.primaryContainer`**（主题色 tonal 底，四档主题跟随） |
| 文字 | `onSurfaceVariant` 灰 | `cs.onPrimaryContainer`；**数字用 `cs.primary` 加粗**（运行中 N 的 N 与总数字） |
| 导入/导出 | 默认前景 TextButton.icon | `onPrimaryContainer` 色（tonal 底上对比度足够）；图标 16 号不变 |
| 高度/圆角 | 高 ~44 / 圆角 16 | 不变（节奏保持） |
| 空态 | 无服务时不显示摘要条 | 不变（空态时引导按钮承担入口） |

- 布局结构不变：`运行中 N · 共 M`（左）+ 导入/导出（右）单行
- 实施映射：`_summaryBar` 的 `margin` 改 `fromLTRB(12, 12, 12, 12)`、`color` 改 `cs.primaryContainer`、文字/按钮配色按上表——单函数改动，无结构变化

## 五、全页一致性细节（顺手收敛，不做大改）

1. **插件 Tab 卡片区**：现状已统一 PluginCard 模板（近白卡 + 主题色图标/徽标），仅确认卡片间距 8dp 与页面 gutter 12dp 不动——**卡片本体不在本次范围**（2026-09-14 统一卡片刚收敛过，避免反复重构）。
2. **整合包横幅**：已是 `primaryContainer` tonal 底 ✓（摘要条重构后与其语言一致，正好呼应）。
3. **空态**：图标/文案中性 outline 色保留（空态刻意弱化，主按钮 FilledButton 已主题色）。
4. **FAB**：`FloatingActionButton` 默认 primaryContainer 底 ✓ 不动。
5. **TabBar**：默认主题着色（选中 primary + 指示条）✓ 不动。

## 六、交互不变项（实施红线）

- 全部 UiActions 语义 id 原样保留：`plugins.perm`（授权管理）、`plugins.saf`、`plugins.import`、`plugins.rescan`、`plugins.bundle`、`plugins.bundle.binary`、`plugins.services`、`services.*`、`svc.*`——宿主控件从 TextButton 换 IconButton 不影响 id 绑定（id 绑回调不绑控件）
- 弹层流程（导入确认/重检确认/网关信息）不变
- 服务页启停/拖动排序/打开 Web 不变

## 七、任务拆解与验收清单

| # | 任务 | 验收 |
|---|---|---|
| 1 | AppBar：标题「插件中心」+ 授权管理 IconButton.filledTonal（verified_user）+ 动作排序调整 | 真机：392dp 与 360dp 屏均不换行不溢出；tooltip 正常；UiActions 全 id 可用 |
| 2 | 摘要条：margin 12 对齐 + primaryContainer 主题色适配 | 真机截图：摘要条左右边与卡片严格对齐；四档主题切换跟随（重点验黛紫/竹青对比度） |
| 3 | 收尾：文档状态推进 + ROADMAP + changelog（随下次发版） | `doc_check` warn 通过 |

## 八、开放问题（实施前确认）

1. 授权管理图标 `verified_user`（盾形，授权语义）vs 保留 `folder_open`（现状，目录语义）？（建议：verified_user——与 SAF 的 folder 系图标区分开，这正是「图标明显突出」的一部分）
2. 摘要条数字是否加「个」量词（运行中 2 个 · 共 3 个）？（建议：不加，保持短句节奏）
3. 插件 Tab 的卡片本体是否纳入后续迭代（图标底色 tonal 化等）？（建议：本次不动，卡片 2026-09-14 刚统一过）

## 九、实施记录（2026-09-16，真机验收通过）

- **改动面**（纯视觉层，交互零变更，全部 UiActions id 原样保留）：
  - `plugins_page.dart` AppBar：标题改「插件中心」；授权管理 TextButton.icon（folder_open+文字）→ `IconButton.filledTonal`（`Icons.verified_user`，tooltip「授权管理」）；动作排序调整：授权管理（tonal）→ 导入 → 重新检测 → 本地网关 → SAF。
  - `services_tab.dart` `_summaryBar`：margin `fromLTRB(12,12,12,12)`（与卡片同 gutter）；底色 `surfaceContainerLowest` → `primaryContainer`；正文 `onPrimaryContainer`、数字 `primary` 加粗（w700）；导入/导出按钮 `TextButton.styleFrom(foregroundColor: onPrimaryContainer)`。
  - 顺带能力：`debug_automation.dart` `theme` action 扩展 `color:<索引>` 分支（外观页同款 customColor 写入 + applyThemeColor + forceAppUpdate）——补上「外观 swatch 无 id 无法自动化切主题色」的自动化缺口。
- **真机验收**（Redmi K60 Ultra / 1080x2400，热重载会话 + DebugAutomation）：
  - AppBar：标题「插件中心」+ tonal 盾形按钮突出，四图标一行无溢出；360dp 小屏按 §三 宽度核算（340dp ≤ 360dp）有 20dp 余量，未另行实测。
  - 摘要条：左右边与下方卡片严格对齐；主题色跟随验证三档（影院红 0 / 绿色 1 / 深紫 12——覆盖验收要求中的竹青/黛紫近似色），tonal 底上数字加粗与按钮前景对比度均良好。
  - 交互红线：`plugins.services`（切服务 Tab）、`plugins.perm`（授权管理）经语义 id 触发实测正常；弹层/启停/拖动排序未动。

## 十、统一 UI 调整（2026-09-17，PLUGIN-CENTER-UNIFY 原型定稿实施）

三 tab 化后顶部动作按归属拆分，添加类入口统一 FAB（对照表见 plugin-center-unify-prototype.html 侧栏）：

- **插件 tab 顶部**：授权管理（全页唯一 tonal 填充位）→ SAF 授权 → 重新检测（殿后）；导入插件包撤下转 FAB、本地网关移出；
- **服务 tab 顶部**：仅本地网关（网关服务于进程服务/MCP 场景）；添加服务 FAB 维持（由 ServicesTab 内部迁至 plugins_page 的 Scaffold floatingActionButton 统一管理，位置与 Scaffold FAB 对齐）；
- **市场 tab 顶部**：仅刷新市场；顶部加号移除转 FAB（`showMarketAddSheet` 顶层化，FAB 与 `market.add` id 共用）；
- 联动机制：`MarketManager.addSource/updateSource` 成功后触发 `cacheSignal`，市场 Tab/插件卡片自动重建（FAB 与 AppBar 刷新不再依赖 MarketTab scope 存活）；
- UiActions id 全部保留（`plugins.perm/saf/rescan/import`、`market.add/refresh`、`plugins.services/market/plug`），自动化路径不变；真机三 tab 截图验收通过。
