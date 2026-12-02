# 插件整合包（安装器）设计

> 状态：背景资料 ｜ 最后更新：2026-12-02
> ⚠️ **本文已退役（2026-12-02，Stage 5e）**：插件中心/市场已随单包化删除，机制不再存在——现行单包内置 py/QJS/MPV/IJK/FFmpeg，无插件安装入口。
> 关联文档：`docs/plugin/PLUGIN-DESIGN.md`（插件体系总纲）、`docs/plugin/PY-PLUGIN-DESIGN.md`、`docs/plugin/QJS-PLUGIN-DESIGN.md`

## 一、背景与目标

现有 4 个插件（mpv / python / qjs / agent）均为独立 APK，新用户需要到 Releases 页逐个下载、逐个安装，共 4 轮「下载 → 授权 → 确认」，门槛高。

**目标**：提供一个「整合包 APK」，用户安装这一个包后，由它把内部携带的全部插件 APK 装到设备上；装完后 DsPlayer 插件中心照常出现全部插件（本体现有探测逻辑零改动）。

### 需求决策记录（2026-09-12 用户拍板）

| 决策点 | 结论 |
|---|---|
| 包形态 | **安装器模式**——整合包只是壳，assets 里带的是 4 个单插件 APK 的原样拷贝，安装后设备上就是 4 个独立插件包 |
| 清单构成 | **固定全家桶**——永远含当前全部插件，新增插件 = 发整合包新版本；不做精简包/自选包 |
| 与单包共存 | **按版本来**——整合包在发起安装前比对设备已装版本与内置版本，设备版更高/相同则跳过（系统本身也拒绝降级）；不禁止并存，不引导卸载 |
| 交付范围 | 全链路一次到位（工程 + 打包脚本 + 本体引导 + 真机验证 + 出包到 `pack/dist/`） |

### 为什么安装器模式而不是「能力合一包」

- 本体**零侵入**：最终形态就是现有 4 个单包，dlopen/bindService/assets 固化三条消费链路原样工作，插件中心 4 卡片原样显示。
- 单插件包可继续独立分发/升级，整合包只是「批量初装」的捷径，两条路线互不绑死。
- 代价：安装时用户需在系统确认界面逐个点「安装」（Android 权限模型强制，无法免确认）；整合包装完可卸载（界面提供按钮）释放 assets 占用的空间。

## 二、方案总览

```
用户视角：
  下载 DsPlayer-Plugin-Bundle-<ver>-arm64.apk
    → 系统安装（1 次确认，桌面出现「DsPlayer 插件整合包」图标）
    → 打开整合包 → 授权「安装未知应用」（首次，1 次）
    → 点「全部安装」→ 系统确认界面逐个点「安装」（4 次，已装且不落后的自动跳过）
    → 全部就位 → （可选）卸载整合包
    → DsPlayer 插件中心出现全部 4 个插件卡片

  已装部分单包的老用户：整合包只补缺口/升级落后项，与单包共存无冲突。
```

```
技术视角：
  plugin_bundle（新 gradle 工程，纯 Kotlin 零依赖）
    assets/plugins/{mpv,python,qjs,agent}.apk   ← 构建脚本从各插件工程产物复制（不进 git）
    MainActivity：状态列表 + 全部安装 + 卸载自身
    PackageInstaller session 串联安装（逐个 commit，每个弹一次系统确认）
```

## 三、整合包工程设计（`plugin_bundle/`）

### 3.1 工程骨架

照抄 `plugin_qjs` 模板（AGP 9.1.0 / Gradle 9.3.1 / JDK 24 钉死 / `org.gradle.offline=true` / debug.keystore 签名）：

| 项 | 值 |
|---|---|
| applicationId | `com.dsplayer.plugin.bundle` |
| versionName / versionCode | 独立递增，起始 `1.0.0 / 1`（与子插件版本无耦合，**无双处同步问题**——不携带 plugin.json） |
| minSdk / targetSdk | 24 / 36（安装器只用标准公开 API，与 qjs 同款；**不受**「插件无桌面图标」约定约束——它是安装器，必须有 LAUNCHER 作为用户入口） |
| ABI | 不打 so，`abiFilters` 不需要（assets 的子 APK 自带 arm64 so） |
| 依赖 | 零第三方依赖（framework `Theme.Material.Light` + 线性布局动态 addView） |
| 权限 | `REQUEST_INSTALL_PACKAGES`（唯一） |

### 3.2 子插件清单（固定全家桶，无清单文件）

assets 固定 7 个文件（**文件名固定不含版本号**，版本运行时从 APK 现场读取，杜绝双处同步）：

```
assets/plugins/mpv.apk      ← com.dsplayer.plugin.mpv
assets/plugins/python.apk   ← com.dsplayer.plugin.python
assets/plugins/qjs.apk      ← com.dsplayer.plugin.qjs
assets/plugins/qjs.apk      ← com.dsplayer.plugin.qjs（1.0.2 起 so 含异步桥，同时承接 drpy3 源；fjs.apk 已于 bundle 1.1.0 移除——drpy3 换核 qjs_ultra，见 DR3-QJS-ULTRA-MIGRATION.md）
assets/plugins/agent.apk    ← com.dsplayer.plugin.agent
assets/plugins/mediaProxy-binary.zip  ← binary 插件包（zip 资源，2026-09-15 增补）
assets/plugins/php-runtime.zip        ← PHP 运行时 + t4_demo 种子（zip 资源，2026-09-17 增补）
```

> 清单与 `tools/build_bundle.ps1` 的两个数组（`$plugins` APK 类 / `$binZips` 资源类）
> 一一对应；新增插件按文档 §四「两处各加一行」办理。

- 展示名、包名、图标名以常量表硬编码在 MainActivity（固定全家桶决策，不需要索引 JSON）。
- 版本：`PackageManager.getPackageArchiveInfo(apkPath, 0)` 运行时读。
- AGP 配置 `androidResources { noCompress += "apk" }`：assets 内 APK 以 STORED 方式打包，`openFd()` 可拿精确长度供 session 写入（压缩 asset 的 `available()` 不可靠，这是标准规避法）。
- **binary 插件包例外（2026-09-15，docs/plugin/BINARY-PLUGIN-DESIGN.md）**：zip 不是 APK，
  安装器 ITEMS 清单**不含**它（不走 PackageInstaller，「新增插件两处各加一行」约定
  对 binary 项豁免，只在 build_bundle.ps1 的 `$binZips` 数组 +1 行，来源为
  `pack/plugins/*.zip` 现成产物）；消费由 DsPlayer 端完成——插件页检测 bundle 已装
  且 binary 缺失时出横幅，跨包读 bundle sourceDir 提取 `assets/plugins/*.zip` 走
  `installFromFile` 标准 binary 导入链路（zip 被外层 APK 压缩无碍，DsPlayer 用
  ZipDecoder 读全量字节，不依赖 openFd）。

### 3.3 安装链路（PackageInstaller session 串联）

**预检（每插件安装前逐项）**：

1. **授权预检**：`canRequestPackageInstalls()`（API 26+；24/25 走全局未知来源开关文案）为 false → 引导 `Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES`。
2. **版本预检**（共存规则「按版本来」的落点）：设备已装 `versionName` ≥ 内置 → 状态置「已就位/设备版本更新，跳过」，**不发起安装**。版本比较 = 逐段数字比较（Kotlin 移植 `PluginCenter.compareVersions` 语义，见 plugin_center.dart:282）。
3. **签名预检**：设备已装签名 ≠ 内置签名（`GET_SIGNATURES`）→ 状态置「签名不一致，请先卸载旧版」，不发起（提前拦 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`，避免装到一半报错）。

**安装（逐个串联）**：

```
installNext():
  取列表中第一个 PENDING 项（已跳过/已完成的不算）
  → 无 → 全部结束，显示「全部就位」
  → PackageInstaller.openSession()
  → assets openFd → session.openWrite/write/close（fsync）
  → session.commit(PendingIntent.getBroadcast(显式 setPackage(self), FLAG_MUTABLE))
  → 系统弹确认界面，用户点「安装」
  → 回调 receiver:
      STATUS_SUCCESS          → 该项 DONE → installNext()
      STATUS_FAILURE_ABORTED  → 用户取消 → 该项回 PENDING，串联停止（尊重意图，不继续打扰）
      其他 FAILURE            → 该项置失败文案（toast 文案具体化），串联停止
```

- MIUI 风险面评估：PackageInstaller 的系统确认页不走「自启动」管控（那是 bindService/拉起后台组件的拦截路径），py 插件的 WakeActivity 绕行与本链路无关。
- 刷新策略：**onResume 全量重查**（从系统安装器返回必经 onResume），不注册包变更广播——少一套 receiver 生命周期管理。

### 3.4 界面（零依赖最简）

- 一个 Activity：`ScrollView + LinearLayout` 动态 addView，framework `Theme.Material.Light`。
- 顶部：标题「DsPlayer 插件整合包」+「全部安装」按钮（串联中禁用并显示「安装中 x/4」）。
- 每插件一行：名称 + 内置版本 + 状态行（未安装 / ✓ 已就位 x.y.z / 设备版本更新 x.y.z，跳过 / 签名不一致…）+「安装」单钮（复用同一串联入口，仅安装该行起第一个待装项之后的队列？**否——单钮只装该行**，逻辑同串联单步）。
- 全部完成：底部出现「卸载本安装器」（`ACTION_UNINSTALL_PACKAGE` 自身，释放 assets 空间）。
- 主题色贴 DsPlayer 朱红 `#E23E2B`（安装器无 AppColors 令牌体系，写死常量）。
- 反馈一律 logcat `debugPrint` 可查（沿用本项目 debug 习惯），界面只显示结果状态。

### 3.5 边界与错误处理

| 场景 | 行为 |
|---|---|
| 设备已装同版/更高版 | 预检跳过，显示设备版本（用户决策「哪个版本高用哪个」） |
| 签名不一致（如用户装过其他来源签名的单包） | 预检拦截，提示先卸载旧版 |
| 用户在系统确认页取消 | 该项回待装，串联停止；可再点重试 |
| assets APK 缺失/损坏（getPackageArchiveInfo 返回 null） | 该行显示「内置包损坏」，跳过不阻塞其余 |
| 存储不足 | session 回调 FAILURE_STORAGE，文案「存储空间不足」 |
| 未授权点安装 | 先跳授权设置页，返回（onResume）后用户再点 |

## 四、打包与分发（`tools/build_bundle.ps1`）

一键脚本（PowerShell，与 dev.ps1 同目录）：

```
① 四插件工程依次 gradlew assembleRelease（gradle.properties 已钉 JDK24/offline，零额外处理）
② 复制各产物 app/build/outputs/apk/*release*.apk → plugin_bundle/app/src/main/assets/plugins/<name>.apk
③ plugin_bundle gradlew assembleRelease
④ 复制产物 → pack/dist/DsPlayer-Plugin-Bundle-<versionName>-arm64.apk
```

- `assets/plugins/*.apk` 进 `.gitignore`（产物不进 git）。
- 单插件发新版后的固定动作：重跑脚本 → 整合包自动带上新子 APK（整合包自身 versionName 手动 +1）。
- AGENTS.md 出包约定补充：改插件并出整合包后，`pack/dist/` 同时保留最新单插件包与整合包。

## 五、本体改动（P1，最小集）

| # | 改动 | 说明 |
|---|---|---|
| 1 | `android/app/src/main/AndroidManifest.xml` `<queries>` 补 `com.dsplayer.plugin.bundle`（顺手补 qjs/agent 漏声明） | 当前 targetSdk 28 下包可见性不过滤，此为防未来提升的保险 |
| 2 | 插件中心顶部横幅：检测 bundle 已装 **且** 存在未安装插件 → 显示「插件整合包已就位 · 点此一键安装全部插件」，点击显式拉起 bundle MainActivity；全部装齐或 bundle 卸载则横幅消失。检测走 kernel_plugin 通道新增 `isPackageInstalled`，拉起走新增 `launchMainActivity`（约定目标主 activity 类名 `<pkg>.MainActivity`）。「可升级」不进横幅判定（需读 bundle 内置包版本对比，成本高；bundle 界面内有完整版本对比展示） | 未装 bundle 时无任何痕迹 |
| 3 | `CLAUDE.md`（同步 AGENTS.md）登记整合包约定 | 打包脚本、命名、无 plugin.json 不参与双处同步 |

不做的事（防过度设计）：不给整合包在插件中心建独立卡片/卸载入口（它是安装器不是插件，桌面图标即入口）；不改任何 Manager 探测序；不做在线版本检测。

## 六、测试计划

| 用例 | 环境 | 预期 | 实测（2026-09-12） |
|---|---|---|---|
| 装 bundle → 全部安装 | 雷电模拟器（Android 9，abilist 含 arm64） | 缺口逐个装成 | ✅ python/qjs/agent 串联装成，系统确认页逐个弹 |
| 装齐后重开 bundle | 模拟器 | 全部显示「已就位」 | ✅ 含「全部就位 · 卸载本安装器」按钮出现 |
| 设备版本更高 → 跳过 | 模拟器（恰有历史实验包 mpv 插件 versionName=1.2.5 > 内置 1.0.1） | 显示「设备版本更新，跳过」不覆盖 | ✅ 预检真实数据命中 |
| 全部安装中途取消 | 模拟器（卸载 qjs 造缺口） | 取消后状态回退可重试，其余不受影响 | ✅ FAILURE_ABORTED → 界面回「未安装」 |
| 卸载 bundle | 模拟器 | 卸载成功，4 插件保留 | ✅（修复 REQUEST_DELETE_PACKAGES 缺失后，见 §七） |
| 本体横幅 | 模拟器 + 新 debug 本体 | bundle 已装+有缺口显示横幅，点击拉起 bundle；装齐/卸 bundle 后消失 | ✅ UiActions id `plugins.bundle` 注册，语义点击拉起成功 |
| 安装动作链路 | 雷电模拟器 | 授权/确认 UI 可走通 | ✅（LDPlayer 预授权未知来源，确认页直接弹） |

> **真机备注**：K60 Ultra 当前仅无线 adb 通道，MIUI 对无线安装强制拦（`adb install` 与
> `pm install -r` 均 `INSTALL_FAILED_USER_RESTRICTED`，有线「USB 安装」开关不受控于
> adb）。真机全量验收需插数据线后执行：装 bundle → python 1.0.3（真机已装）应显示
> 「已就位」跳过、mpv/qjs/agent 补装——恰好同时验证共存规则。`pack/dist/` 出包已带
> 全部修复，验收直接用。

Flutter 侧 `analyze`（0 issue）与 `test`（354 过；3 失败均为本地 drpyS :5757 未起的集成用例，与本改动无关）照常通过。整合包为纯原生工程，Flutter 测试覆盖不到，验收以安装器真机/模拟器流程为准。

## 七、风险与备忘

- 整合包体积 ≈ 4 子插件 APK 之和（实测 30 MB：mpv 7.4 + python 16.3 + qjs 3.0 + agent 3.5）；安装完成后卸载 bundle 即释放。文档与 Releases 说明中写明。
- `PendingIntent.getBroadcast` 必须**显式 setPackage**（API 36 上隐式 intent 直接抛异常）；receiver 动态注册并 `RECEIVER_NOT_EXPORTED`。
- session 写入：`openWrite → copyTo → flush → close → session.fsync(out)`（`fsync` 是 `Session` 的方法且**带流参数**；`OutputStream` 本身无 `fsync`，`close` 不保证落盘）。
- noCompress 漏配的症状：`openFd()` 抛 `FileNotFoundException`——见到即查 `androidResources` 配置。
- **「卸载本安装器」必须声明 `REQUEST_DELETE_PACKAGES`（2026-09-12 模拟器实锤）**：仅声明 `REQUEST_INSTALL_PACKAGES` 时 `ACTION_DELETE` 静默不弹确认页（与本体「固化并卸载」同一坑，CLAUDE.md 已知坑复用），补权限即好——新安装器类工程照抄两条权限。
- **串联安装禁走 PM 即时重查推进（2026-09-12 MIUI 真机实锤，勿回退）**：安装 SUCCESS 回调到达时 `getPackageInfo` 可能还查不到刚装完的包（PM 数据库可见性延迟），按「重查待装项」推进队列会误判第一项仍待装 → 死循环重装第一个插件（模拟器 AOSP PM 即时可见所以侥幸全过，真机必炸）。修复：SUCCESS 显式置 `done` 标记推进，`isPending` 首位短路；顺带 PENDING_USER_ACTION 双发防重。见 MainActivity.kt Row.done 注释。
- MIUI 对**无线 adb** 的包安装强制拦（`adb install`/`pm install -r` 均 `INSTALL_FAILED_USER_RESTRICTED`），与 push+pm install 直装配方互救无效——USB 安装开关只认有线场景，真机装 bundle 须数据线。

## 八、实施清单与进度跟踪

| 阶段 | 条目 | 状态 |
|---|---|---|
| A：整合包工程 | `plugin_bundle/` gradle 骨架（照抄 qjs + noCompress + 权限 + LAUNCHER） | ✅ |
| | `BundleItem` 常量表 + 版本比较 + 预检（版本/签名/授权） | ✅ |
| | PackageInstaller 串联安装 + 结果 receiver + onResume 刷新 | ✅ |
| | 界面（列表/全部安装/单行安装/卸载自身/失败文案） | ✅ |
| B：打包脚本 | `tools/build_bundle.ps1`（四插件 → assets → bundle → pack/dist） | ✅ |
| | `.gitignore` 登记 assets 产物 | ✅ |
| C：本体改动 | `<queries>` 补 bundle/qjs/agent | ✅ |
| | 插件中心整合包横幅（检测 + 拉起，UiActions `plugins.bundle`） | ✅ |
| | `CLAUDE.md` 约定登记 | ✅ |
| D：验证 | flutter analyze（0 issue）/ test（354 过，3 失败为无关集成用例） | ✅ |
| | 模拟器全流程六用例（§六，含卸载权限修复） | ✅ |
| | 出包 `pack/dist/DsPlayer-Plugin-Bundle-1.0.0-arm64.apk`（30 MB，含全部修复） | ✅ |
| | **真机 K60 Ultra 全量验收（需 USB 数据线，见 §六备注）** | ⬜ 待线 |
