# 插件市场多架构适配 + 仓库规范化 + 发版流程 PC 化设计

> 状态：背景资料 ｜ 最后更新：2026-12-02
> ⚠️ **本文已退役（2026-12-02，Stage 5e）**：插件中心/市场已随单包化删除，机制不再存在——现行单包内置 py/QJS/MPV/IJK/FFmpeg，无插件安装入口。

## §一 背景与实锤

PC 端插件功能落地后（PC-PLUGIN-DESIGN P0-P2），官方市场形成**多架构并存**格局：nodejs/php/python（Android musl ELF）与 -win 三件套（win32 PE）成对，mediaProxy 双平台**合包**。问题三层：

1. **单向拦截**（2026-10-10 用户实锤）：Android 手机端能看到 win32 插件（php-win 37.9MB）且按钮可点，下载完成后 validatePackage 才报「包内未声明 android 平台的二进制」——纯浪费流量（`isMobileOnlyHere()` 首行 Android 恒 false，反方向零拦截）。
2. **仓库不规范**：存量条目 platforms 大量缺省（mpv/qjs/agent 实际 android-only 却按「缺省=全平台」在 win 端显示可装，下载后 validate 失败——与 1 同型）；mediaProxy 1.2.1 合包实测 `bin/mediaProxy-android`（ELF 2.0MB）+ `bin/mediaProxy-win.exe`（PE 2.4MB）同居——**每个平台都拉着另一平台的死重**；README 条目表/market.json/packages/ 三者人肉维护，数量与版本随时可能对不上。
3. **发版流程过期**：RELEASE.md §三 Windows 节停留在 v0.5.5 口径（还写着「fjs.dll 15MB 随包」），PC 插件时代的新标准（内置 dll 校验 / t4_demo_seed / 崩溃探针 / 无孤儿复查）没有沉淀。

## §二 需求分析（真实需求还原）

用户表述拆解成七层：

1. **下载前拦截（核心痛点）**：不适配当前设备的插件，拦截必须发生在**流量发生之前**（列表按钮/详情页/安装入口三层），而不是下载完 validate 才报错。
2. **默认不可见 + 主动可见的出口**：默认只显示当前设备适配的条目；「全部架构」开关（默认关）打开可浏览全部，但**浏览 ≠ 可装**——不适配条目仍置灰禁装。
3. **判定不能只信索引**：三方市场作者的 platforms 标注不可靠（缺省、错标都可能），apk 条目隐含 android 语义由本体侧兜住；官方仓自己必须全量规范（双保险的本体半边）。
4. **发版流程 PC 化**：RELEASE.md Windows 出包节按新标准重写。
5. **（v2 新增）官方仓全量规范**：所有条目 platforms **显式声明**，零缺省——为后续多平台（linux 等）扩展留手：显式枚举后，加新平台时哪些条目要动一目了然，不靠隐式语义猜。
6. **（v2 新增）禁止多合一**：一个插件条目只面向**一个平台**，包内只含该平台二进制——双平台合包让每个平台都拉着对方的死重（mediaProxy 实测互相拖 2MB+）。拆包成 mediaProxy（安卓64）+ mediaProxy-win（win64）两个独立条目。
7. **（v2 新增）文档对账机制化**：README 条目表 ↔ market.json ↔ packages/ 文件三者的一致性靠**脚本闸门**保证（数量、id、版本、包名、md5、规范六项），不靠人肉——「不能出现数量和版本对不上的问题」。

**边界**：不改安装链本身（validatePackage 平台键终判保持——它是防篡改/防错包的最后防线，UI 预判只是省流量前置）；不动索引 schema（platforms 仍是可选字段，「缺省=全平台」语义为三方兼容保留，只是官方仓自己零缺省）；已装条目豁免平台过滤（防「装过的东西不见了」）。

## §三 平台适配判定模型（本体侧，单一事实源）

现有两个方法收拢为一个对称模型，全部判定从此走：

```dart
class MarketEntry {
  /// 条目是否适配当前设备（显示与安装共用的唯一判定）
  /// - apk 条目：隐含 android 专属（桌面恒 false）——三方 apk 无 platforms
  ///   的兜底语义，官方仓规范后也成立（apk 恒标 ["android"]）
  /// - platforms 缺省：不限平台（恒 true，三方兼容）
  /// - platforms 声明：含当前平台键（android/win32，词表对齐
  ///   BinaryPluginInfo.platformKeyOf）才 true
  bool adaptsToCurrentPlatform();

  /// 不适配时的用户可读原因（徽标/置灰提示文案）
  /// - 桌面 apk / platforms 不含 win32 → 「仅移动端」
  /// - Android platforms 不含 android → 「仅 Windows」（按声明词表生成，
  ///   预留 linux：仅 Linux / 仅 Windows·Linux 等）
  String? platformMismatchLabel();
}
```

- `adaptsToCurrentPlatform` = 现有 `matchesCurrentPlatform` 的语义扩展（吸收 apk 特判）；`isMobileOnlyHere` 收拢改名（调用点三处同步，无行为变化）。
- **Android 分支取值自查**（零变化纪律）：apk 在 Android 现状=可装可显示，新模型 adapts=true 一致；win32 条目在 Android 现状=可装（bug），新模型 false——**这正是要修的**。

## §四 UI 设计（本体侧）

### 4.1 默认过滤 + 开关

市场 Tab 过滤 chips（「全部/可更新/已安装/未安装」）行末新增**开关型 chip**：

- 「全部架构」，默认**关**=只显示 `marketEntryVisible(entry, installed:, abiBlocked:)` 为真的条目——**平台 + 架构两维**（`adaptsToCurrentPlatform()` 且 `!abiBlocked`），**或已安装**的条目；开=显示全部（不适配条目仍置灰禁装）。
- 架构维判定基准 = **宿主进程 ABI**（`DeviceAbis.processAbi`，从 `Platform.version` 解析；dlopen 的硬前提是 so 架构与进程 ABI 一致，**不是设备 abilist**）——32 位壳子默认看不到 arm64-only 插件。`MarketManager.abiBlocked` 由 `probeLocal` 填充（覆盖内置插件条目；三方条目暂无 `abis` 声明字段，缺省放行——待扩展）。
- 持久化 `Pref.showAllPlatformPlugins`（默认 false）；摘要条与 chips 计数按当前过滤口径同步（数字变小是预期，避免与列表割裂）。

### 4.2 开关打开时的不适配条目形态（可见但不可装）

复用 P0 桌面置灰范式，Android 方向对称补齐：列表卡灰底徽标（仅 Windows/仅移动端）+ 按钮置灰显示平台名；详情页 footer 换置灰「仅 xx 端」；`_installOffer` 入口先判适配、不适配 toast 拒绝且**不进下载**（UiActions 直驱/未来新入口的最终防线）。

## §五 安装拦截链（省流量的关键设计）

```
列表按钮置灰 ──→ 详情页禁装 ──→ _installOffer 下载前判定拒 ──→ (下载) ──→ validatePackage 平台键终判
   UI 预判         UI 预判          逻辑兜底（防自动化直驱）                最后防线（防错包/篡改，保持不变）
```

四层职责不同：前三层省流量，第四层校验「包内容与声明一致」，不可互相替代。

**架构维（ABI）复用同一拦截链**：列表默认隐藏（`marketEntryVisible` 的 `abiBlocked` 维，已装豁免）→ `install()` 入口架构守卫（与平台守卫同层，UI/自动化一切直调通道统一拒绝，2026-10-14 落地）。三方条目的 `abis` 声明字段为后续扩展——当前仅内置插件条目（`PluginIdentity.supportedAbis` ↔ marketId）参与判定。

## §六 市场仓规范与迁移（仓库侧）

### 6.1 规范条款（官方仓铁律，对账闸门强制）

| # | 条款 | 说明 |
|---|---|---|
| R1 | platforms **必须显式声明** | 零缺省；数据类（live/server/source）标全平台 `["android","win32"]`，新平台加入时补标（显式枚举=多平台扩展的账本） |
| R2 | platforms **恰好一个平台词** | 禁多合一：一个条目一个平台，包内只含该平台二进制（三方仓不强制，闸门只查官方仓） |
| R3 | 词表 `android` / `win32`（预留 `linux`） | 对齐 BinaryPluginInfo.platformKeyOf |
| R4 | 跨平台插件拆包命名：win 侧 id 加 `-win` 后缀 | 对齐 nodejs-win/php-win/python-win 先例；版本独立线（1.0.0 起版） |
| R5 | md5 必须声明且与包一致 | 防篡改既有铁律重申 |
| R6 | README 条目表逐行对账 | id/版本/包名与 market.json 一致，条目数相等 |

### 6.2 存量迁移（一次性）

| 条目 | 现状 | 动作 |
|---|---|---|
| **mediaProxy** | 1.2.1 双平台合包（实测 android ELF 2.0MB + win PE 2.4MB 同居） | **拆包**：`mediaProxy` 保留 id → `["android"]`，包内只留 ELF，升 **1.2.2**（瘦身 2.4MB，安卓用户正常更新）；新增 `mediaProxy-win` → `["win32"]`，独立版本线 **1.0.0**（内容=1.2.1 的 win 二进制），minApp 0.9.4。构建源=drpy-plugin 仓 market_zip.py 配方改单平台出包 |
| mpv / qjs / agent | import，platforms 缺省 | 补 `["android"]` |
| py / ijk / bundle / ffmpeg / idmplus | apk，缺省 | 补 `["android"]`（R1 全量规范；apk 特判保留为三方兜底） |
| demo-sources / iptv-ccsh / lx-sync / danmu-api / catlib | live/server/source 缺省 | 补 `["android","win32"]` |
| nodejs / php / python 及 -win 系 | 已标 | 无动作 |

**拆包对已装用户的影响**：安卓端 mediaProxy 1.2.2 常规更新无感；win 端已装旧合包（name=mediaProxy）按「已装豁免」仍显示可卸载，新装走 mediaProxy-win——**不做自动迁移**（旧包功能完好，装新卸旧由用户定）。

## §七 对账闸门（市场仓工具，需求 7 的机制化）

市场仓新增 `check_market.py`（发版前必跑，退出码非零=拒绝发布）：

```
校验六项（对应 R1-R6 + 完整性）：
1. market.json 可解析、条目 id 唯一、四要素（id/name/version/url）齐全
2. 每条 url 指向的包存在于 packages/；packages/ 无孤儿文件（在仓无条目引用）
3. 包文件 md5 == 索引声明 md5
4. platforms 全量显式（R1）、恰好一词（R2）、词表内（R3）
5. README 条目表：行数 == 条目数；逐行 id/版本/包名与 market.json 一致
6. 顶层 updatedAt 存在且格式合法
输出：逐项 PASS/FAIL 清单 + 总结（N 条目 N 包，README 对账一致）
```

- 挂接点：本地发布流程步骤化（先跑闸门再 commit）；后续可选挂 GitHub Actions push 校验（本期不做）。
- 本体侧无需配合（闸门是仓库自治）；DsPlayer 仓的 doc_check.ps1 不越界管市场仓。

## §八 发版流程更新（RELEASE.md §三 Windows 节重写草案）

按 2026-10-09/10 PC 插件落地建立的实际标准重写（以下为入库内容草案）：

```markdown
### Windows（v0.5.5 起每次发版必带，x64 便携 zip；PC 插件时代标准 = 2026-10-10 重写）

flutter build windows --release --no-pub   # ~90-210s
python 打便携 zip（pack/dist/DsPlayer-<ver>-windows-x64.zip，同现有内联脚本）

**构建链自检（打 zip 前逐项核对——前两项都是 CMake install 驱动，缺=构建配置被改坏）**：
- [ ] 产物目录有 quickjs_bridge.dll 且 SHA256 == packages/tvbox_native vendored 源件
      （qjs_ultra CI 升 so 双落点：plugin_qjs jniLibs + 本仓 vendored dll，勿只更一头）
- [ ] 产物目录有 t4_demo_seed/（35 文件，T4-PHP 示例种子 PC 兜底；改动种子源
      windows/t4_demo_seed/ 后须完整重建，install(DIRECTORY) 不清理孤儿文件）
- [ ] 产物目录无 fjs.dll 等历史孤儿（构建产物目录只增不减，出包前 ls 复查一次）

**冒烟（分钟级，发版前必跑）**：
- [ ] dart run tool/qjs_crash_probe.dart 1 → 「全部完成，未崩溃 ✓」
      （模块 loader 跨堆释放回归守卫；换 dll 后必跑）
- [ ] 解压 zip → ds_player.exe 起动 ≥1 分钟不闪退；插件中心三 Tab 正常
      （QJS 卡「内置组件」态 + 三运行时槽位）

**回归门禁**：analyze 零问题 + flutter test 全量绿（与 Android 同门）。
**验收包命名**：正式版 DsPlayer-<ver>-windows-x64.zip；开发验收包加后缀
（如 -pcplugin）与正式包区分，勿混入发版资产。
**五资产**：APK×3 ABI + Windows zip + SHA256SUMS。
**市场侧联动**：插件市场有变动时先跑 dsplayer-plugin 仓 check_market.py
对账闸门再发布（见该仓 README）。
```

同步小修：删「v0.5.5 实测 ≈47MB（fjs.dll 15MB …）」过期口径（现 ≈46MB 且无 fjs）；「附件校验」段 `*.exe` glob 改 `*.zip`。

## §九 分期与验收

| 期 | 内容 | 提交 |
|---|---|---|
| P0 | 本体：判定模型对称化（§三）+ 过滤开关与三处置灰（§四）+ 安装兜底（§五）+ 测试 | DsPlayer 仓 |
| P1 | 市场仓：check_market.py 对账闸门（§七）→ 全量补标 + mediaProxy 拆包（§6.2）→ README 对账修复 → 闸门跑绿后发布 | dsplayer-plugin 仓 |
| P2 | 文档：RELEASE.md Windows 节按 §八 重写 + 本设计稿状态回填 | DsPlayer 仓 |

P0/P1 无依赖可并行；P1 内部**先建闸门再迁移**（闸门先按旧数据会红——把红项当迁移清单用，改到全绿即发布）。

**验收清单（用户口径）**：
1. Android 手机：市场默认**看不到** php-win/mediaProxy-win 等 win 条目；开「全部架构」后可见、徽标「仅 Windows」、按钮置灰、详情页无安装钮；
2. Android 手机：apk 类与 android 条目默认可见可装（现状不变）；mediaProxy 更新到 1.2.2 后包体积缩小 ~2.4MB；
3. PC 端：默认看不到 nodejs/qjs/mpv 等安卓条目（补标后）；apk 维持「仅移动端」置灰；mediaProxy-win 可装可用；
4. 开关状态重进 app 保持；
5. UiActions `mktinstall` 直驱不适配条目 → toast 拒绝且**无下载发生**；
6. check_market.py 在发布后的市场仓跑绿（六项全 PASS）；人为改错 README 一行版本号 → 闸门红；
7. analyze 零问题 + 全量测试绿（Android 回归面）。

## §十 风险与边界

- **过滤误伤**：三方市场条目错标 platforms → 该平台用户默认看不到。逃生口=开关（打开可见+详情可看）；安装终判在 validate。本体不做「忽略平台强装」入口（YAGNI）。
- **拆包的存量态**：win 端旧合包已装用户会同时看到「已装的 mediaProxy（标仅 Android，豁免显示）+ 未装的 mediaProxy-win」——真实状态展示，不做自动迁移；安卓端无感。
- **全平台显式的维护成本**：加 linux 平台时全平台条目（5 条数据类）要补标一次——显式账本正是为此（知道要动哪些），成本可控。
- **闸门只管官方仓**：三方仓不强制（缺省/多合一语义为兼容保留），本体侧 adaptsToCurrentPlatform 对三方数据同样工作。
- **发版文档非代码**：RELEASE.md 重写不触发构建；doc_check 地图登记随 P2 处理。
