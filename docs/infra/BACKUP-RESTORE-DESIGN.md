# DsPlayer 数据加固 + 备份与恢复机制设计

> 状态：部分实施（代码 B1–B5 全量落地：G1–G8 加固 / BoxBackup 六箱 L1 / BackupService zip 备份恢复全流程；2026-10-15 审计整改：server 树入包 + 还原后 ServiceManager/MarketManager 重载 + webStore section + §5.5 失效描述修正；真机验收八条待做——强杀 10 次/覆盖安装/跨设备迁移/覆盖导入/损坏注入自愈/拔 USB/Provider 拒删/卸载保留数据） ｜ 最后更新：2026-10-15 ｜ 关联代码：lib/utils/box_backup.dart、lib/services/backup/

配套原型：[backup-restore-prototype.html](backup-restore-prototype.html)（备份中心 / 恢复预览 / 结果报告四屏，可交互）。

---

## 一、背景与目标

多台设备的用户反馈「数据丢了」——接口配置、观看历史、收藏等莫名消失。经代码现状排查（§二），所有实锤丢失共同根因是：**hive 的追加帧写模型 + 进程死亡恰逢写盘 → box 文件损坏 → hive_ce 的自恢复 = 整箱静默清空（"Recovering corrupted box."，不抛异常）**。现有防护（site 三层 / history 两层）只覆盖 2/10 个 box。

本设计两件事：

1. **加固（防丢）**：把已知的数据重置/丢失路径逐一封堵（G1–G8）；
2. **备份与恢复（可救）**：建立用户级全量备份机制——覆盖接口配置、收藏、历史、外观配置、插件、服务、市场等全部用户数据，支持自动快照 + 手动导出/导入 + 跨设备迁移。

设计原则（对齐 CLAUDE.md「框架发展原则」）：复用已验证的 HistoryBackup/SiteBackup 范式做通用化收敛，零新依赖（zip 用既有 `archive: ^4.0.0`），不做云同步。备份 = **zip 包落 `/sdcard/dsplayer/backup/`**（用户文件管理器可直接拷走，卸载不丢），包内 `manifest.json` 人类可读。

---

## 二、丢失根因分析（代码现状取证）

### 2.1 实锤案例

| 案例 | 现象 | 根因链 |
|---|---|---|
| site box 整箱清空 | 重装/强杀后接口配置全丢 | pm 杀进程撞 site 写盘 → 损坏 → hive_ce 静默清空（已由三层防护闭环） |
| history 22 份 corrupt | 小米真机 20 天累积 22 份隔离文件 | 播放中每 5s record，进程死亡概率最高的 box（已由 HistoryBackup 兜底） |
| 2026-09-26 强杀清空历史 | 历史整箱消失 | 同上，促成 HistoryBackup 实施 |
| `install -r` 后 release 源配置丢过一次 | 覆盖安装清 site | 同根因 + 覆盖安装杀进程窗口 |

### 2.2 四条根因模式

1. **进程死亡 × 写盘中 → 损坏 → 静默清空**。hive 写 = 追加帧 + 周期性整箱 compact 重写，无原子性；hive_ce 检测到损坏时直接清空重建且 **open 不抛异常**——`GStorage._openSafe`（`lib/utils/storage.dart`）的 catch 接不住这种静默恢复，只有「打开失败」才走隔离。
2. **删库保底无差别升级**：`_openSafe` 隔离 rename 失败后走裸 `f.deleteSync()`（无 try 包裹）——该句再抛（锁文件被占用等）会让整个 `GStorage.init` 失败，main 走 `GStorage.reset()` **删除整个 hive 目录**，单 box 事故升级为全库事故。
3. **备份层被「合法删除」污染**：本地源剪枝（启动扫描目录为空即全删本地源）后立即 `_persistSites → _backupSiteConfig`，把删除拍进三层备份，防护反而固化了误删。
4. **平台层无声明防护**：`AndroidManifest.xml` 未声明 `allowBackup`（默认 true，GMS 云备份/换机迁移可回灌不一致时点的 hive）；`DsDocumentsProvider` 把 app 私有目录（含 hive/）暴露给外部文件管理器且 `deleteDocument` 是 `deleteRecursively()`。

### 2.3 风险清单

| # | 风险 | 触发条件 | 影响数据 | 现状 |
|---|---|---|---|---|
| R1 | `_openSafe` 裸 `deleteSync()` + `GStorage.reset()` 删库 | 磁盘满/目录 IO 错/Windows 双实例锁文件 | **全部 10 箱** | 无防护 |
| R2 | hive_ce 静默清空 × 无备份箱 | 进程死亡撞写盘/compact | **favorite / musicFav / novelShelf / setting** 四箱零备份 | site/history 已有 |
| R3 | 高频写箱的损坏概率 | history 5s/次；setting 滑条逐 tick；novelShelf 下载期每章写 | 对应箱 | 仅 history 有节流快照 |
| R4 | `exit(0)` 绕过退后台备份点 | 定时关闭到点（sleep_timer）/保底退出 | 最坏丢 60s，撞写盘则 R2 | 无 |
| R5 | 启动剪枝本地源误伤 | sdcard/USB 未挂载 → 扫描目录不存在 → 本地源全删且备份被同步污染 | py/js/dr2/dr3 本地源 | 无（py 有授权守卫，其余无） |
| R6 | `allowBackup` 缺省开启 | GMS 云备份/换机迁移回灌旧 hive | 全部（时点不一致回灌） | 无声明 |
| R7 | DocumentsProvider 可递归删 hive/ | 用户在文件管理器删「DsPlayer 存储」 | 全部（site/history 靠父级 JSON 幸存） | 无白名单 |
| R8 | `install -r` 覆盖安装杀进程 | 装新包撞写盘 | 任意箱 | site/history 已兜底，其余同 R2 |
| R9 | 主动清空入口与备份联动缺失 | 清空收藏/音乐收藏/书架 | 对应箱复活风险（清空后备份仍在） | history 已有 discard 闭环，其余无 |
| R10 | 高危死代码 API | `GStorage.clear()` / `importAllJsonSettings`（先 clear 后 putAll）当前无调用点，接 UI 即成整库清除入口 | 全部 | 死代码 |

**启动时序与并发结论（排查后排险）**：main 启动序列健康（GStorage.init → HistoryBackup.restoreIfNeeded 在 HistoryService 注册前 → SiteController._restoreFromBackupIfNeeded）；Pref getter 只读不回写，无首启默认值覆盖路径；全部 box 读写收敛在主 isolate（media_proxy/drpy3/qjs worker 等 isolate 均零 Hive 引用）；两个 JSON 备份已串行化 + 原子写。**无需动启动时序**。

---

## 三、数据资产清单（备份范围的事实基础）

### 3.1 Hive 10 箱（`lib/utils/storage.dart`，全部在 `<appSupport>/hive/`）

| box | 内容 | 写频 | 丢失痛度 | 现有防护 | 进备份 |
|---|---|---|---|---|---|
| `setting` | 全部设置（外观/背景/导航 tab/T4 播放/弹幕及记忆/插件开关/市场来源与安装记录/服务配置 servicesRepo/agent/阅读器/音乐/凭据/`siteBackup` 快照） | 中（滑条高频） | 高 | 无 | ✅ |
| `site` | 接口配置 sites/profiles、当前源记忆、电视 liveProfiles/defaultLiveUrl/livesOverrides/liveFavs、嗅探规则 | 中 | **极高** | 三层 | ✅ |
| `history` | 观看历史+续播（≤500 条） | **5s/次** | 高 | 两层 | ✅ |
| `favorite` | 收藏 | 低 | 高 | **无** | ✅ |
| `historyWord` | 搜索历史（≤20）+ 聚合搜索配置 | 低 | 低 | 无 | ✅ |
| `video` | 播放器偏好（默认倍速/画面适配/循环） | 低 | 低 | 无 | ✅ |
| `novelShelf` | 书架/下载任务元数据（正文在文件系统） | 中（下载期） | 中 | **无** | ✅ |
| `musicFav` | 我的音乐收藏 | 低 | 中 | **无** | ✅ |
| `musicLocal` | 本地音乐轨缓存（key=路径 md5，可重建） | 扫描期 | 低 | 无 | ⬜ 默认不含（可勾选） |
| `localCache` | 近乎空置 | 极低 | 无 | 无 | ⬜ 不含 |

### 3.2 setting 箱键族说明

setting 箱混有**前缀键族**（导出时整箱 `toMap()` 自然携带，无需枚举）：
`binaryPluginEnabled:<name>`、`profileSites:<profileId>`、`lastSiteKey:tab:<tabId>`、`market_apk_<entryId>` / `market_source_<entryId>`（市场安装记录）、`drpy3StoreSnapshot(s)`（源内 KV）。

**路径类键**跨设备可能失效：`musicLocalDir`、`bgCustomPath`、servicesRepo 内 `__sdcard__` 占位路径（占位符本身跨设备安全）。策略：恢复后由消费方探测，失败回落默认，不做特殊处理（文档声明即可）。

### 3.3 文件系统资产

| 位置 | 内容 | 进备份 |
|---|---|---|
| `<appSupport>/hive/*.hive` | 10 箱本体 | （间接，经 sections） |
| `<appSupport>/site_backup.json` / `history_backup.json` | L1 防损层 | 不含（与 L2 数据重叠；L1 由运行期触发自动维护，L2 恢复后即补拍） |
| `<appSupport>/novels/<key>/*.txt` + chapters.json | 下载的小说正文 | ⬜ v1 不含（元数据进备份，正文缺失时在线书重解析/下载书提示重下）；zip 的 `files/` 附件位预留给 v2 |
| **`<appSupport>/plugins/**`** | **import 类插件本体（binary 插件 bin/ 可执行 + plugin.json/config.json、so 载体 files 态 mpv/qjs/fjs、agent-ui）**——`PluginCenter.filesPluginDir` / `BinaryPluginManager.pluginDir` 同根 | ✅ **随 zip `files/` 携带**（卸载即丢，元数据救不回） |
| `<appSupport>/services/**` | 服务运行痕迹（pid 文件与滚动日志）——**不是服务本体落点**（2026-10-15 审计修正：旧版此处误记为「服务包解压根」，`ServiceManager` 从无解压逻辑） | ⬜ 不含（pid/log 无恢复价值） |
| `/sdcard/dsplayer/backup/*.zip` | **L2 用户备份快照（本设计新增落点）** | 即备份本体；在既有 `/sdcard/dsplayer/.nomedia` 守卫树内（启动+resume 双点补建），不被媒体扫描收录 |
| `/sdcard/dsplayer/spider/**` | py/js/dr2/dr3/web 本地源文件 | 不含（用户自放文件；恢复后本地扫描自然重建） |
| **`/sdcard/dsplayer/server/**`** | **服务本体真实落点**（服务包安装解压 `installServerPackage`、drpys/T4-PHP 预设 workDir、demo 服务文件——2026-10-15 审计修正入包） | ✅ **随 zip `files/` 携带**（`root=server`，kind=service；换机/清数据即丢，配置 `servicesRepo` 只是登记） |
| `<appSupport>/sandbox/**`、`/sdcard/dsplayer/fonts/**`、`/sdcard/dsplayer/workspace/**` | 沙盒 rootfs / 阅读器字体 / 编程调试代码 | 不含（体积大或可重下或用户自放；还原结果页明示需重装/重下） |
| 图片磁盘缓存 / 音乐文件 | 可重建 | 不含 |

### 3.4 敏感键声明

备份含：`webviewAuthMap`（站点 HTTP 凭据）、`agentApiKey`/`agentBaseUrl`、`mcpToken`/`aiChatAutoToken`、`danmakuApiList`、`pyWriteGrant` 等。备份文件在用户自己手里（本地导出），**默认全含不脱敏**；恢复预览页对含凭据的类目打「含凭据」徽标，允许单独取消勾选。

---

## 四、加固方案（G1–G8）

> 原则：全部在既有范式内做小改动，单点封堵，不引入新抽象层。改完每条配最小验证。

### G1 · 删库保底降级（R1/R10）

- `_openSafe` 的兜底 `f.deleteSync()` 包 try-catch；隔离 rename 成功但二次 open 仍失败（磁盘满/lock 文件被占用等极端态）→ 第三次尝试：把该 box 文件 rename 为 `.rescue-<ts>` 后在 `hive/<name>.rescue/` 子目录重开（换路径绕锁，原文件保名可捞）。三连失败属磁盘级故障，维持冒泡走 reset——但下条的 rescue rename 已先保住数据，单箱锁占用（Windows 双实例等）不再升级为全库删除。
- `GStorage.reset()` 执行删除前，先把 `<appSupport>/hive/` 整目录 rename 为 `hive-rescue-<13位时间戳>`（保底可捞回），再重建空目录；rescue 目录保留最近 1 份，下次 reset 时清理。
- 删除死代码 `GStorage.clear()` 与 `importAllJsonSettings`（全仓无调用点，实锤过 git grep 零命中）；`exportAllSettings` 一并删除（被新 BackupService 取代）。
- **验证**：构造只读目录/锁文件场景单测 `_openSafe` 走 rescue 子目录路径；reset 后 hive-rescue 目录存在。

### G2 · 四箱 JSON 兜底统一化（R2/R3/R9 核心加固）

抽通用 `lib/utils/box_backup.dart`：`BoxBackup(boxName, {throttle})`，实现完全照 HistoryBackup 范式（JSON 原子写 tmp+rename、`_pending` 串行化、60s 节流、空箱不拍、`discard()` 清空闭环、`restoreIfNeeded()` 仅 box 空时整箱还原）。然后：

- **HistoryBackup / SiteBackup 收敛为 BoxBackup 的两个实例**（保留各自特有字段：site 的 customLiveUrl 附带键、history 的 `_discarded` 语义不变——对外 API 不动，调用点零改动）；
- 新增 **favorite / musicFav / novelShelf / setting / video / historyWord** 六箱实例（novelShelf 节流 60s，setting 含 siteBackup 快照体积大也节流 60s，其余退后台拍即可）；
- 文件落 `<appSupport>/`（hive 目录父级，与 site/history 备份同区）；
- **清空语义闭环（R9）**：`FavoriteService.clear`、音乐收藏清空、`NovelDownloadService` 清空书架三处同步 `discard()` 对应备份；恢复出厂 `resetToFactory` 同步 `discard()` setting/video 备份（防清设置后复活）。
- **恢复条件的安全性**：「box 空 + 备份文件存在」只在损坏清空/隔离重建场景成立——卸载重装时 appSupport 被系统清除，备份文件不存在，不会复活。
- **不做 L1 的两箱**：`musicLocal`（扫描可重建，拍快照白付写放大）、`localCache`（近空置）——显式排除，非遗漏。
- **验证**：单测照 `history_backup` 测试范式（写拍/节流/discard/restore）；真机强杀场景抽验收藏。

### G3 · 退后台/退出统一拍快照（R4）

- `main.dart` 现有 onHide/onPause 备份点扩为 `DataGuard.snapshotAll()`（G2 全部实例 save 一次）。
- `sleep_timer` 到点与保底 `exit(0)` 前调 `await DataGuard.flushAll()`（fire-and-forget 的 _pending 队列排空，毫秒级）再退。
- **验证**：定时关闭场景 logcat 确认快照落盘。

### G4 · 本地源剪枝防误伤（R5）

`SiteController._pruneMissingLocalSites`（site_service.dart）加两道闸：

1. 扫描根目录 `existsSync == false` 或存储授权缺失（py 既有守卫推广到 qjs/dr2/dr3 三路）→ **跳过剪枝**（视为未挂载，非用户删除）；
2. 通过守卫仍要剪枝时，剪枝结果**延迟一次会话生效**：本轮只写入 `prunedSitesPending` 键（存 site 箱，随 L1 site 备份自然进快照）并 toast 提示「检测到 N 个本地源文件缺失，重启后移除（可在源管理恢复）」，下次启动确认文件仍缺失才真删；用户在源管理点「恢复」即从 pending 键还原。
- **验证**：单测三分支（目录在文件在/目录在文件缺/目录缺）；真机拔 USB 重启不丢源。

### G5 · Manifest 平台层声明（R6）

`android/app/src/main/AndroidManifest.xml` `<application>` 显式：

- `android:allowBackup="false"`——关闭 GMS 云备份/换机自动回灌（时点不一致的回灌比丢失更迷惑）；我们有自己的备份机制，职责归位；
- `android:hasFragileUserData="true"`——Android 10+ 卸载时弹「保留应用数据」询问（侧载用户重装时可勾选保留，与 G2 的 restoreIfNeeded 语义天然衔接：数据在 → box 非空 → 不触发恢复）。
- **验证**：`aapt dump badging` 确认两属性；Android 13 真机卸载弹询问。

### G6 · DocumentsProvider 数据区白名单（R7）

核实（2026-10-03）：provider 的 data root = **应用私有数据目录全树**（`DsDocumentsProvider` `RootDef("data", dataDir)`，头注释自证），`files/hive/`、L1 JSON（`site_backup.json`/`history_backup.json`）、`plugins/`、`services/`、`novels/` 全部暴露给外部文件管理器，`deleteDocument` 是 `deleteRecursively()`；L2 zip 在公共区 `/sdcard/dsplayer/backup/`，不归 provider 管辖（用户自管理，不拦）。修法：`deleteDocument` 目标命中 `hive/` 内、`*_backup.json`、`plugins/**`、`services/**` 四类时抛 `UnsupportedOperationException`（前端显示删除失败——这些目录是 app 管理的安装态，清理应走 app 内卸载/删除）；`novels/` 与其余放行（用户内容）。
- **验证**：MT 管理器删 hive/plugins 目录被拒、删 novels 内单文件放行。

### G7 · 恢复出厂与备份联动

`resetToFactory`（storage_pref.dart）追加：`discard()` setting/video 备份（G2 已列，此处为验收锚点）；白名单保留语义不变。
- **验证**：恢复出厂 → 强杀 → 重启，设置不复活。

### G8 · 高频写箱节流抽查（R3 收尾）

- setting 的滑条类写入（uiScale 等）确有 compaction >60 防重写放大（现状已做），补一件小事：uiScale 拖动结束（松手）才落 Pref（拖动中仅内存），与窗口位置 400ms 防抖同款。属低优先顺手项，可与 B1 搭车。
- **验证**：拖动 uiScale 时 setting box 文件 mtime 不逐 tick 跳变。

---

## 五、备份与还原机制（用户级，L2）

### 5.1 分层模型

| 层 | 名称 | 定位 | 触发 | 用户感知 |
|---|---|---|---|---|
| L1 | 数据防损层（G2 的 BoxBackup 全家 + G1/G4/G5/G6 加固） | 同区自动兜底，恢复条件 = box 空且备份在 | 持续（节流 + 退后台） | **无感**，出事自动救 |
| L2 | 用户备份层（本节新增 BackupService） | 可浏览/可导出/可跨设备迁移的显式快照 | 每日首次启动 + 手动 | 「备份与恢复」页 |

L1 不动语义（含恢复出厂 discard 闭环）；L2 是它的超集视图。**不做云同步、不做加密**（文件在用户手里，README 标注含敏感信息）。

### 5.2 备份文件格式（zip）

**落位与命名**：`/sdcard/dsplayer/backup/dsplayer_backup_YYYYMMDD_HHMMSS.zip`——用户文件管理器直接可见可拷（跨设备迁移 = 拷文件），卸载 app 不丢；与既有 `/sdcard/dsplayer/logs/`（logpull 保留 10 份）、`spider/`、`server/` 同构。存储权限未授予时（三件套非强制，install -r 会清运行时授权）**回落 `<appSupport>/backup/`** 并在备份页标注实际路径，授权恢复后不自动搬迁（下次快照起落 sdcard）。

zip 结构（`archive: ^4.0.0`；数据全在 manifest.json 内；`files/` 项名 = 插件/服务目录名——市场 binary 插件 id 均为 ASCII，非 ASCII 自命名场景由 archive 包写 UTF-8 flag（bit 11）处理，本仓同包读写闭环，无 7-Zip 产物的 GBK 无 flag 坑）：

```
dsplayer_backup_20261003_153000.zip
├── manifest.json                    ← 元数据 + sections 全量内容（人类可读、可单独解出 grep）
└── files/
    ├── plugins/<插件名>/…           ← import 类插件本体整目录（binary bin/、so 载体、agent-ui；
    │                                   含 plugin.json/config.json；node_modules 保留，
    │                                   排除 *.log / *.tmp / __pycache__/ / cache/ 等运行时可再生产物）
    └── services/<服务名>/…          ← 服务包 zip 解压本体整目录（同上排除）
```

`manifest.json`：

```json
{
  "schema": 1,
  "app": "DsPlayer",
  "appVersion": "0.8.2+78",
  "platform": "android",
  "createdAt": "2026-10-03T15:30:00",
  "sections": {
    "settings":  { "box": "setting",    "entries": { "<setting 箱全键，含前缀键族>": "...", "...": "..." } },
    "sites":     { "box": "site",       "entries": { "...": "..." } },
    "player":    { "box": "video",      "entries": { } },
    "favorites": { "box": "favorite",   "entries": { } },
    "history":   { "box": "history",    "entries": { } },
    "search":    { "box": "historyWord","entries": { } },
    "shelf":     { "box": "novelShelf", "entries": { } },
    "musicFav":  { "box": "musicFav",   "entries": { } },
    "musicLib":  { "box": "musicLocal", "entries": { }, "optional": true },
    "pluginFiles": { "items": [
      { "name": "danmu-api", "kind": "binary", "version": "1.x", "files": 128, "bytes": 6600000 },
      { "name": "mpv",  "kind": "so", "version": "1.0.3", "files": 3, "bytes": 17000000 },
      { "name": "agent-ui", "kind": "ui", "version": "1.1.0", "files": 41, "bytes": 2200000 },
      { "name": "lxmusic", "kind": "service", "version": "2.1.2", "files": 2100, "bytes": 24000000 }
    ], "optional": false }
  }
}
```

- **整箱导出**：sections 即各 box `toMap()`，前缀键族自然携带，无白名单枚举（维护成本最低）。
- **插件与服务本体（`files/` + `pluginFiles`）**：import 类插件按 `<appSupport>/plugins/<名>/`、服务本体按 `<sdcard模拟根>/dsplayer/server/<名>/`（`ServiceManager.resolveRoots().sdcard` 解析，Android/PC 同构）**整目录原样入包**（保留相对路径结构，`node_modules` 保留），manifest 里 `pluginFiles.items` 记录各自清单（名称 / kind / 版本 / 文件数 / 字节数；`kind ∈ binary｜so｜ui｜service`，agent-ui 归 ui）供预览展示与恢复完整性校验；恢复后按 `kind` 对 `bin/**` 重打可执行位（复用 `BinaryPluginManager.ensureExecutable`，zip 无权限语义）。apk 类插件（py/mpv/qjs 插件 APK 等系统安装包）**不在此列**，走安装记录引导（§5.5）。
- **体积控制**：hive 数据 <5MB；插件与服务本体是大头（so 压缩率低，典型总量 20–60MB，zip 后接近原大）——`pluginFiles` **默认勾选**（用户核心诉求），备份清单实时显示本体体积，勾选后总体超 200MB 时确认一次；运行时垃圾（`*.log`、`*.tmp`、`cache/`）不入包。
- **兼容**：`schema` 单调递增；导入时 `schema > 当前支持` 拒绝并提示升级 app；未知 section 忽略并计数提示；**只认 zip**（manifest.json 必须在 zip 根）。
- **敏感标记**：`settings` section 在预览页标「含凭据」。

### 5.3 自动快照（内置滚动）

- 位置 `/sdcard/dsplayer/backup/`（权限回落规则见 §5.2），文件名同 §5.2；**滚动保留最近 5 份**，超出删最旧（删除仅针对本目录 `dsplayer_backup_*.zip`，不碰用户自放文件）。
- 触发：①每自然日首次启动后 30s 静默拍（避开启动竞态）；②「备份与恢复」页「立即备份」（恒按勾选打包，不做指纹跳过）。
- **本体携带按需（体积治理）**：插件/服务本体典型 20–60MB，每日全量携带 = sdcard 日写数十 MB、5 份滚动近 200MB。自动快照对 `plugins/`+`services/` 取**目录指纹**（文件数 + 总字节 + maxMtime 的 stat 汇总，遍历两千文件毫秒级）——指纹较上次带本体的快照无变化则只拍数据 sections（~2MB），有变化（安装/升级/卸载插件）才携带本体；单份带本体将超 200MB 时自动快照降级仅数据 + 页内提示。快照列表逐份标注「数据 / 含本体」。
- 写法与 L1 同款：先落临时 zip 再 rename 原子、串行化队列；备份进行中有写入也不损坏（最多拍到写前状态）。

### 5.4 手动导出

入口：设置 → 数据管理 → 「备份与恢复」卡（原型屏 1/2）。流程：

1. 备份内容清单按 section 分组展示，各带**当前条目数**（插件与服务本体项带**体积**），默认全选（musicLib 默认不选，pluginFiles 默认选）；
2. 「立即备份」→ 写入 `/sdcard/dsplayer/backup/`（用户文件管理器直接可见，**拷走即完成迁移**）→ 成功后 toast 提示路径，并提供「分享」快捷（发网盘/另一台设备）；
3. 内置快照列表（最近 5 份：时间/大小/来源版本）支持单份分享与删除。

### 5.5 恢复流程（原型屏 3/4）

```
选文件（FilePicker，.zip；「用 DsPlayer 打开」直入需 Manifest 补 application/zip 的 VIEW intent filter——js/php 导入同款机制，随 B4 实施）
  → 解压至临时目录 → 读 zip 根 manifest.json
  → 解析校验：JsonUtils.parseStrict + schema 检查 + sections 非空
  → 预览页：
      文件信息卡（时间/来源版本/平台/大小/section 计数）
      每 section 一卡：条目数（备份 N 条 / 当前 M 条）+ 冲突策略
      策略（segmented）：合并（默认，同 key 以备份覆盖）｜ 仅补缺（现有 key 保留）｜ 覆盖（先清空该箱再导入，红色警示+二次确认）
  → 执行前置两件事：
      ①「恢复前快照」：当前数据 sections 先拍一份落快照目录（§5.3 落位与回落规则，文件名 pre_restore 前缀，快照列表可见可恢复——防恢复错文件无法反悔）
      ②停服务：ServiceManager 逐个 stop（运行中服务的 bin/ 被覆盖在 Linux 上报 ETXTBSY，必停）
  → 执行（串行逐 section）：
      settings → sites → player → favorites → history → search → shelf → musicFav → musicLib（若勾选）（顺序即依赖序：设置先入，业务箱随后）
      每箱按策略 clear/跳过 → putAll
      → pluginFiles：逐插件/服务解压 files/ 对应子树到位（合并=同名文件覆盖 / 仅补缺=已存在目录跳过 / 覆盖=先删现有目录再写入）
        → 按 kind 重打可执行位（ensureExecutable）→ BinaryPluginManager/ServiceManager 自愈重探（probeLocal 扫目录即自然发现）
        → manifest items 与 zip 实际条目数对账，缺件项在结果报告标黄
        → 备份 platform/ABI 与当前设备不一致时（arm64 包恢复到 x86_64 等），binary 插件标黄提示可能无法运行
  → 分发重载：SiteController.reload / Favorite·History.importJson 同款 _load / 其余 service 补轻量 reload；外观类设置完成态调 Get.appUpdate()（禁 forceAppUpdate）
  → 结果报告：逐 section「导入 N / 跳过 N / 失败 N」+ 两条固定提示（插件需重装走市场；部分设置重启后完全生效）→ Audit.log('backup.import', ...)
```

- **恢复后 L1 联动**：导入的箱立即拍一次 L1 快照（防导入后损坏回退到导入前）。
- **部分恢复**：用户可只勾部分 section（如只要收藏+历史），未勾选的箱零触碰。
- **跨设备路径键**（musicLocalDir/bgCustomPath 等绝对路径）：不特殊处理，消费方探测失败回落默认。
- **插件与服务的恢复边界**（覆盖「插件、服务、市场」全量）——按插件安装形态分两类，**本体会丢的连本体恢复，本体不会丢的只恢复记录**：
  - **import 类（files 落盘型）——连本体恢复，恢复即用**：binary 插件、so 载体 files 态（mpv/qjs/fjs 经「导入 files 免安装」通道）、agent-ui、服务本体（`<appSupport>/plugins/**` 与 `<sdcard模拟根>/dsplayer/server/**` 两根——2026-10-15 审计修正：服务本体真实落点是 server 树，`<appSupport>/services/**` 只是 pid/日志非解压根）——前者是 app 私有目录里的文件，卸载/清数据即丢，server 树换机即丢，**都是备份的必保项而非元数据**：恢复 = `files/` 子树按 root 分派解压到位（server 根经 `ServiceManager.resolveRoots().sdcard` 与运行时同口径）+ 重打可执行位 + 管理器重探（目录扫到 plugin.json 即恢复已装态，无需重装重导）。
  - **apk 类（系统包管理器安装）——只恢复记录 + 引导**：py/mpv/qjs/ijk/ffmpeg/整合包等 APK 由系统安装、不随卸载消失，且备份包不带 APK 本体（数十 MB 死重）——恢复安装记录（`market_apk_*`/开关键），结果页列出「缺失的 APK 类插件」清单（probeLocal 判未装才列），点击直达插件市场对应条目一步重装。
  - **市场来源配置**：`marketList`/`marketGithubProxy` 在 settings 里，恢复即生效；
  - **服务配置**（`servicesRepo`）：与 `server/**` 本体同包恢复后探活自然通过；只勾配置未勾本体时，结果页提示「服务文件未恢复，可在服务页重新导入服务包」，绝对路径失效项探活自然标红。还原执行后 **ServiceManager/MarketManager 内存重载**（`reloadFromBox`——2026-10-15 审计链 A：一次性 `_loaded` 守卫曾使还原后卡片恒空、继续操作旧内存覆盖 box 真丢），结果页提供「启动自启服务」手动拉起。
  - **sdcard 落盘型不进备份**（源码包/本地源在 `/sdcard/dsplayer/spider/**`）：卸载不丢、换机不迁移（用户自放文件原则），恢复后本地扫描自然重建。同类排除决定（维持，结果页/文档明示）：**novels 正文**（READER-DESIGN §5.3 明示设计决定，元数据进备份）、**fonts**（可重下）、**workspace**（用户自放代码）、**sandbox rootfs**（体积大，还原后需重装环境）。

### 5.6 清空语义闭环（与 R9 对齐）

所有「用户清空」入口同步作废对应层备份：

| 清空入口 | L1 | L2 |
|---|---|---|
| 清空历史 | `HistoryBackup.discard()`（既有） | 不作废（时间点快照语义，见下） |
| 清空收藏 / 音乐收藏 / 清空书架 | G2 新增 discard | 不作废 |
| 恢复出厂 | discard setting/video（G7） | 不作废；确认弹窗引导「先做一次全量备份再恢复」 |
| 恢复后再次清空 | 同上各自 discard | 不作废 |

L2 内置快照不随清空作废（它是时间点快照，历史快照就该保留历史状态），但预览页展示条目数对比后由用户决断。

### 5.7 与现有机制关系

| 现有件 | 处置 |
|---|---|
| `SiteBackup` / `HistoryBackup` | 收敛为 BoxBackup 实例（G2），对外 API/触发点不变 |
| setting 箱 `siteBackup` 快照键 | 保留（链二），不改 |
| data_tab 收藏/历史单类导出导入 | 保留（细粒度通道），入口文案「全量备份请用备份与恢复」 |
| `GStorage.exportAllSettings/importAllJsonSettings/clear` | 删除（死代码，被取代） |

---

## 六、UI 设计要点（原型：backup-restore-prototype.html）

- **入口**：设置 → 数据管理 tab，顶部新增「备份与恢复」卡（图标 + 上次备份时间 + 快照份数角标）；不新增独立路由页以外的一级入口。
- **备份中心页**（屏 2）：自动快照状态卡（开关 + 上次时间 + 保留份数说明）+ 「立即备份」主按钮 + 按 section 分组的内容清单（复选 + 条目数；插件与服务本体项显示体积）+ 内置快照列表（分享/删除，逐份标注「数据 / 含本体」）+ 实际落盘路径展示（sdcard 正常 / 权限回落 appSupport 时标注）。
- **恢复预览**（屏 3）：文件信息卡 + section 卡（备份/当前条目数对比 + 三档策略 segmented）+ 含凭据徽标 + 插件本体行（import 类逐个列出，apk 类缺失项标「需重装」）+ 恢复前快照/停服务固定提示条 + 底部执行按钮（「覆盖」档红色化 + 二次确认）。
- **结果报告**（屏 4）：逐 section 结果清单 + 插件重装引导卡（直达市场）+ 「部分设置重启后完全生效」固定提示。
- TV/横屏形态：本页属设置低频页，v1 仅竖屏适配（遵守桌面/TV 最小化条款）；焦点遍历走标准 DsFocusable 结构即可，不专项设计。

## 七、实施切分

| 批次 | 内容 | 改动面 | 验证 |
|---|---|---|---|
| B1 加固 | G1/G3/G5/G6/G7（storage.dart、main.dart、sleep_timer、Manifest、DocumentsProvider） | 原生 + 存储层，需重装验证 | 单测 + 真机强杀/卸载/文件管理器三场景 |
| B2 防损 | G2（box_backup.dart 通用层 + 六箱接入 + 三处 discard 闭环）+ G4 剪枝守卫 | lib/utils + site_service + 三 service | 单测照 history_backup 范式；真机拔卡不丢源 |
| B3 备份 | BackupService（格式/自动滚动快照含目录指纹按需携带本体/手动导出；`plugins/`、`services/` 目录打包与排除清单、pluginFiles 清单）+ 备份中心 UI | lib/services/backup + settings 页 | 单测（格式/滚动/校验/目录打包排除/指纹判定）+ 真机导出 |
| B4 恢复 | 解析/预览/策略/分发重载/结果报告；恢复前快照 + 停服务；pluginFiles 解压还原 + 可执行位 + 管理器重探 + manifest 对账 + ABI 提示 + apk 类引导清单 + zip VIEW filter | 同上 + 各 service reload + BinaryPluginManager/ServiceManager 复用 | 单测（三策略/未知 section/schema 拒绝/pluginFiles roundtrip/pre-restore 快照）+ 真机迁移（小米→盒子，含 binary 插件与服务恢复即用） |
| B5 收尾 | G8 + data_tab 文案 + 文档状态回填 + 全量测试 | — | analyze + 全量 test + doc_check enforce |

**验收口径**（真机矩阵：小米 K60 Ultra + 荣耀 + 当贝 MAX1 盒子至少两台）：
①强杀 10 次后收藏/书架/设置零丢失；②覆盖安装（install -r）与卸载重装（勾选保留数据）后，已清空数据不复活；③导出 → 另一台设备导入，接口/收藏/历史/外观/插件本体/服务本体逐项核对（binary 插件恢复即用、服务探活通过）；④覆盖导入后旧数据不残留；⑤损坏注入（手工写坏 .hive）后启动自愈且数据回滚到最近快照；⑥体积治理：无插件变更日自动快照 <3MB，装/卸插件后下一次自动快照自动携带本体。

## 八、测试清单（随实施补齐）

- `test/box_backup_test.dart`：拍/节流/空箱不拍/discard/restore/原子写（照 history_backup 既有范式）。
- `test/backup_service_test.dart`：zip roundtrip（打包→解包→manifest 逐字段等价）、schema 拒绝、未知 section 忽略、坏 zip/缺 manifest 拒绝、三策略语义、前缀键族保留、`prunedSitesPending` 三分支、存储权限缺失回落 appSupport 落位、pluginFiles roundtrip（排除清单生效 / 恢复后可执行位 / manifest items 与 zip 条目对账缺件标黄）、目录指纹判定（无变化不带本体/变化携带/超 200MB 降级）、恢复前 pre-restore 快照、恢复时先停服务再覆盖 bin/ 无 ETXTBSY。
- 现有 `site_backup` / `history_backup` 测试收敛后保持全绿。
