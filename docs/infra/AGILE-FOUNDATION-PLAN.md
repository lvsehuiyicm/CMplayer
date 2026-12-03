# 敏捷地基工程：代码质量增量整改 + 测试与调试提速方案

> 状态：部分实施（B0-B4 已落地 40d0978..9794974 + tv34 验证过；B5 按余量条款跳过、R3-2/R3-3 等保守跳过见 §九；真机验收待做） ｜ 最后更新：2026-10-02 ｜ 关联代码：lib/ test/ tools/dev.ps1

## 〇·五、实施进度（2026-10-02 夜间批次回填）

| 批次 | 状态 | 提交 | 备注 |
|---|---|---|---|
| B0（T1+T2） | ✅ | `40d0978` | 默认全量 40s；verify 自测过（改 t4_client 命中 10 文件） |
| B1（R1+R5+R6） | ✅ | `fa33df9` | 净减 1725 行；R5 的 drpy3_host 项语义不等价跳过 |
| B2（R2+G 系） | ✅ | `12bbea0` | 实测 29 处（原计 25）；闸门违例探针 6 类全命中 |
| B3（T3+T5） | ✅ | `491a35f` | storage_quarantine_test 语义冲突不迁；拆分 41 用例对账一致 |
| B4（R3+R4+M1） | ✅ | `9794974` | R3-2/R3-3 保守跳过；M1 tv34 前后 action list diff 为空 |
| B5（M5） | ⏭️ | — | 依赖显式化非纯移动，夜间风险超限（详 NIGHTLY-REPORT §四） |

详细验收证据与真机待验清单见仓库根 `NIGHTLY-REPORT.md`（2026-10-02）。


## 〇、本文定位（先读，避免重复历史工作）

本文是**第三轮**质量工作的任务书，前两轮的结论仍然有效，本文只做增量：

| 轮次 | 文档 | 状态 | 与本文的关系 |
|---|---|---|---|
| 第一轮（2026-09-14） | [REUSE-AUDIT.md](REUSE-AUDIT.md) | 已实施（build-conventions / PluginDescriptor 等落地） | 插件工程收敛已完成，本文不再涉及 plugin_*/gradle |
| 第二轮（2026-09-23） | ~~CODE-REFACTOR-PLAN.md~~ | 部分实施（P0-P4 主体落地） | 其 P0-P1（死代码/空态/重试/圆角对齐/表单）已完成；**本文记录其复发面与新发现面** |
| **第三轮（本文）** | — | 设计稿 | ① 2026-10-02 全仓四指标增量诊断；② **测试与调试效率专项**（前两轮未覆盖，用户本轮核心诉求） |

本轮的两个事实性结论（后续所有方案的出发点）：

1. **「改完代码跑全量测试要好几分钟」的最大元凶不是 1000+ 用例本身，而是 2 个真连网 live 测试混在默认套件里**——drpyS 未启动时它们不失败也不跳过，而是每个请求干等 dio `connectTimeout=30s × retryCount 2`（`lib/utils/storage_pref.dart:960-967`），单文件可拖 0.5~3 分钟不定尾延迟。这是纯浪费的时间，也是「假失败」（环境问题被当成代码问题）的第一来源。
2. **四指标问题在第二轮整改后部分复发并继续增长**——弹层圆角第二轮已对齐过（CODE-REFACTOR-PLAN P1-3），本次实测 `BorderRadius.vertical` 仍有 **37 处 / 32 文件**、取值分裂为 12/`Ds.r4`/18/10 四套；detail_controller 从第二轮的 2297 行涨到 **2311 行**。结论：**没有闸门的整改一定会复发**，本轮每项都配「防复发闸门」，人工对齐只做一次。

---

## 一、现状量化快照（2026-10-02，全部实测）

| 维度 | 数值 | 主要证据 |
|---|---|---|
| 代码规模 | lib/ 415 文件 / **106,940 行** | wc -l 全量 |
| 超大文件 | >1000 行 **19 个**，最大 detail_controller 2311 | 见 §五 |
| 测试规模 | **122 文件 / 1049 用例**（AGENTS.md「9 文件 54 用例」口径已过期 20 倍） | test/ 全量统计 |
| live 真网测试 | **2 文件**（t4_integration、action_live），无 tag 无 skip 机制 | `test/action_live_test.dart:11-24` 无任何超时/跳过守卫 |
| 测试初始化样板 | 14 文件 per-test `GStorage.init`（≈1400 次 box 文件建删）；7 文件各自手写 mock HttpServer；**3 种初始化写法并存** | §三 T3 |
| 测试选择机制 | **无** dart_test.yaml；dev.ps1 只有「单文件 / 全量」两态 | `tools/dev.ps1:91-96` |
| 播放器内核重复层 | 与 common/utils **逐字节相同 11 文件** + 死文件 3 个 + progress_bar 分叉 2 份 | §四 R1 |
| 弹层样板复发 | 裸 `showModalBottomSheet` **25 处**；圆角取值 4 套 | §四 R2 |
| 上帝对象 | debug_automation 1541 行 / **116 case** / 76 import（14 个直通 pages）；storage_pref 1473 行 / **284 访问器** / 60 处裸 key | §五 |
| 反向依赖 | services → pages import **6 文件**；controller 层 UI API 调用 detail_controller 57 处 | §五 |

---

## 二、效率专项总纲：三级反馈环（本轮的核心交付）

目标形态——每次改动的验证成本与改动面成正比，而不是与全仓规模成正比：

| 级别 | 场景 | 命令 | 目标耗时 |
|---|---|---|---|
| L0 秒级 | 单文件行为验证 | `dev.ps1 test -File xxx`（已有） | 3~10s |
| **L1 十秒级** | **改动面验证（本轮新增）** | **`dev.ps1 verify`**：自动算受影响测试集 + 排除 live | **10~40s** |
| L2 分钟级 | 提交/发版收尾 | `dev.ps1 test -Full` + `dev.ps1 analyze`（已有口径） | 1~3min |

AGENTS.md 已有「改动面验证 = 只跑相关测试文件」的口径（2026-09-30 拍板），但它停留在纪律层面——**靠人肉判断哪些测试相关，判断错了就漏回归**。L1 就是把这条纪律工具化。

---

## 三、专项一：测试与调试提速（5 项，全部可独立实施）

### T1 · live 测试打标签 + 默认排除【首刀，预期砍掉最大尾延迟】

**问题**：
- `test/t4_integration_test.dart`：整链 `timeout: 3 分钟`，per-call 超时 30-40s，真连 127.0.0.1:5757；
- `test/action_live_test.dart:11-24`：同样真连 drpyS，**无任何显式 timeout/skip**——AGENTS.md 只登记了前者，这是文档外隐式依赖；
- drpyS 未跑时两者不跳过，干等连接超时 × 重试，贡献全量运行 0.5~3 分钟的不确定尾延迟。

**修法**（三小步，零新依赖）：
1. 两个文件头部加 tag 声明：
   ```dart
   @Tags(['live'])
   library;
   ```
2. 新建根目录 `dart_test.yaml`（本项目当前没有）：
   ```yaml
   tags:
     live:
       concurrency: 1      # live 内部串行，不打挂本地 drpyS
       timeout: 5m
   ```
3. `tools/dev.ps1` 的 `test` 分支改造：
   ```powershell
   'test' {
       if ($File) { ... }                        # 单文件不变（不受 tag 影响）
       elseif ($Live) { Run 'flutter test --no-pub --tags=live' }
       elseif ($Full) { Run 'flutter test --no-pub' }        # 真全量（收尾用）
       else { Run 'flutter test --no-pub --exclude-tags=live' }  # 默认快速全量
   }
   ```

**验收**：drpyS 停止时跑 `dev.ps1 test`，不再出现分钟级卡顿；`dev.ps1 test -Live` 在 drpyS 在跑时两文件照常全绿。
**注意**：`@Tags` 必须写在 `library` 指令上（dart_test 规范）；两个文件其余内容零改动。

### T2 · 受影响测试选择器：`dev.ps1 verify`【L1 反馈环的主体】

**问题**：改了 `lib/services/t4/xxx.dart`，哪些测试文件覆盖它？目前靠人肉回忆。判断保守 → 跑多了浪费时间；判断激进 → 漏回归（历史上「单跑过全量挂」的深水区用例反复咬人，见 v0.5.4/0.7.2 版本档案）。

**修法**：dev.ps1 新增 `verify` 命令，PowerShell 实现 import 反向闭包（无需新工具/依赖）：
1. `git diff --name-only [--cached] [<base>]` 拿改动的 lib 文件集（默认对 HEAD，可用 `-Base origin/main` 扩大范围）；
2. 扫描每个 `test/*_test.dart` 的 `import 'package:ds_player/...'` 语句建「测试 → 直接依赖」表；
3. 计算一跳闭包：改动文件 ∈ 测试直接依赖，**或** 改动文件被某个测试的传递依赖 import（grep lib 内 import 建一层中间图即可——本仓测试极少超过一跳）；
4. 命中集为空时回退「最近一次命中的集合」提示 + 退出码 0（纯新增文件无测试覆盖属正常）；
5. 执行：`flutter test --no-pub --exclude-tags=live <命中文件...>`。

**验收**：改 `lib/services/t4/t4_client.dart` 后 `dev.ps1 verify` 自动选中 cms_client_test / t4 相关测试文件；全流程 <40s。
**纪律**：verify 命中集是「下限保护」不是「充分覆盖」——它防漏跑，不替代收尾全量。

### T3 · 测试初始化基础设施收敛【消掉 ≈1400 次 box 文件建删 + 统一三种写法】

**问题**（三并存）：
- `test/helpers/test_env.dart` 的 `initTestEnv()`（幂等、进程级一次、temp 目录 + GStorage + T4Request）——**正确方向，但只被 16/122 个文件使用**；
- 14 个文件在 **per-test setUp** 里 `createTemp + GStorage.init()` + tearDown `Hive.close()` + 递归删目录（`category_filter_test.dart:34-36`、`music_favorite_test.dart:25-38`、`media_notif_test.dart:20-23` 等）——`GStorage.init()`（`lib/utils/storage.dart:89-139`）急切打开全部 10 个 box，只碰 1-2 个 box 的用例也付 10 box 的建文件成本，Windows + Defender 下每循环几十至上百 ms；
- 10 个文件用 setUpAll 一次性初始化——与 per-test 两写语义不一致（隔离性口径不统一本身就是调试心智负担）。

**修法**（helpers 扩容，机械迁移）：
1. `test_env.dart` 增补两个导出：
   - `resetBoxes(List<String> names)`：对给定 box `box.clear()`——语义等同空箱，但**不删不建文件**（Hive clear 后读写行为与新建一致）；
   - `spawnMockServer(Map<String, FutureOr<Response>> routes)`：封装现有 7 处手写的 `HttpServer.bind('127.0.0.1', 0)` 模式（parser_manage / play_resolver / push / mcp_streamable_http / file_proxy / danmaku_match / binary_plugin），随机端口 + 统一 tearDown 关闭。
2. 14 个 per-test 文件迁移：`setUpAll(initTestEnv)` + per-test `resetBoxes([本用例碰的 box])`；用例间隔离语义保持（clear 即空箱），tearDown 删除。
3. 迁移后 helpers 覆盖率目标：≥60% 测试文件 import helpers。

**验收**：迁移后 `dev.ps1 test`（排除 live）与迁移前同样全绿；抽查 `music_favorite_test` 用例间无状态泄漏（连续两用例跑同一 box 的读写隔离）。
**风险提示**：个别用例依赖「全新 box 对象身份」（极少），迁移时逐文件跑绿再提交，单文件一个 commit。

### T4 · GStorage 按需开 box【代码小改，测试与冷启动双收益】

**问题**：`GStorage.init()`（`lib/utils/storage.dart:89-139`）无参急切打开全部 10 个 box。测试里只想碰 `setting` 也付 10 box 成本；同理 main 冷启动也全量打开。

**修法**：`GStorage.init({Set<String>? boxes})`——null = 全开（生产不变），测试传子集；getter 侧已是懒访问，无需改。配合 T3 后此条收益变小，**优先级最低**，仅当 T3 迁移完成后仍有慢文件再做。

### T5 · 巨型测试文件拆分（可维护性）

**问题**：`test/parser_manage/`（目录）一度 817 行 41 用例单文件（次大 409 行），改一处 init 要滚屏几百行。

**修法**：按行为域拆 `parser_manage/`（探活 / 启停 / 官源识别 / 导入）——纯文件移动 + 共用 fixture 进 helpers，不改断言。
**验收**：拆后各文件独立可跑，用例总数不变。

### 预期收益汇总

| 项 | 改动量 | 预期效果 |
|---|---|---|
| T1 tag + 排除 | 2 文件头 + dart_test.yaml + dev.ps1 十行 | 默认全量去掉 0.5~3 分钟不定尾延迟；「假失败」消失 |
| T2 verify | dev.ps1 ~60 行 PowerShell | 改动面验证从「人肉判断」变 10~40s 自动化 |
| T3 helpers 收敛 | helpers +24 文件机械迁移 | 全量快约 10~30s（Windows IO）；初始化写法归一 |
| T4 按需 box | storage.dart ~10 行 | 边际收益，缓做 |
| T5 拆分 | 纯移动 | 可维护性 |

---

## 四、专项二：冗余增量清单（第二轮未覆盖 / 已复发）

> 排序按 ROI（消行数 × 实施风险倒数）。所有项遵守行为等价准绳（CODE-REFACTOR-PLAN §二总则继续有效）。

### R1 · 删除播放器内核 support 层与 common/utils 的重复层【一次性消 ~1300 行，防分叉】★★★★★

**证据**（diff --strip-trailing-cr 逐字节验证）：
- **11 个文件完全相同**：`pair.dart`/`custom_icon.dart`/`custom_arc.dart`/`loading_widget.dart`/`view_safe_area.dart`/`assets.dart`（common/widgets + common）；`duration_utils.dart`/`path_utils.dart`/`num_ext.dart`/`box_ext.dart`（utils + extension）；theme_ext 仅 13 行漂移。
- **progress_bar 已实质分叉**：common 版（895 行）带 hit-test 修复（`:364-367` `_hitTestSelf = onDragStart != null || _onSeek != null`），内核侧版（894 行）还是旧逻辑且多一套 `_drawSegment` 画法——**同一修复要改两遍且已漏改一处**。
- **消费方已跨层混用**：`mpv_kernel.dart` 已 import common 层的 `box_ext`；`player_kernel/widgets/kernel_top_bar.dart:6` 反过来用内核版 custom_icon——说明双向 import 均无障碍，纯粹是没人做合并。
- **死文件**：内核 support 层 `segment_progress_bar.dart`、`video_progress_indicator.dart`、`cropped_image.dart`、`disabled_icon.dart`、`fractionally_sized_box.dart` 全库 0 引用。

**修法**：
1. 以 common/utils 版为准（progress_bar 保留 common 版的 hit-test 修复），内核侧 import 全部指向 common，删除内核 support 层下的重复副本与死文件；
2. `constants.dart` 两份语义不同（历史遗留 appKey vs 本项目版本号）**不合并**；
3. REUSE-AUDIT 已拍板「播放器内核以 DsPlayer 现有实现为唯一事实源」，本次合并是该决议的执行收尾。

**验收**：analyze 0 error；MPV 内核播放/进度条拖拽真机冒烟一次（进度条 hit-test 行为以 common 版为准）。
**防复发**：pre-commit 增加 grep——`lib/plugin/mpv_kernel/` 下禁止出现与 common/utils 同名文件（见 §七 G1）。

### R2 · 弹层样板二次收敛 + 闸门【复发项，本轮必须带闸门】★★★★

**证据**：基座 `lib/pages/common/app_sheet.dart` 完整（showAppSheet/AppSheetScaffold/sheetScrollBody，自带圆角/拖柄/SafeArea/TV 焦点），但**消费方仅 2 个**；裸 `showModalBottomSheet` 仍 25 处（reader 三 sheet、decoder_mode_sheet、shelf_page:528、sleep_timer:395、queue_sheet、episode_panel:211,632、site_picker_sheet:83,267 等）；`BorderRadius.vertical` 37 处、圆角字面量 12（14 处）/`Ds.r4`（12 处）/18/10 四套并存——与 app_sheet.dart:66「全库弹层圆角统一」的注释直接矛盾。**第二轮 P1-3 只对齐了 2 处就收工，其余是新增代码继续写歪**。

**修法**：
1. 25 处逐个迁 `showAppSheet`（标题/底区参数已抽象，机械替换）；
2. 圆角统一 `Ds.r4`，消灭 18/10/字面量 12。
**验收**：analyze + 全量测试绿；grep `showModalBottomSheet` 仅剩 app_sheet.dart 自身。
**防复发（本轮核心）**：§七 G1 闸门——新增裸调用 / 裸 `Radius.circular` 直接挡在 pre-commit，不再依赖人肉记忆。

### R3 · 控制器三件套收敛进 paged.dart 基座 ★★★★

**证据**（三份手写 + 注释自认复制）：
- 3/6/12s 自愈退避两份：`vod_controller.dart:88-161` 与 `home_controller.dart:117-175`，表达式逐字相同（`Duration(seconds: 3 * (1 << _bootRetry))`），home 侧 `:138` 注释自认「对齐点播页」——**两处口径靠注释互相同步**；
- 代际守卫三份：基座 `pages/common/paged.dart:86-117` 已有 `_reloadSeq`；vod_controller 又写一套 `_siteSeq`（且 vod 本身 extends PagedController，守卫叠守卫）；detail_controller:573 起第三套 `_playSeq`（十余处校验）；
- 分页三件套复制：`search_controller.dart:19-60` 的 `SiteSearchState.loadMore` 自行实现 `_loadingMore/hasNext/loadMoreState`，`:31` 注释自认「对齐 PagedController.loadMore」。

**修法**：
1. 自愈退避抽为 `PagedController` 上的 `bootHeal()`（或 mixin），home/vod 改调用，删两份手写；
2. vod 的 `_siteSeq` 删除，复用基座 `_reloadSeq`；
3. search 的 SiteSearchState 改 extends PagedController（或至少 loadMore 走基座）。
**验收**：相关测试（home 自愈/搜索分页/点播翻页）全绿；真机断源 3/6/12 重试行为不变（用 `action site` 切源 + 断网冒烟一次）。

### R4 · HTTP 客户端与 UA 收敛 ★★★

**证据**：共享单例 `T4Request.dio`（`lib/http/init.dart:21,52`，带 retry/连接重置监听）存在，但绕行者众：私有 Dio ×3（`image_cache.dart:455`、`music_download_service.dart:112`、`market_manager.dart:220`）；裸 `dart:io HttpClient()` **13 文件 14+ 处**（sniff_runner:295、play_resolver:467、llm_client:77,135、danmaku 双文件、parser_service:16 等）各自手写 timeout/UA；UA 魔法串 `Mozilla/5.0` 10 处硬编码，而收敛点 `lib/http/browser_ua.dart` 就在那里。

**修法**：非 isolate 场景统一走 `T4Request.dio` 或新增 `AppHttpClient.create()`（timeout/UA/adapter 统一）；isolate 内（media_proxy_isolate 等）保留独立（isolate 边界，情有可原）；UA 全部改引 browser_ua。
**验收**：analyze；grep 裸 `HttpClient(` 仅剩 isolate 文件与 http 层自身。

### R5 · utils 小工具去重 ★★★（纯函数搬迁，零风险）

| 重复 | 证据 | 收敛点 |
|---|---|---|
| `_toIntOrNull` 逐字 ×5 | t4_client:399 / cms_client:350 / drpy3_spider_client:163 / py_spider_client:348 / qjs_spider_client:167 | `lib/utils/` 新增或并入现有 num_ext |
| mm:ss 格式化 ×4 | history_page:218 / music_player_page:495 / island_capsule:353 / touch_gesture_layer:261（四种写法四种进位边界！） | `DurationUtils.formatDuration`（已存在） |
| 字节格式化 ×2 | profile_page:1053（无 B 档）vs shelf_page:211（含 B 档） | 统一含 B 档版本进 utils |
| JSON 大负载 isolate 降载重复实现 | drpy3_host:348-352 与 `JsonUtils.parseLarge` 同构 | 改调 JsonUtils |

**验收**：各文件测试绿；grep 计数归一。

### R6 · storage_pref 裸 key 清理 ★★

**证据**：key 收敛做了一半——`storage_key.dart` 206 常量、`SettingBoxKey.` 已用 264 次，但仍有 **60 处裸字符串**（`_setting.get/put('danmakuApiList')` :638/672/690、`'pyPluginEnabled'` :1001、`'autoPlayNextVod'` :588 等，同一 key 散 2-3 处）。

**修法**：裸 key 机械补常量（纯等价）；Pref 大类拆分见 §五 M4（中期项）。
**验收**：grep `_setting.get('` / `_setting.put('` 归零。

---

## 五、专项三：耦合与可维护性（结构性，按批次排期）

### M1 · debug_automation 上帝对象：switch 改注册表 ★★★★★（新增 action 的改动面从「全仓热点文件」变「独立小文件」）

**证据**：1541 行 / **116 个 case** 挤一个 `handle()` switch（`:167-1369`，761 行处已有多次插入留下的格式伤痕）；**76 个 import 其中 14 个直通 pages/**；service 层里 `Get.find<ShellController>` 等 9 处 + `Get.put(SearchController(), permanent: true)`（`:194`）——**一个 service 在替页面管理控制器生命周期**。传导链：改任何 controller 签名 → 必须同步改它 → 它编译失败全仓失败。

**修法**：改为 `Map<String, Future<String?> Function(String?)>` 注册表：
- 按域拆 handler 文件（tab / site / kernel / music / download / svc / agent / reader / local…），各域一个 `registerXxxActions(map)`；
- `handle()` 只查表分发 + 未知 action 报错（现有行为保持）；
- 顺带把 `Get.put(SearchController())` 挪回页面侧（自动化命令不应有生命周期副作用）。
**验收**：`adb broadcast action list` 输出与改前一致（116 个 id 全在）；全部 automation 冒烟通道（dump/tab/site/play）真机回归一轮。
**注意**：此项是纯结构移动，**不改任何 action 语义**——UiActions id 与 DebugAutomation action 是既有冒烟通道（CODE-REFACTOR-PLAN §二.6 纪律）。

### M2 · DetailController 拆 collaborator（最大单体，最后动）★★★

**证据**：2311 行 / 55 import / ~15 类职责（播放编排/内核降级/线路换源/画质/解析器池/弹幕 8 方法/历史续播/收藏/选集连播/重复模式/音乐接管 4 方法/阅读器分流/PiP/直写存储）+ **57 处 SmartDialog 等 UI API**；被 **21 个文件跨模块引用**（main/debug_automation/mcp_tool_registry/gateway_home/history/shelf/reader…）——UI 层拆了大半（widgets/ 9 文件），控制器没拆，是 god-controller。

**修法**（按内聚簇渐进，不一次性大爆炸）：
1. 第一批：**弹幕簇**（8 方法）拆 `DetailDanmakuCoordinator`——簇内最独立，练手建立范式；
2. 第二批：音乐接管簇（4 方法）拆 `MusicTakeoverCoordinator`；
3. 第三批：内核降级/画质簇（switchKernel/switchDecoderMode/_applyDegradeMemo…）；
4. UI 提示（57 处 SmartDialog）**不单独处理**——随簇拆分自然带走一部分，其余保持（项目无 Presenter 抽象，强引入违反最小改动原则）；
5. 21 个引用方经 `Get.find<DetailController>` 的门面暂时保留，簇拆分对外签名不变。
**验收**：每批独立 commit；播放全链路真机冒烟（起播/切集/切线路/弹幕开闭/音乐接管）。

### M3 · services → pages 反向依赖倒置 ★★★

**证据**：6 个 service 文件 import pages/：debug_automation（14 条，随 M1 解）、`gateway/mcp_tool_registry.dart:16-18`（detail_controller/shell_page/vod_controller）、`gateway/gateway_home.dart:5`、`gateway/push_inbox.dart:1-2`、`pip_service.dart:3`、`log/log_exporter.dart:8`。传导链：页面重构字段 → 网关协议同步断。

**修法**：MCP 网关命令改为消费**接口**（在 services 层定义 `VodQueryPort` 之类的最小接口，页面 controller 实现），pip/log 两处量小直接处理。**不引入 DI 框架**，GetX 现状下接口 + 注册即可。

### M4 · storage_pref 拆分（part 文件）★★

**证据**：单一 `abstract final class Pref` 284 访问器 22 个分区注释横跨全部模块。

**修法**：用 `part`/`part of` 按现有分区注释切 `pref_player.dart` / `pref_danmaku.dart` / `pref_playground.dart` / `pref_music.dart` 等——**`Pref.` 调用点 0 改动**（静态类拆文件不改 API）。先行项 = R6 裸 key 清理。

### M5 · 其余大文件拆分（纯移动，低风险高可读收益）★★

| 文件 | 现状 | 拆法 |
|---|---|---|
| plugins_page.dart 2177 | 底部 ~1050 行是 **16 张插件类型卡**（_qjsCard/_pyCard/_fjsCard/_agentCard/_binaryCard…卡与 uninstall/solidify 动作成对）+ `_showGatewayInfo` 235 行弹窗 + `_import` 126 行状态机 + 67 行内联 bindScope | 每类卡拆 widgets/ 独立文件自带动作；网关弹窗拆 gateway_info_sheet；导入流程抽 controller |
| site_manage_tab.dart 2161 | **无 widgets/ 子目录，拆分零开始**；`build()` 单方法 560 行；`_showManualDialog` 270 行；文件内已藏着 `_TvMenuAnchor`/`_ManualSourceCard` 两个待出文件类 | 先把文件内类出文件；再按电视 profile / T4 profile / 手动站点三个 section 拆 |
| appearance_tab.dart 1460 | 六个 settings tab 重复同一套 ListView+groupHeader+dense tile 样板（无共享 SettingsGroup/SwitchTile） | 先抽公共 settings 原语（六 tab 共用），再拆 Background/ColorSwatch 两 section |
| main.dart 752 | bootstrap 260 行串装 + `qjsMain()` 独立入口 + TV 全局键处理 + 2 个 observer + `_selfTestDetail` 发真网络 | bootstrap 按序拆步骤函数；qjsMain/observer/TV 键各自出文件 |
| debug_automation | 见 M1 | — |

### M6 · 静态定位器渗透（长期口径，不立项专项）★

量化现状：`SiteController.to` 99 处/19 文件、`MusicController.to` 77 处、`Pref.` pages 下 398 处、`GStorage.` pages 下 92 处直开 box（`danmaku_settings_sheet.dart:222-382` 连续 12 个 put）。**全面治理成本高且 GetX 生态下静态定位是常态**——本轮只立两条增量纪律（进 AGENTS.md）：
1. 新增代码：UI 层不直开 box（经 Pref/service），新 service 定位器不再新增 `.to` 静态门面（用 GetX 常规注册）；
2. `danmaku_settings_sheet` 这类连续直写点随下次功能改动顺手迁移，不做专项。

---

## 六、实施路线图

| 批次 | 内容 | 性质 | 预估 | 前置 |
|---|---|---|---|---|
| **B0（先做，半天）** | T1 tag 排除 + T2 verify + AGENTS.md 测试口径更新（54 用例→实际数） | 纯增量，零回归面 | 半天 | 无 |
| **B1（1 天）** | R1 播放器内核重复层删除 + R5 utils 去重 + R6 裸 key | 行为等价，机械 | 1 天 | 无 |
| **B2（1 天）** | R2 弹层二次收敛 + **G1 闸门脚本**（§七） | 等价 + 防复发 | 1 天 | B1 |
| **B3（1 天）** | T3 helpers 收敛（14 文件迁移）+ T5 拆分 | 测试基建 | 1 天 | B0 |
| **B4（2-3 天）** | R3 三件套收敛 + R4 HTTP/UA 收敛 + M1 debug_automation 注册表 | 结构但等价 | 2-3 天 | B2 闸门就位 |
| **B5（按周渐进）** | M5 大文件拆分（plugins → site_manage → appearance → main） | 纯移动 | 每文件半天 | 各自独立 |
| **B6（大单体，最后）** | M2 DetailController 簇拆分 + M3 接口倒置 + M4 Pref 拆文件 | 深水区 | 1-2 周 | M1 范式验证 |
| T4 GStorage 按需 | 缓做 | — | — | T3 完成后评估 |

每批收尾门禁：`flutter analyze --no-pub` 0 error + `dev.ps1 test`（快速全量）+ 本批相关真机冒烟。B0 完成当天即可兑现「默认测试分钟级以内」的体验改善。

---

## 七、防复发闸门（G 系，与整改同权重）

没有闸门的整改必复发（圆角第二轮实证）。全部走「pre-commit warn 级提示」起步，稳定后升 enforce——复用 `tools/doc_check.ps1` 的既有挂载模式（`.githooks/pre-commit`），新增 `tools/code_check.ps1`：

| 闸门 | 检查 | 级别 |
|---|---|---|
| G1 | ① `lib/plugin/mpv_kernel/` 出现与 common/utils 同名文件；② 新增裸 `showModalBottomSheet`（app_sheet.dart 白名单外）；③ 弹层圆角字面量 `Radius.circular(1[0-9])` 非 `Ds.r4` | warn → enforce |
| G2 | 新增 `HttpClient(` / `Dio(` 绕过 http 层（isolate 文件白名单外）；新增 `Mozilla/5.0` 硬编码 | warn |
| G3 | 测试文件 per-test `GStorage.init`（应走 initTestEnv）；裸 `127.0.0.1:5757` 无 `@Tags(['live'])` | warn |
| G4 | `_setting.get('` / `.put('` 裸 key | warn |

实现口径：PowerShell `git diff --cached --name-only` 只查**新增行**（存量不动、零误报），grep 规则与上文各 R 项验收口径一一对应——**闸门脚本就是验收口径的自动化**。

---

## 九、夜间批次实施留痕（2026-10-02）

- T1/T2 已实施（`40d0978`）：dart_test.yaml tags 段不支持 concurrency（示例笔误），串行由 dev.ps1 `-Live` 分支 `--concurrency=1` 实现。
- R1 已实施（`fa33df9`）：实际删除 18 文件（11 重复 + progress_bar 分叉 + 5 死 + bili_colors 连带死）；theme_ext 的 4 个 B 站色 getter 零使用故未保留。
- R2 已实施（`12bbea0`）：基座新增薄容器 `showAppSheetBox`（glassSheet/自适应高等特殊形态用），完整版 showAppSheet 留给标准形态；reader/music 系 8 处统一获得拖柄（基座「全库一套」哲学的预期视觉变化）。
- R3 部分实施（`9794974`）：R3-1 bootHeal 收敛落地；R3-2/R3-3 因非机械等价跳过（`_siteSeq` 自增点冲突 / SiteSearchState 非 Controller 且翻页参数化），留日间白盒。
- R4 已实施（`9794974`）：收敛走「构造工厂 AppHttpClient + UA 命名化」而非全量换 dio（HttpClient 请求级 API 各场景特化，构造收敛即达防散落目的）；三个私有 Dio 为注释载明的特化保留。
- M1 已实施（`9794974`）：单文件注册表化（`_buildActions()` map，116 action），域拆分文件与 Get.put 生命周期挪移留日间；tv34 前后 action list id 集合 diff 为空。

## 八、明确不做的事（防范围蔓延）

1. **不引入** mockito/build_runner/patrol/riverpod/drift 等新依赖——现有手写 fake + HttpServer mock 模式轻且快（测试冷启动无 codegen 债务是既有优点），mock HTTP 收敛用 T3 的 spawnMockServer 即可。
2. **不做** testWidgets 化改造——本项目 widget test 仅 13 文件 38 用例且全是单组件级，不是慢因。
3. **不立项** 静态定位器全面治理（M6 只立增量纪律）。
4. **不动** MPV 内核 controller 与 view 本体（1828/1558 行）——MPV 内核稳定优先，仅 R1 删其 support 层副本。
5. **不重构**桌面冻结条款下的 `PlatformUtils.isDesktop` 分支（2026-09-14 拍板维持）。
