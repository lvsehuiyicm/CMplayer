# 插件市场（Plugin Market）设计

> 状态：背景资料 ｜ 最后更新：2026-12-02
> ⚠️ **本文已退役（2026-12-02，Stage 5e）**：插件中心/市场已随单包化删除，机制不再存在——现行单包内置 py/QJS/MPV/IJK/FFmpeg，无插件安装入口。

## 一、目标与范围

插件中心新增第三个 Tab「**市场**」：用户添加市场（一个索引 JSON 直链——在线 https 地址或本地文件路径），即可浏览市场收录的插件元数据并**在线安装**，替代「下载包 → 文件管理器 → 手动导入」的多步流程。

### 1.1 已拍板决策（2026-09-16 用户确认）

| 决策点 | 结论 |
|---|---|
| 包类型范围 | **两类都支持**：应用内导入型（静默安装）+ APK 直装型（标注「需系统安装」，引导授权） |
| 多市场同 ID 冲突 | **合并展示 + 择优**：同一 ID 只显示一项，版本取最高；详情可看全部来源并切换安装 |
| 官方市场 | **预置**（用户可删除/禁用）；仓库 = 用户 GitHub 账户下新建 `hjdhnx/dsplayer-plugin` |
| 更新联动 | **插件 Tab 卡片显示「有更新」**：本地版本低于市场版本时卡片 hints 提示，可跳市场更新 |
| 官方市场实施顺序 | **先本地市场配置跑通**（本地 JSON 文件市场全链验收），**没问题才上 GitHub** 建仓预置 |

### 1.2 非目标（一期不做）

- 插件评分/评论/截图等富内容（索引 JSON 只承载元数据）
- 自动静默更新（更新一律用户手动触发，安装动作可见）
- 市场间同步/去重以外的智能推荐
- 桌面端（Windows）市场页（对齐插件中心「桌面无插件」现状，Tab 仅 Android 渲染主体）

## 二、市场索引 JSON Schema

市场 = 一个 JSON 文件。标准 JSON（我方或源仓库产出），解析走 `JsonUtils.parse`（json5 容错兜底）。

```json
{
  "name": "DsPlayer 官方插件市场",
  "desc": "官方维护的插件分发索引",
  "updatedAt": "2026-09-16",
  "plugins": [
    {
      "id": "mediaProxy",
      "name": "媒体代理服务",
      "author": "hjdhnx",
      "desc": "为播放提供媒体代理与重定向能力，以子进程方式运行。",
      "version": "1.0.3",
      "type": "import",
      "size": 8231822,
      "url": "packages/mediaProxy-1.0.3.zip",
      "md5": "27766c564d9467d3b06a41db5a53605e",
      "tags": ["网络", "服务"],
      "changelog": "修复若干问题"
    }
  ]
}
```

### 2.1 字段表

| 字段 | 必填 | 说明 |
|---|---|---|
| `name` | ✓ | 市场名（添加市场后展示；用户可覆盖备注名） |
| `desc` | | 市场描述 |
| `updatedAt` | | 索引最后更新时间（展示用，不参与逻辑） |
| `plugins` | ✓ | 插件条目数组，可为空数组 |
| `plugins[].id` | ✓ | **唯一身份**，本地已装判定锚点（见 §三） |
| `plugins[].name` | ✓ | 展示名 |
| `plugins[].author` | | 作者 |
| `plugins[].desc` | | 描述（列表两行截断，详情全文） |
| `plugins[].version` | ✓ | 语义化版本（`PluginCenter.compareVersions` 口径，数字段逐段比较） |
| `plugins[].type` | ✓ | `import` = 应用内导入（zip/apk 走 `PluginCenter.installFromFile`）；`apk` = APK 直装（系统安装器） |
| `plugins[].url` | ✓ | 包下载地址：**绝对 URL** 或 **相对索引文件的相对路径**（§2.2） |
| `plugins[].size` | | 字节数（展示「大小」用，缺失则不显示） |
| `plugins[].md5` | | 包校验和（32 位 hex）；**存在则下载后强制校验**，不符即拒装（防篡改）。官方仓库 8 包全量声明 |
| `plugins[].tags` | | 标签数组（展示用） |
| `plugins[].changelog` | | 本版更新说明（详情弹层展示） |
| `plugins[].minApp` | | 最低宿主版本要求（`Constants.appVersion` 比较，低于则安装按钮置灰提示） |
| `plugins[].delisted` | | **下架标记**（2026-10-17）：`true` = 已下架——**条目与包保留在仓库不删**（已装用户本地记录/徽标匹配不受影响，去标记即恢复上架）；客户端 `MarketManager.merged()` 单点过滤，市场列表/统计（`MarketIndex.visibleCount`）/更新检查一律排除。缺省/false 恒上架 |
| `plugins[].delistedNote` | | 下架备注（理由/替代建议；仅记录——条目不在市场 UI 展示，保留供未来「已装条目的下架提示」消费）。首个用例：iptv-ccsh（源站卡顿，推荐沙盒自建 ysp） |

未识别字段忽略（向后兼容加字段）。

### 2.2 相对路径解析

`url` 非 `http(s)://` 开头时，按索引来源解析为绝对地址：

- 索引是 `https://host/a/b/market.json` → 相对路径解析到 `https://host/a/b/<url>`；
- 索引是本地文件 `/storage/emulated/0/market.json` → 解析到同目录 `/storage/emulated/0/<url>`。

相对路径让市场仓库可整体迁移（换域名/换镜像零改动）。

## 三、本地安装判定

**原则：不新造判定机制**，完全复用现有 `PluginDescriptor.probe()` 双通道 + `BinaryPluginManager.scan()`，市场 id 与现有身份对齐。

### 3.1 id 规范与判定映射

| 市场 `id` | `type` | 本地判定来源 | 本地版本 |
|---|---|---|---|
| `mpv` | import/apk | `PluginDescriptors.mpv.probe()` | max(filesMeta.pluginVersion, apkMeta.pluginVersion) |
| `py` | **apk** | `PluginDescriptors.py.probe()` | apkMeta.pluginVersion |
| `ffmpeg` | **apk** | `PluginDescriptors.ffmpeg.probe()` | apkMeta.pluginVersion |
| `qjs` | import/apk | `PluginDescriptors.qjs.probe()` | 同 mpv 口径 |
| `agent` | import/apk | `PluginDescriptors.agent.probe()` | 同 mpv 口径 |
| `<binary 插件名>`（如 `mediaProxy` / `nodejs` / `php`） | import | `BinaryPluginManager.scanned` 按 `name` 匹配 | `info.version` |
| 其他未知 id | import | 视为未安装（安装后按现有扫描逻辑自然出现在插件页） | — |

内置五插件 id 与 `PluginDescriptors` 注册表 key 一一对应；binary/运行时插件 id = 包内 `plugin.json` 的 `name`（与 `BinaryPluginInfo.name` 同源）。**规范要求市场条目 id 必须与包内 `plugin.json` 身份一致**——导入安装后本地扫描到的名字即 id，天然闭环。

- 「有更新」= 本地已安装 && `compareVersions(市场版本, 本地版本) > 0`；
- ABI 门控沿用 `DeviceAbis`：进程 ABI 不在插件支持矩阵内时条目标「设备架构不支持」，按钮置灰；
- `minApp` 不满足时按钮置灰提示「需升级 App 至 vX.Y.Z」。

## 四、多市场合并与择优

- 启用的市场索引拉取后按 `id` **归并**：一项一插件；
- **择优**：同 id 多条目保留 `compareVersions` 最高版本的条目作为默认来源；版本相同则按市场添加顺序取先者；
- 条目角标「N 个来源」→ 详情弹层列出全部来源（市场名 + 版本 + 更新时间），可**切换来源安装**；
- 禁用/删除市场后重新归并（该市场条目退出择优池）。

## 五、数据持久化与刷新策略

### 5.1 存储（GStorage setting box）

| 键 | 内容 |
|---|---|
| `marketList` | `[{id, url, name?, enabled, addedAt}]`——用户市场列表，顺序即添加顺序 |
| `marketCache:<市场id>` | `{raw, fetchedAt}`——**最后成功拉取的索引原文**；离线/拉取失败时回落展示缓存并标注「缓存于 HH:mm」 |

- 索引原文不落 Hive 结构化字段（schema 会演进），存原文按需 `JsonUtils.parse`。

### 5.2 刷新策略

- 进入市场 Tab：启用市场**并行拉取**（超时 10s/个），任一失败不阻塞其他，失败回落缓存 + toast 汇总；
- 手动刷新按钮：同上强制重拉；
- 安装动作**不自动刷新索引**（装的是用户此刻看到的版本）；
- 官方市场 seed：`marketList` 为空时首次进入市场 Tab 自动写入官方市场（enabled=true），用户可删除/禁用，删后不再复活。

## 六、安装通道

### 6.1 导入型（`type: import`）——全应用内，零系统授权

```
下载（dio，进度百分比 loading）→ md5 校验（声明即强制）→ cache 临时文件
→ PluginCenter.installFromFile(path)   ← 现有路由：binary/so 特征/agent-ui 自动分流
→ 各 Manager invalidate（对齐 _import 的失效面：Kernel/Qjs/Agent/Binary 扫描）
→ 插件中心 _query(refresh) + 市场页状态重算 → toast 结果
```

与手动导入 `PluginsPage._import()` 同链路，**无新安装逻辑**。

### 6.2 APK 直装型（`type: apk`）——系统安装器

现有 py 引擎即此类。需要新增：

1. **Manifest**：`<uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES"/>`；
2. **FileProvider**：新增 provider（authorities `${applicationId}.apkprovider`，导出 cache-path），供系统安装器读取下载的 APK；
3. **Kotlin 通道**：`com.dsplayer/kernel_plugin` 通道新增 `installApkFromCache`（path → `FileProvider.getUriForFile` → `ACTION_VIEW` + `FLAG_GRANT_READ_URI_PERMISSION` 拉起安装器）；同通道新增 `canInstallUnknownApps`（`canRequestPackageInstalls()`）与 `openUnknownAppSettings`（`ACTION_MANAGE_UNKNOWN_APP_SOURCES`）；
4. **流程**：下载到 cache → 未授权「安装未知应用」先引导系统设置页（回来续装）→ 拉起安装器 → 用户手动确认 → 回 app，`didChangeAppLifecycleState.resumed` 已有自动刷新（补 `invalidate`）。

UI 上 APK 型条目固定带「需系统安装」标签，安装确认弹窗注明需跳系统页。

### 6.3 安装守则

- 下载走 dio（复用现有 HTTP 层 `IOHttpClientAdapter`）；进度 `SmartDialog.showLoading` 显示百分比，取消即中止请求；
- 同一条目**安装互斥**（按钮 busy 态），跨条目可并行；
- 安装前若该 id 本地已装且市场版本 ≤ 本地版本：按钮置灰「已安装」，不给重复安装入口（重新安装走插件页导入）。

## 七、UI 设计

### 7.1 Tab 结构

`TabBar` 长度 2 → 3：`插件 ｜ 服务 ｜ 市场`，默认仍插件页。顶部动作按 tab 归属拆分（PLUGIN-CENTER-UNIFY 原型，2026-09-17 实施统一 UI）：市场 Tab 顶栏仅「刷新市场」；「添加市场」为右下角常驻 FAB（与服务页添加服务/插件页导入插件包统一形态，顶层函数 `showMarketAddSheet` 供 FAB 与 `market.add` id 共用）。

### 7.2 市场页布局（自上而下）

1. **摘要条**（对齐服务页 summary bar 形态）：`N 个市场 · M 个插件 · K 个可更新`，右侧「管理市场」入口；
2. **过滤 chips**：`全部 / 可更新 / 已安装`（单选，默认全部）；
3. **条目卡列表**（一插件一卡）：
   - 头部：主题色圆角图标（首字母）+ 名称 + 状态徽标（`import` 无标 / `apk` 型「需系统安装」tonal 小标签 / 多来源「N 源」角标）；
   - 元信息行：`作者 · vX.Y.Z · 1.2 MB · 来源市场名`；
   - 描述两行截断；
   - 底部动作行：右侧主按钮按状态切换——`安装`（filled tonal）/ `更新`（filled，primary 高亮）/ `已安装`（outlined 置灰）/ `不支持`（置灰 + 原因）；
4. **空态**：无市场 → 引导卡「添加你的第一个市场」+ 官方市场一键添加按钮；有市场但索引全空 → 「该市场暂无插件」。

### 7.3 弹层

- **详情弹层**（`showAppSheet`）：完整描述 / changelog / 全部来源列表（可切换选中）/ 安装按钮；
- **添加市场弹层**：地址输入（https 直链或本地绝对路径）→「拉取验证」（成功读 `name` 回填展示 + 插件数预览）→ 确定；
- **管理市场弹层**：市场列表行（名称 / URL 截断 / 插件数 / 启停 Switch / 删除）。

### 7.4 UiActions 语义 id（真机自动化铁律）

| id | 动作 |
|---|---|
| `market.add` | 打开添加市场弹层 |
| `market.manage` | 打开管理市场弹层 |
| `market.refresh` | 手动刷新 |
| `market.tab` | 切到市场 Tab |
| `market.filter.<x>` | 过滤 chips（all/update/installed） |
| `market.install.<条目id>` | 安装/更新该条目 |
| `market.detail.<条目id>` | 打开详情弹层 |

### 7.5 插件 Tab 更新联动

`_query` 后用**缓存索引**（不发网络）比对内置五插件 + binary 扫描名：市场有更高版本 → 对应卡片 hints 追加 `PluginCardHint('市场有新版本 vX.Y.Z，可到「市场」页更新', highlight: true)`。只在市场 Tab 打开过（有缓存）后生效，不引入插件页网络依赖。

## 八、官方市场仓库（阶段二，本地跑通后执行）

- 仓库：`hjdhnx/dsplayer-plugin`（public，gh cli 已就绪：`gh repo create hjdhnx/dsplayer-plugin --public`）；
- 结构：

```
market.json            # 索引（§二 schema）
packages/              # 包文件（market.json 内相对路径引用）
  mediaProxy-1.0.3.zip
  nodejs-1.0.0.zip
  ...
README.md              # 市场说明 + 索引格式文档（第三方自建市场参考）
```

- **索引 URL 候选**（预置常量单点，真机实测择优）：
  1. `https://raw.githubusercontent.com/hjdhnx/dsplayer-plugin/main/market.json`
  2. `https://cdn.jsdelivr.net/gh/hjdhnx/dsplayer-plugin@main/market.json`（国内可达性通常更好；⚠️ 分支引用有 CDN 缓存，索引推送后可能滞后数小时，更新后主动刷缓存：浏览器访问 `https://purge.jsdelivr.net/gh/hjdhnx/dsplayer-plugin@main/market.json` 一次即可，2026-09-17 实测 purge 后立即同步 8 条目）
  3. 大包可改走 GitHub Release 附件直链（无 raw 限制，`url` 写绝对地址即可，schema 天然支持）；
- **首批内容**：现有可分发件——mediaProxy zip、nodejs/php runtime zip、mpv/qjs/fjs 导入型 zip、agent ui zip、py 引擎 APK（type=apk）；
- 预置 URL 常量放 `lib/services/plugin_market/` 单点，验收时若 raw 不可达直接切 jsdelivr。

## 九、实施阶段

| 阶段 | 内容 | 验收 |
|---|---|---|
| P0 数据层 | 市场模型/存储/拉取缓存/归并择优/本地判定（纯 Dart，单测覆盖 schema 解析、归并、版本比较、相对路径解析） | `flutter test` |
| P1 市场 Tab UI | 三 Tab 改造 + 摘要条/chips/条目卡/三弹层 + UiActions | 热重载会话截图 |
| P2 安装通道 | import 下载安装全链 + apk 通道（权限/FileProvider/Kotlin） | 真机：本地文件市场装 mediaProxy zip（静默）+ 装 APK 型（系统页引导） |
| P3 更新联动 | 插件卡片「有更新」hints + 详情来源切换 | 真机：降版本包制造更新态 |
| P4 官方市场 | gh 建仓 `dsplayer-plugin` + 首批包上传 + market.json + 预置 URL + 真机在线安装验收 | 真机走在线直链安装全链 |

**P0–P3 全部以本地市场配置验收**（sdcard 放一个 market.json + packages/ 目录），P4 在其全部通过后执行（用户拍板顺序）。

## 十、风险与边界

- **索引不可达**：回落缓存 + 明示「缓存于」时间；官方市场域名（raw/jsdelivr）国内可达性 P4 真机实测定案；
- **包投毒面**：市场是用户显式添加的信任源（同 T4 源配置同级）；md5 校验（官方仓库全量声明）+ 导入链路现有魔数/穿越/平台校验全数生效，不新增绕过口；
- **GitHub 限流**：raw 直链匿名限额 60 次/h/IP，个人规模足够；jsdelivr 兜底；
- **MIUI 安装拦截**：APK 型走系统安装器与「未知应用」授权，无静默面；镜像限制与 py 插件自启动管控同类，用户引导解决；
- **桌面端**：市场 Tab 不渲染主体（对齐插件 Tab 的 `_desktopNote` 模式）。

## 十一、实施记录（2026-09-16）

**P0 数据层**：`lib/services/plugin_market/market_model.dart`（MarketSource/MarketEntry/MarketIndex/MarketOffer/MergedMarketEntry + resolveMarketUrl，纯模型）+ `market_manager.dart`（sources 持久化 `marketList`、索引缓存 `marketCache:<id>`、probeIndex/refreshAll/merged/probeLocal/install、官方 seed）。单测 `test/plugin_market_test.dart` 11 项（schema 容错/四要素/相对路径/归并择优/hasUpdate/roundtrip）。

**P1 UI**：`market_tab.dart`（摘要条/过滤 chips/条目卡/详情/添加/管理三弹层，UiActions `market.*` scope 随弹层生命周期绑解）+ `plugins_page.dart` 三 Tab 改造（AppBar actions 随 tab 切换：市场页=添加/刷新，经 `UiActions.invoke` 转发 MarketTab scope）。

**P2 安装通道**：import 走 `PluginCenter.installFromFile` + 全管理器 invalidate；apk 新增 Manifest `REQUEST_INSTALL_PACKAGES` + FileProvider（`${applicationId}.apkprovider`，cache-path）+ kernel_plugin 通道三方法（`installApkFromCache`/`canInstallUnknownApps`/`openUnknownAppSettings`，MainActivity.kt）。

**P3 联动**：`installedSignal`（安装完成）与 `cacheSignal`（ensureLoaded/refreshAll/probeLocal 后）两个 ValueNotifier → 插件中心 `_query` 刷新；`_marketHints(marketId, localVersion:)` 吃各卡片现成本地版本（零重复探测），七卡接入。

**P4 官方市场**：仓库 https://github.com/hjdhnx/dsplayer-plugin （public，market.json + packages/ + README）。首批：mediaProxy 1.1.0 / nodejs 1.0.0 / php 1.0.0（import zip）+ py 1.0.7（apk）。宿主机实测 raw 与 jsdelivr 均 200。

### 模拟器自测记录（雷电 127.0.0.1:5555，x86_64 转译；真机全程不在线）

三 Tab 切换与 AppBar 动作切换；官方 seed；添加本地 sdcard 市场与 http 在线市场（索引名回填）；列表徽标（需系统安装/N 源）/ABI 门控（py 条目「不支持」与插件页降级卡同口径）；mediaProxy 静默安装（1.0.9）；市场升版后「更新」按钮 + 真实更新到 1.1.0；插件卡「市场有新版本」hint；管理弹层启停/删除；APK 型确认弹窗 → FileProvider 拉起系统安装器（伪造 zip 条目触发「解析软件包时出现问题」= FileProvider 链路验证通过）；**在线下载安装**（卸载 mediaProxy → 市场安装 → dio 下载进度 → 已安装）。发现并修复 4 个真 bug：①`_marketHints` 原依赖 probeLocal 数据（插件 tab 不跑该探测）→ 改吃卡片现成本地版本；②ensureLoaded 缓存回填后无通知（首渲染竞态）→ cacheSignal；③MarketTab dispose 未 unbindOwner；④管理弹层 toggle 回调闭包捕获 bind 时 `s.enabled` 旧值（重复取反恒停用）→ 实时读取。

### 遗留（真机在线后验收）

- 真机访问 raw/jsdelivr 在线安装全链（模拟器 NAT 不经宿主机代理，GitHub 系在模拟器内不可达；用 `adb reverse` + 本地 http 服务验证了同一条 dio 下载链路）
- APK 直装型真机端到端（真 APK 进系统安装确认页；模拟器仅 py 条目且被 ABI 门控拦）
- ~~引擎类（mpv/qjs/fjs/agent）导入型 zip 制作与上架~~（注：`fjs` 条目已于 2026-09-27 下架，drpy3 并入 qjs 1.0.2，见 DR3-QJS-ULTRA-MIGRATION.md） **已完成（2026-09-17，APK 形态直装；2026-09-21 起 mpv/qjs 已随版本迭代同步上架）**
- DebugAutomation 直驱 action（marketadd/marketrefresh/marketdel）为自测辅助通道，随包保留

### minApp 门控补全（2026-09-16 补记，自测验收同日完成）

设计 §三 的 minApp 消费逻辑补齐：`MarketEntry.minAppBlocked(appVersion)` 纯判定（复用 `PluginCenter.compareVersions`，minApp 未声明恒放行）；市场卡 `_localState` 在 ABI 门控后检查，不满足时提示行「需升级 App 至 vX.Y.Z」+ 按钮置灰文案「需升级」（与 ABI 的「不支持」区分）；`_installOffer` 对 UiActions 直驱路径兜底拦截（toast 同文案）。单测 3 项（未声明/逐段比较含 1.10 vs 1.9/非数字段兜底），共 14 项全过；模拟器实测：market.json 声明 `minApp: 99.0.0` → mediaProxy 卡置灰显示「需升级 App 至 v99.0.0」+「需升级」按钮。

### 管理市场编辑能力增补（2026-09-16，用户反馈补设计）

§7.3 管理市场原设计仅有启停/删除，缺单市场编辑入口（用户反馈）。增补：行内 ⋮ 菜单（对齐服务页形态）=「编辑名称/地址」+「复制地址」；编辑弹层名称留空 = 回退自动命名（拉取成功取索引 name），地址变更走 `MarketManager.updateSource`——同址去重、清缓存重拉、**拉取失败且无可用缓存回滚原地址**；UiActions `market.edit.<id>`（scope marketedit 随弹层绑解）+ `market.toggle/del` 同 scope。模拟器验收：⋮ 菜单、编辑表单预填、保存 toast、管理列表刷新全过。

## 十二、GitHub 加速代理（2026-09-17 实施）

市场功能内的 GitHub 域直链（索引拉取 + 包下载）可经代理前缀加速。入口：管理市场弹层底部「GitHub 加速代理」单选 chips。

### 规则

- **内置候选**（`MarketManager.githubProxies`，排序即推荐序）：`https://gh-proxy.playdreamer.cn/`（playdreamer，实测二进制转发稳定完整 ~733KB/s）、`https://github.catvod.com/`（catvod，实测 JSON 稳定但 zip 偶发截断需重试）；另含「直连」（默认）与「自定义…」（用户输入前缀，缺尾斜杠自动补）。
- **重写规则**（`MarketManager.applyGithubProxy`）：仅当 URL 命中 GitHub 域（`github.com/` / `githubusercontent.com/`）且代理非空时重写为 `<proxy><url>` 前缀拼接；自建服务器等直链、本地路径不受影响。
- **消费点**：`probeIndex`（索引拉取）与 `install`（包下载）统一走该重写；索引缓存存原文（重写只发生在请求时，切换代理即时生效无需迁移缓存）。
- **存储**：`Pref.marketGithubProxy`（'' = 直连）。

### 验收（2026-09-17）

- 宿主 curl：两代理转发 market.json 均 200 完整（1.2s 级）；playdreamer 完整下载 mediaProxy zip 2MB（733KB/s），catvod 偶发截断（335KB/204KB，重试可完整）——排序依据。
- 真机（Redmi K60 Ultra，debug 包）：直连拉取失败（预期）→ 管理市场选 playdreamer → 刷新后官方市场 4 插件全部拉取渲染（含 minApp/需系统安装徽标/已安装判定）。单测 +3（直连与非 GitHub 域原样/前缀拼接与尾斜杠归一/本地路径不受影响），共 17 项全过。

## 十三、插件图标（2026-09-17 实施并真机验收）

### schema 增补

- `plugins[].icon`（可选）：图标地址，绝对 URL 或相对索引文件的路径（如 `icons/mpv.png`）；未声明则 UI 回落首字母占位。
- 数据层：`MarketOffer.resolvedIconUrl`（构造时 `resolveMarketUrl` 相对解析 + `applyGithubProxy` 代理重写；每次 `merged()` 现算，切换代理即时生效）；`MergedMarketEntry.iconUrl` 取 best 来源。
- UI：条目卡 42dp 图标 = `T4Image`（磁盘缓存，`cacheWidth: 84`），placeholder/无 icon 回落首字母色块（`_initialBadge`）。

### 市场级 logo（2026-09-17 增补）

索引 JSON 顶层新增 `logo` 字段（相对索引路径或绝对 URL）：管理市场弹层的市场行头像优先用它（`MarketManager.sourceLogoUrl` 相对解析 + 代理重写，每次现算切代理即时生效），未声明或加载失败回落首字符占位。官方仓库已声明 `logo: icons/market.png`；fjs 换上专属图标（原与 QJS 共用）。⚠️ 图标/索引内容更新而 URL 不变时，T4Image 缓存不会失效（市场图标内容更新建议换文件名）。

### 官方仓库全量上架（8 条目）

`hjdhnx/dsplayer-plugin`：新增 `icons/`（8 枚 png）与 `packages/` 4 个引擎 APK（mpv 1.0.1 / qjs 1.0.0 / fjs 1.0.0 / agent 1.0.0，包内 plugin.json 均 installMode=import，installFromFile 按 so 特征/kind 自动路由落盘）。8 条目 = mediaProxy/nodejs/php/py + mpv/qjs/fjs/agent，全部带 icon。真机验收：gh-proxy.com 代理下 8 条目图标全部在线加载成功。
### 代理实测补充（2026-09-17 七代理横评）

用户收集的 5 个代理 + 原 2 个逐一实测（索引/图标/zip 三项）：**gh-proxy.com 最快最稳**（索引 0.78s、图标 0.54s、zip 完整 961KB/s）→ 内置默认；playdreamer 稳定次之；catvod 偶发 502/520 截断备选；ghfast.top 302 后大文件截断、ghproxy.cc 超时、ghps.cc 404、gh.ddlc.top 429——后四者实测不可用未内置。默认值 = `kDefaultGithubProxy`（storage_pref.dart，与 githubProxies 首项锚定）。

### MD5 校验与详情展示（2026-09-17 实施并真机验收，用户需求）

校验字段由 sha256 切换为 **md5**（用户点名；市场防篡改场景 md5 足够，生态刚起步无兼容包袱）：

- **强制校验**：条目声明 `md5` 即下载后 `crypto.md5` 比对，不符 toast「包校验失败（md5 不符，文件可能被篡改），已放弃安装」拒装；官方仓库 8 包全量声明（`md5sum packages/<包名>` 可复核）；
- **详情展示**：详情弹层每个来源行显示完整 MD5（等宽字体截断）+ 一键复制按钮（toast「MD5 已复制」）；
- **真机验收**（K60 Ultra）：详情正确显示 `MD5 27766c…3605e` 并可复制；伪造错误 md5（全 0）的条目安装被正确拒装（toast 实证）；正确 md5 安装通过。

## 十四、官方仓库条目集与版本同步纪律（2026-09-21 增补）

### 当前收录（36 条目 = 在架 33 + 已下架 3，2026-10-21 对账）

| 类别 | 条目 |
|---|---|
| env（环境，18） | mediaProxy · mediaProxy-win · nodejs · nodejs-win · proot · php · php-win · python · python-win · py · mpv · mpv-win · ijk · ffmpeg · qjs · qjs-arm32 · qjs-win · agent |
| app（应用，18） | lx-sync · danmu-api · epg-tool · demo-sources · catlib · idmplus · aigw · raccoon · zhipu-gw · go-music-dl · OpenList · frp · filebrowser · filebrowser-arm32 · clash-meta ／ **已下架**：~~bundle~~ · ~~iptv-ccsh~~ · ~~mtmanager~~ |

> 本表是快照（版本号以市场仓 `market.json` 为唯一事实源，README 条目表为准镜像）；
> 数量/条目变动随上架/下架同步此表（对账口径 = `check_market.py` 条目数 + 分类计数）。
>
> **下架机制（2026-10-17 起，`delisted` / `delistedNote`）**：下架 = 在条目上加
> `delisted: true` 并写明原因，**条目与 `packages/` 分包一律保留不删**；客户端
> `MarketManager.merged()` 单点过滤，列表/来源归并/更新检查全壳一致隐藏，已装用户的
> 本地安装记录与徽标匹配不受影响；去标记即可恢复上架。当前下架三项：`bundle`
> （包内子插件版本落后单包）、`iptv-ccsh`（源站卡顿）、`mtmanager`（无再分发授权）。

### python 运行时（2026-10-04 上架 1.0.0，musl 独立进程）

区别于 `py`（Chaquopy APK，进程内爬虫源）：`python` 是 binary-runtime zip
（CPython 3.12.15 musl + Alpine loader 显式调用），对齐 nodejs/php 服务形态——
`服务`页 spawn 独立进程跑 T4 HTTP 服务。插件卡专属「依赖管理」动作
（`lib/services/binary_plugin/py_runtime.dart` + `py_deps_sheet.dart`）：
pip 安装（清华/阿里/官方镜像，OneShotRunner 流式日志）装进随包
site-packages（shim sitecustomize 同目录，免 PYTHONPATH）；卸载按
dist-info/RECORD 逐文件删。Android 适配三件全在随包 sitecustomize.py：
DNS shim（无 /etc/resolv.conf → 公共 DNS 直连 + getprop 探测 + 网关兜底
+ UDP→TCP 回退）、CA bundle（SSL_CERT_FILE）、py.sh wrapper 自愈
（pip/multiprocessing spawn sys.executable 的 INTERP 不存在问题）。
配套本体：installFromEntries 对 runtime 包 bin/ 下 ELF 统一补执行位
（binaries 声明只覆盖 loader 一个文件）、PyT4-demo 预设服务
（ServiceDemo.pyT4Preset，端口 5758）、debug_automation 三通道
（plugininstall / pydeps / services demo:python）。上游与配方：
python-build-standalone aarch64-musl install_only_stripped + Alpine musl
apk（构建材料缓存在构建机 `tmp/pybi/`，`plugins/python-runtime/build_zip.py`
可复现，裁剪 80→65MB / zip 23.4MB）。fastapi 不可用（pydantic-core 无
musl aarch64 wheel）；Flask/标准库路由可用（真机 pip 装 flask 3.1.3 验证过）。
详细实验记录见记忆 `musl-python-android-experiment`。

### source 源码包（2026-09-28 新增 type，应用类）

本地源集合分发形态（`kMarketTypeSource`）：zip 包内顶层目录与四个本地源
扫描目录（`sdcard/dsplayer/spider/dr2|dr3|hipy|js`）**同名直落位**，安装 =
`MarketManager.installSourcePackage` 覆盖式解压 + setting 安装记录
（`market_source_<id>` 存版本，已装态/更新判定消费，对齐 live 的
marketVer 口径）；进对应本地源页自动扫描入库，无需通知刷新。包根可选
`source.json` manifest（对齐 server.json 惯例）`{"dirs":[...]}` 声明目录
白名单，缺省全解压。**打包坑（实锤）**：7-Zip 默认按本地代码页（GBK）
写 zip 中文文件名且不带 UTF-8 flag，端内 archive 库解出乱码源名——分发
包必须用 UTF-8 文件名工具打包（Python zipfile 自动设 flag；已用 Dart
archive 解包验证）。

### import（binary 服务）条目 id↔name 兜底判定（2026-10-03 增补）

binary 类条目（`type=import` 走 binary 通道的服务包）的「已安装/有更新」
判定此前纯依赖一个隐式契约：**市场条目 `id` 与包内 `plugin.json` 的 `name`
逐字相等**（本地实体按 name 落盘/键控，市场卡片按条目 id 查表）。三方作者
无从得知该约定即翻车（JMWpower 市场实锤：条目 id `duoju_lite_green`/
`lanmei_lite` 下划线 vs 包内 name `duoju-lite-green`/`lanmei-lite` 连字符
→ 装完恒判「未安装」、永不提示更新）。现补两层兜底（probeLocal 内，
live/server/source 各有安装态特判不进此分支）：

1. **归一化匹配**（`marketIdMatchKey`：小写 + 剔除 `-`/`_`/空白）：id 与
   name 仅分隔符/大小写差异即命中——**存量已装用户零重装恢复识别**；
2. **安装记录反查**（`market_import_<id>` 存包内 name+version，安装成功
   时由 `installFromFile` 返回的包 name 落键）：id 与 name 完全无关的条目
   凭记录对上（**新装生效**）；记录仅在本地 scan 结果仍含该 name 时才判
   已安装（实体已删即感知卸载）。

记录键与 `market_apk_<id>`/`market_source_<id>` 统一为 `market_<type>_<id>`
模式。`svc-mkt-<id>`（server 条目）**不改名**：它是 ServiceManager 服务
配置实体 id（非 setting 记录键），改名 = 存量用户已建服务配置失配，纯
命名收益不抵迁移成本。市场作者仍建议条目 `id` 与包内 `name` 保持一致
（一级命中路径，探测最快且无歧义）。

引擎类条目版本随插件升版同步（**第三处同步**，见 AGENTS.md 约定）：改
`plugin_*/app/build.gradle.kts` + `assets/plugin.json` 后，还须把新包与
`market.json` 的 `version`/`size`/`url`/`md5`/`changelog` 一起更新并推送
`hjdhnx/dsplayer-plugin`——漏这步客户端永远显示旧版本、装不到新包。

当前引擎版本：**mpv 1.0.2**（DASH 原生播放，内核 1.2.6）、**ffmpeg 1.0.2**
（2026-09-28 新增：FongMi/media fork 的 decoder_ffmpeg so 载体——Exo 内核
FFmpeg 音视频软解兜底，需本体 v0.6.2+ media3 切 fork 版后生效，**apk 直装**；
1.0.1 补载 NDK C++ 运行时 libc++_shared.so——真机实锤 FongMi 编的
libavcodec 等动态依赖它，缺失时 dlopen 直接失败；1.0.2 修软解纯色闪屏——
Flutter SurfaceProducer 的 ANativeWindow 默认 1x1，GLES 渲染器渲染前按帧
尺寸协商 buffer（media 仓 707f7b5，小米真机 1920x816 实证））、**qjs 1.0.5**
（vc6，2026-10-01 `86013e8`：so 升 qjs_ultra `975e55b3` 新增 `qjs_update_stack_top`
导出——isolate 线程迁移后 quickjs 栈检查基线漂移的假爆栈根治，dr3 引擎 worker
isolate 化（DsPlayer `2424fb9`）的前提；**worker 化本体（v0.7.8 起）必须配 qjs
≥ 1.0.5**，旧本体不调用新符号不受影响）、**py 1.2.1**（vc23，2026-10-13
性能重构（「源忙」根除）：读方法 home/homeVod/category/search/detail 绕
实例锁并发执行——切分类新请求立即执行，此前旧分类长任务占锁致新请求等
10s 报「源忙」的瘫痪路径物理消除；热路径零锁化（每调用 INFO 全参日志/
实例键 Path.resolve+sha256 重算/全局管理锁×3/O(n) LRU 遍历全部消除，对标
FongMi 直通设计；写敏感方法 play/proxy/action/init 保持锁串行、等待
10s→3s。需 DsPlayer `303e96f8`+ 配套——源检测 py 桶并发 8）、**python-win
1.2.1**（2026-10-13 同日：引擎构建期共享自动继承全部优化 + PC 独有三修
——worker 源文件三次 stat 探测改 dict 缓存/每请求 stdout 日志静音/Dart 端
HTTP keep-alive 连接复用）；此前 **py 1.1.6**（vc21，2026-10-10：T3 桩
代理地址跨源污染根修——`_PYUTIL_PROXY` 模块级全局此前仅在源创建时写一次，
任何一次空 proxyUrl 的源创建（网关未就绪窗口）清空全局、污染此后所有源的
getProxyUrl()，改为实例携带 proxy_url + 每次调用前刷新；1.1.5（vc20，
2026-10-10）：localProxy 大载荷槽文件直传根修——`_invoke` 引用未定义 env_str
（NameError 被 except 静默吞）致 slotDir 恒空，≥64KB proxy 体恒走 base64
IPC ×1.33 膨胀，修复后写槽文件回 file://；此前 1.1.4（vc19，2026-09-30：编程调试 execCode 通道——AIDL 双份末尾
append（engine>=1.1.4），执行任意 Python 片段：stdout/stderr 捕获进
envelope 全量走 fd 二通道（无 Binder 1MB 上限）、work_dir 进 sys.path[0]
并临时 chdir、base.spider/pip 预装与源加载同环境、`_result` 赋值 → 控制台
⇒ 行；配套本体「编程调试」页（PLAYGROUND-DESIGN.md），旧本体不受影响
（新事务码仅新本体调用）；此前 1.1.3（vc18，2026-09-29：存储读权限三件套
恢复——文件浏览器式本地源在插件进程内列目录/读文件必需；1.1.2（vc17）：
并发与自愈批次——①实例锁带上限 `LOCK_WAIT_TIMEOUT=10s`：同源被长任务
（整盘扫描/无超时网络）占锁时后续调用快速报忙返回，不再在锁上排 30s 长队
堆积；②`_create_spider` 持占位后在**全局锁外**执行（持锁创建曾让其他源
全部调用堵在缓存查询上）；③修复 `unloadSource` 逐出通道**自设计起静默
空转**——Kotlin 对模块对象调 `evict_script`（实例方法）恒 AttributeError
被 runCatching 吞掉，deleteLocal/超时自愈的逐出从未生效过，补模块级包装
后打通；④宿主配套：调用超时自动单飞逐出该源实例（`evictInstanceOnce`，
重载得全新模块类/实例锁，源立即恢复——「繁忙很久救不回」根治）+ bridgePool
2-4→8 线程（单源连环超时不挤占其他源分发）。真机闭环：楔死场景切其他
py 源 429ms 不受拖累、切回楔死源 229ms 秒恢复；此前 1.1.1（vc16，
2026-09-29：
BaseSpider 构造期禁走 `self.log` 虚分发——`__init__` 改模块级 `_log` 直调；
子类重写 log 并引用 `super().__init__()` 之后才赋值的属性时构造中断实例
残废（hipy 源资源管理.py 实锤 `AttributeError: debug_mode`；T3 官方基类
构造期不调 log，上游 drpy-node 同款已同步修 0111ed8）；此前 1.1.0（vc15，
2026-09-28：大响应
callBigFile 通道——AIDL 末尾追加新方法，源方法响应超 Binder 1MB 回包上限时
经 PFD 落宿主临时文件，上限=内存，db 版大列表源不再报错，旧本体不调新通道
不受影响；抗杀保活配套开关在本体插件页 py 卡片，绑定 BIND_IMPORTANT，激进
ROM 不再冻杀 py 进程，默认关维持后台压权；此前 1.0.8/vc13 修第三方
`__init__` 源 t4_api 注入丢失——漫蛙等图床源 getProxyUrl 恒空致代理图死链；
localProxy 二进制体 base64+toBytes=1 规范化，IPC JSON 通道不支持 bytes，
图片解密类源曾全部「Object of type bytes」报错）、
**ijk 1.0.1**（2026-09-26：UA 透传修复——IJK n4.3 的 `headers` 字典 option
不生效到 HTTP 请求头，部分 CDN/防盗链源拒默认 UA 报 400（mgtv 实锤），
UA 改走 `user_agent` 协议级 AVOption 直达；真机 mgtv 源三内核验收通过）、
**ijk 1.0.2**（2026-10-07：电视协议白名单修复——桥 `applyOptions` 透传
FORMAT 类 setOption，`protocol_whitelist` 注入放行 rtmp/rtmps/rtsp/srt。
两层坑：ffmpeg 编译白名单默认不含 rtmp 系（`Protocol not on whitelist`
黑屏）；**Java 层 `setDataSource(url, headers)` 对 rtmp URL 强写默认白
名单**（format-opts 字典顺序实锤恒为最后写入项），注入须在其后覆盖。
真机 mediaMTX 彩条流 PREPARED 出图。配合本体：电视 rtmp 频道 Exo 缺省
自动切 MPV/IJK 预判选核，见 PLAYBACK-COMPAT-DESIGN §三）、
**agent 1.1.0**（2026-09-25：NextChat v2.12.4→v2.15.8 升级重打；plugin.json
新增 `injectCompat` 注入兼容声明——网关按它选配置注入模板，老本体遇更高
版本包降级手动配置引导横幅，见 AICHAT-REMOTE-DESIGN §六.6）。

### 发布核对清单（每次上架必做）

1. `md5sum packages/<包名>` 与 `market.json` 声明值**逐字节一致**（三处对齐：
   市场包 = `pack/dist/` 产物 = 索引声明）；
2. 同名文件绝不重传（代理/CDN 缓存致 md5 校验假失败），改版本即换文件名，
   旧版本包删除（git 历史留档）；
3. 刷顶层 `updatedAt`；
4. `README.md` 条目表同步版本与包名（该表是第三方自建市场的参考口径）；
5. 推送后拉远端 raw 复核（`curl .../market.json` 看版本/updatedAt 是否为新值）——
   多代理节点缓存不一致时，客户端可能仍读到旧索引（`updatedAt` 是唯一判据）。

### DASH 相关（mpv 1.0.2）

libmpv 重编入 `ff_dash_demuxer`：上游构建的 ffmpeg 未编 `libxml2`，而
`dash_demuxer_deps="libxml2"` 是硬依赖，`--enable-demuxer=dash` 被静默跳过
（详见 `PLUGIN-DESIGN.md` §7.1）。上架前本体侧需同步删除「DASH 源自动降级
Exo」逻辑，否则降级逻辑会先于插件生效把 DASH 源拦去 Exo。
