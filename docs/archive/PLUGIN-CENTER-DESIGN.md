# PLUGIN-CENTER-DESIGN — 插件中心（内部 files 目录安装 + 启停/导入/卸载）

> 状态：背景资料 ｜ 最后更新：2026-12-02
> ⚠️ **本文已退役（2026-12-02，Stage 5e）**：插件中心/市场已随单包化删除，机制不再存在——现行单包内置 py/QJS/MPV/IJK/FFmpeg，无插件安装入口。
> 背景：现插件机制 = 安装独立 APK + 跨包 dlopen `nativeLibraryDir`（docs/plugin/PLUGIN-DESIGN.md）。
> 分发依赖 APK 安装、无启停/卸载管理。本设计把插件安装进应用私有 files 目录，
> 利用 targetSdk=28 保留的 data 目录 dlopen/exec 能力（CLAUDE.md 已知坑区：
> W^X 限制按 targetSdk≥29 生效，28 不受限），形成完整插件生态。

## 一、能力矩阵

| 能力 | 现状 | 本设计 |
|---|---|---|
| 安装 | 安装独立 APK | **导入本地 .apk/.zip** 解包 so 到 `<files>/plugins/mpv/`；APK 直装仍兼容 |
| 启用/停用 | 无（装了就生效） | 插件页开关，停用后内核选择直接回退 Exo |
| 卸载 | 系统设置卸 APK | files 来源：删除目录即卸；APK 来源：引导系统卸载 |
| 多来源并存 | — | files 目录优先于 APK（可覆盖官方插件做自定义构建） |

## 二、技术要点

1. **dlopen 私有目录 so**：动态链接只要求文件可读 + mmap PROT_EXEC；
   Android 10 的 W^X 限制仅按 targetSdk≥29 生效——本项目钉 28 即为此能力（CLAUDE.md）。
2. **APK 解包**：APK 即 zip（`archive` 包已在依赖）。提取 `lib/arm64-v8a/*.so`
   （插件 ABI 只打 arm64，见 CLAUDE.md）。zip 包约定：根下 `arm64-v8a/*.so` 或
   `lib/arm64-v8a/*.so` 任一命中；可选 `plugin.json`（`{"name","version"}`）作元数据。
3. **版本信息**：APK 来源读 `versionName`（既有通道）；zip 来源读 `plugin.json`，
   缺失显示「未知」。
4. **依赖序 dlopen**：沿用 `KernelPluginManager._loadAllSoOrdered`（so 名含
   event_loop 收尾/helper 跳过的既有规则），把根路径参数化为「APK nativeLibraryDir
   或 files 插件目录」。
5. **启停语义**：`Pref.pluginMpvEnabled`（默认 true）。停用 ≠ 卸载：文件保留，
   `ensureMpvLoaded` 直接返回「插件已停用」，KernelFactory 回退 Exo 并 toast。

## 三、目录与清单

```
<app files>/plugins/mpv/
  ├── libmpv.so
  ├── libmediakitandroidhelper.so   （仅 APK/zip 内含时才放；本体已带一份，插件缺失不阻塞）
  └── libmedia_kit_native_event_loop.so
```

## 四、实施清单

1. [x] `lib/services/plugin_center.dart`：`installFromFile(path)`（apk/zip 嗅探 →
   解包 so → 落目录 → 返回安装结果）、`uninstall()`、`detectFilesInstall()`
   （目录存在 + libmpv.so 存在）、`filesPluginDir()`。
2. [x] `KernelPluginManager`：`pluginEnabled` Pref 开关；`ensureMpvLoaded` 前置
   停用检查；加载来源顺序 files → APK（`_loadAllSoOrdered` 根路径参数化）；
   `invalidateInfo()` 同步失效 files 检测缓存。
3. [x] 插件页重构：状态卡（来源/版本/启停 Switch/卸载按钮）+ 导入按钮
   （file_picker：apk/zip）+ 未安装空态（保留重新检测）。
4. [x] 现有 MPV 插件 APK 兼容：APK 已装场景一切照旧；导入同一插件 APK 等效
   「转内部安装」，来源切换不要求重装。
5. [x] 单测：zip 内 so 路径嗅探与解包目标判定（离线，test/plugin_center_test.dart）。

## 五、验收

- 导入本仓库产出的 `DsPlayer-MPV-kernel-plugin-arm64.apk` → 插件页显示已安装（files 来源）
- 开关停用 → 进播放页回退 Exo（toast 提示）；重新启用 → 恢复 MPV
- 卸载（files 来源）→ 目录清除、状态回未安装；APK 来源插件卸载 → 引导系统卸载
- 纯 APK 安装（不导入）路径回归：加载、播放、启停均正常

## 六、风险

- 解包产物损坏（用户选错文件/截断包）：dlopen 失败已有「加载失败，请更新插件包」
  兜底 + 回退 Exo，不影响点播主链路。
- 目标设备 API ≥ 34 对前台/后台无影响（本设计不涉及服务）；若未来 Flutter 升级
  迫使 targetSdk ≥ 29，files 目录 dlopen 将失效（届时插件中心退回 APK 来源）——
  CLAUDE.md 已钉 targetSdk=28，风险可控。
