# 插件市场架构（ABI）适配设计（含 32 位 qjs 补位包）

> 状态：背景资料 ｜ 最后更新：2026-12-02
> ⚠️ **本文已退役（2026-12-02，Stage 5e）**：插件中心/市场已随单包化删除，机制不再存在——现行单包内置 py/QJS/MPV/IJK/FFmpeg，无插件安装入口。

## §一 背景与硬约束

本体出三个 ABI 的包（arm64 / arm32 / x86_64，RELEASE.md「五资产」），而插件生态（引擎类）历史上**只有 arm64 构建**。32 位壳（arm32 包）在市场上的表现 = 引擎插件「看得见、装得上、用不了」或「全部不可见」，两者都不对。

三条硬事实：

1. **dlopen 不能跨位宽**：32 位进程加载不了 64 位 so（ELF class 不匹配），反之亦然。宿主进程内加载的插件（qjs/mpv/fjs/ijk/ffmpeg 的 so 与 dex）必须与宿主**进程 ABI**一致。
2. **判定基准是「宿主进程 ABI」而不是「设备 abilist」**：64 位设备上装 arm32 本体（合法且常见），进程仍是 32 位——arm64 插件照样加载不了。`DeviceAbis`（从 `Platform.version` 解析 VM 构建目标）正是这个口径（lib/services/plugin_center/plugin_descriptor.dart）。
3. **加载形态决定约束**：
   - 宿主进程内 dlopen/dex → 必须匹配进程 ABI（本期统一按此判定，最保守）；
   - 跨进程（py 插件的 AIDL Service）→ 理论上 ABI 无关，本期**保守拦**（与插件中心既有判定一致，放开留后续）；
   - 子进程 exec（binary 服务 nodejs/php/…）→ 与宿主位宽无关（新进程由内核加载），实际取决于设备能力；本期按进程 ABI 保守拦（包全是 arm64 二进制）；
   - 纯资源（agent 的 www 静态包）→ 不限，显式 `[]` 声明。

**系统层面已管的**（不重复造）：纯 32 位设备装 arm64-only APK → `INSTALL_FAILED_NO_MATCHING_ABIS` 拒装；纯 64 位设备装 arm32 APK 同理。应用层要补的是系统不管的窗口：**设备装得上但宿主进程用不了**（64 位设备 + 32 位壳 + arm64 插件）。

## §二 需求口径（用户拍板 2026-10-14）

1. 架构不符的插件：默认不可见（「全部架构」开关关闭时），**安装通道拦截死**（UI/自动化直调都装不上）。
2. 32 位老电视「能看 T4 就够了」——不追求为 32 位补齐全部引擎；但额外提供 **32 位 qjs**（本地源 dr2/dr3 能力）。
3. `abis` 字段：新上架的 apk/so 类插件写清架构；**存量条目缺省（未声明）= `["arm64-v8a"]`**，零改动即适用。

## §三 判定模型（单一事实源）

```dart
class MarketEntry {
  /// abis：词表 arm64-v8a / armeabi-v7a / x86_64 / x86（多值允许）
  /// 缺省 const ['arm64-v8a']（存量语义）；显式 [] = 不限（纯资源）
  final List<String> abis;
  bool abiBlockedOn(String? processAbi);   // null（桌面/未知）恒放行
  String? abiMismatchLabel(String? processAbi);
}

/// 唯一判定出口（列表隐藏 / 卡片置灰 / install 与 _installOffer 守卫共用）：
/// ① 内置插件 descriptor 矩阵（MarketManager.abiBlocked，probeLocal 填充，
///    与插件中心卡同源）；② 条目自身 abis 声明
bool MarketManager.abiBlockedFor(MarketEntry e);
```

内置 descriptor 矩阵与市场条目声明是**互补双处**：descriptor 表达「该引擎支持哪些宿主架构」（qjs 已开放 `{'arm64-v8a','armeabi-v7a'}`，其余引擎仍 arm64），条目表达「这个包是哪个架构的构建」（qjs=arm64、qjs-arm32=v7a）。市场列表的隐藏/置灰/拦截走 `abiBlockedFor`，插件中心的卡片可用性走 descriptor 矩阵，两处对账由内置条目的显式 `abis` 声明保证。

## §四 三层拦截链（复用平台拦截链结构）

```
列表默认隐藏         卡片/详情置灰           _installOffer toast 拒        install() 守卫           包内终判
（marketEntryVisible）（_localState 第 4 位）（UiActions 直驱兜底）      （一切直调通道）        （plugin.json abis + so 目录提取）
```

| 层 | 位置 | 行为 |
|---|---|---|
| 列表 | `marketEntryVisible(entry, installed:, abiBlocked:)` | 「全部架构」关 = 隐藏；**已装豁免**（防「装过的东西不见了」，更新/卸载入口必须可达）；开 = 可见但置灰 |
| 卡片 | `market_tab._localState` 第 4 位 | 文案「当前设备架构不支持该插件」（与插件中心/内核回退同口径） |
| 入口 | `market_tab._installOffer` | toast 拒绝且**不进下载**（流量不发生） |
| 逻辑 | `MarketManager.install()` | 平台守卫同层：`abiBlockedFor` → throw（覆盖 debug_automation mktinstall / 未来新入口） |

## §五 import 安装：按宿主 ABI 提取 + 包内终判

`PluginCenter.installFromFile`（APK/zip 导入，qjs/mpv 等 import 包与文件浏览器手动导入共用）：

1. **提取目录 = 宿主进程 ABI**（`DeviceAbis.processAbi()`，桌面回退 arm64）：32 位壳提 `lib/armeabi-v7a/*.so`、64 位壳提 `lib/arm64-v8a/*.so`；包内没有宿主 ABI 的 so → 报「包内未找到 <abi> 的 .so（插件包架构与当前设备不匹配？）」拒绝。
2. **`soEntryOf` 布局归一**（`lib/<abi>/x.so` 与 `<abi>/x.so` 两形态）统一识别，`inspectImport` 的 so 载体判定不限架构（架构匹配归安装期）。
3. **包内 `plugin.json` 的 `abis` 声明终判**（防错包/错装最后防线）：新包声明自身架构（qjs-arm32 = `["armeabi-v7a"]`），与宿主不符即拒绝；旧包无字段不校验（向后兼容）。
4. 防呆面同步：libpython 特征检测改按**全量条目名**（跨架构时宿主 ABI 的 so 提取为空，不能依赖提取结果）。

## §六 市场仓规范（abis 字段）

| 项 | 规则 |
|---|---|
| 字段 | `abis`，可选数组；词表 `arm64-v8a`/`armeabi-v7a`/`x86_64`/`x86`，**多值允许**（与 platforms 的「恰好一词」不同：一个包可含多架构 so，如 mpv = arm64+x86_64） |
| 缺省 | **未声明 = `["arm64-v8a"]`**（历史存量全是 arm64 构建，用户拍板零改动） |
| 显式空 | `[]` = 不限（纯资源/数据形态：agent） |
| 闸门 | `check_market.py` 第 5 项：声明必须是数组、词表内（缺省不报错）；七项校验全 PASS 才允许发布 |
| 存量显式声明 | `qjs` 补 `["arm64-v8a"]`（与 qjs-arm32 形成对称）；`mpv` 补 `["arm64-v8a","x86_64"]`（保留模拟器原生 x86_64 例外）；`agent` 补 `[]` |

## §七 32 位 qjs 补位包（qjs-arm32 1.0.0）

### 7.1 so 来源与 ABI 核验

- so = qjs_ultra **CI build-20261010-e2cfa2d** 的 `libquickjs_bridge-armeabi-v7a.so`（sha256 `67e520f2f48b2df3…`，4.75MB）——含 1.0.5 的 `qjs_update_stack_top` 与随后的后台泵栈基线刷新；CI 默认四架构 matrix，32 位产物现成，无需本地编译。
- **ABI 契约三方核验**：市场 qjs 1.0.5（arm64）＝ CI arm64 ＝ CI v7a，**67 个导出 T 符号逐一相同**；`tools/qjs_native/check_abi_compat.py --so <v7a>` 过闸（ABI 关键导出齐全 + Dart 绑定同步）。跨包 so 与 Dart 紧耦合铁律（2026-09-20 事故）在此满足：32 位包与 64 位包对 Dart 呈现同一签名面。

### 7.2 宿主侧 NaN-boxing 兼容（**关键前提，DsPlayer 0.9.10 重发版 build 93+**）

32 位下 quickjs 无 `JS_PTR64` → 启用 `JS_NAN_BOXING`：`JSValue` 从 16 字节结构体 `{u, tag}` 压成**单个 uint64**，编码 `JS_MKVAL(tag,val) = (tag<<32)|val`（quickjs.h）。Dart 侧原按 16 字节裸读字段，在 32 位下会错值。`quickjs_engine.dart` 五处改造（对 64 位行为零变化，host dll conformance 15 用例验证过）：

| 项 | 64 位 | 32 位（改造后） |
|---|---|---|
| int 读取 | `u.u64.toSigned(32)`（= u.int32） | 同式（= `JS_VALUE_GET_INT(v)=(int)v` 低 32 位），天然兼容 |
| bool 读取 | `u.u64 != 0` | 改 `toSigned(32) != 0` —— NaN-boxing 下 `JS_MKVAL(1,0)` 高 32 位是 tag，原式会把 false 读成 true |
| float64 读取 | 裸读 `u.d` | 改走 C API `qjs_get_float64` —— 32 位 double 带 `JS_FLOAT64_TAG_ADDEND` 偏移存储 |
| exception 槽位写入 | `{u=0, tag=6}` | `u.u64 = 6<<32`（`_writeExceptionSlot` 位宽分支）—— 否则 C 读到 tag=INT 的 0 |
| 数组 length | `u.u64` | 改经 `_jsToDart` 完整分派 |

（C 侧 bridge 的 32 位适配在 qjs_ultra 仓已完成：`qjs_free_value` 等字段访问已消除，CI 全架构绿为证。）

### 7.3 包制作与上架

- 包结构 = 以 qjs-1.0.5.apk 为模板重建 zip：`lib/armeabi-v7a/libquickjs_bridge.so`（v7a）+ `assets/plugin.json`（`pluginVersion 1.0.0` + `abis: ["armeabi-v7a"]`）+ 其余条目原样。
- 产出：`packages/qjs-arm32-1.0.0.apk`（2,703,741B，md5 `6184819e6baea714b781cee8db467353`）；市场条目 version 1.0.0（**版本独立线**，对齐 nodejs-win「拆包独立版本线」先例）、`minApp 0.9.10`（本改造随 0.9.10 重发版 build 93+ 生效）。
- 双向拦截闭环：32 位壳 → qjs（arm64）隐藏/拦装 + qjs-arm32 可装可用；64 位壳 → qjs-arm32 隐藏/拦装（条目 abis + 包内 abis 双判），qjs 照旧。
- 插件中心：`QjsPluginDescriptor.supportedAbis` 开放 `{arm64-v8a, armeabi-v7a}`——32 位壳装了 qjs-arm32 后卡片**不再误判「架构不支持」**，dr2/dr3/cat 源全可用（与 64 位同源 so，行为一致）。

## §八 边界与未做（记录在案）

- **转译环境保守误判**：雷电类 x86_64 模拟器（houdini 转译 arm64）实际能加载 arm64 插件，但进程 ABI = x86_64 不在声明内 → 判定不支持（列表隐藏）。与插件中心既有判定一致（本就判停用），模拟器非主战场，接受。
- **py 跨进程理论豁免未放开**：py 插件（AIDL 独立进程）在 32 位宿主上机制上可用，本期保守拦（与既有矩阵一致）；放开需要动 descriptor 语义，留待有真实需求。
- **binary 子进程类**：exec 语义本可跨宿主位宽，本期按进程 ABI 保守拦（包全是 arm64 二进制，且 32 位设备大概率无 64 位内核/系统支持）。
- **三方条目无声明 = arm64**：与存量语义一致；错标的三方条目靠「安装期 so 提取 + 包内 abis」两层兜底拒绝，不会装上坏包。
- **32 位引擎矩阵现状**：仅 qjs 有 32 位构建（本次上架）；mpv/ijk/ffmpeg/py 仍 arm64-only，32 位壳对其默认隐藏+拦装（符合「32 位能看 T4 就够了」口径）。后续如需补 32 位 mpv：libmpv 构建仓支持 armv7l，流程同 §7.1（CI 产物 + 换 so + 新条目）。
- **qjs-arm32 尚未真机验收**：用户拍板本轮不做真机（32 位设备/arm32 包端到端待后续；静态面已过：符号闸门 + conformance + 包结构 + 市场闸门）。

## §九 验收清单（本次已过）

1. `flutter analyze` 零问题；
2. 单测：abis 解析（缺省/显式/空/非数组）、`abiBlockedOn` 双向对称、install 架构守卫（注入 32 位 versionSource）、`soEntryOf` 布局归一、PluginMeta.abis；
3. `quickjs_engine.dart` 改造：host dll conformance 15 用例全过（64 位零回归）；
4. 市场仓：`check_market.py` 七项全 PASS（含新第 5 项）；qjs-arm32 md5 三处对账（包 = 索引 = 本地计算）；README 条目表 32 行逐行一致；
5. 符号级：三份 so 67 导出全对齐 + check_abi_compat 过闸。
