# 电视设计（LIVE-DESIGN）

> 状态：已实施 ｜ 最后更新：2026-10-16 ｜ 关联代码：lib/services/t4/live_service.dart、lib/services/t4/epg_service.dart、lib/services/t4/live_profiles.dart、lib/pages/live/
> 目标：支持 T4 配置 JSON 中的 `lives` 数组：频道分组管理 + 播放。
> 播放复用现有双内核（桌面 MPV / Android Exo 或 MPV 插件）；缓冲用 `Pref.initLiveBuffer()`（已有）。

## 一、数据（drpyS lives 规格）

```jsonc
"lives": [ { "name": "央视", "type": 0, "url": "http://.../tv.txt", "epg": "..." } ]
```

- `type 0`：文本 m3u 格式（逐行）：`组名,#genre#` 分组行；`频道名,url`（可多 url 逗号分隔 = 备线）。
- `type 1`：JSON 数组 `[{"name":"...","urls":["..."],"group":"..."}]`。
- 解析器 `lib/services/t4/live_service.dart`：`Future<List<LiveGroup>> parse(LiveSource src)`
  —— GET url（超时 15s、失败重试 1 次）→ 按格式解析 → `LiveGroup{name, channels}` /
  `LiveChannel{name, urls:[...], currentUrlIndex}`。
- 配置来源：`SiteController` 从配置 JSON 顺带取出 `lives` 按 profile 分键存
  `GStorage.site('profileLives:<id>')`（2.2.30：此前只存全局 'lives' 键、切
  接口不换 lives，本地包的直播源切过去也显示不出来——电视源为空）；切接口时
  `_rebuildSites` 调 `applyProfileLives` 把当前接口的 lives 注入全局 'lives'
  键（电视页 `LiveSource.allFromConfig` 的读口径）。分键不存在时不动全局键
  （老版本数据兜底）。

## 二、页面（`lib/pages/live/`，shell 新增「电视」入口）

```
桌面：左栏频道组列表(160px) | 频道列表 | 播放器(上) + 频道面板(下)
移动：顶部播放器(16:9) + 下方 组chips + 频道列表；横屏全屏播放
```

- **播放器区尺寸（2026-10-16 用户实锤重设计「视频区占高过低、画面比例不对」）**：
  旧实现宽屏恒 340 高——1080p 屏仅 35%，且容器 4.5:1 与 16:9 画面撕裂观感。
  现按 16:9 视窗适配：宽屏先按内容区宽算 16:9 理想高，超上限（大屏 62% /
  矮视口 55%，其余让给下方频道/源面板）则按高反推宽——视窗即 16:9 居中，
  两侧透出页面背景而非大块黑边（对齐主流播放器：YouTube/B 站/央视影音）；
  窄屏（手机竖屏）维持全宽 16:9 + 55% 上限不变。

- 播放器：复用 DetailController 的内核创建逻辑抽出的 `_createKernel`（抽到共享 helper，
  detail 与 live 共用——修共享点，不复制）。setDataSource 直链，无嗅探/无选集/无进度记忆。
- 交换台：控制条上/下一台按钮 + 频道面板点击；换台 = 同 channel 内备线轮换（404/超时 5s 自动下一备线，
  备线尽 → toast「该频道不可用」）。
- 收藏频道（本地置顶组「我的收藏」，Hive `site('liveFavs')`）。
- ~~数字选台 / EPG 节目单：不做（无稳定数据源，YAGNI）~~ **2026-10-16 用户拍板推翻**：
  EPG 必须有（可不用但功能要有），不做全网聚合只消费配置已声明的 `epg` 源——
  「无稳定数据源」的否决前提不成立。实现见 §六；数字选台仍不做（另议）。

## 六、EPG 节目单与电视设置弹窗（2026-10-16 批次，用户设计确认）

**参照**：FongMi/TV（`<FongMi-TV>`，`EpgParser.java` 等——匹配策略/缓存策略/
占位符语义照抄）、webhtv（FongMi fork，行为同源）；UI 自行设计（参考用户截图
的「台标+当前节目/下一档+频道编号列表」信息布局）。

### 6.1 数据链（`lib/services/t4/epg_service.dart`）

- **来源**：源配置 `epg` 字段（接口 lives / 手动地址 / 本地覆盖层三者已通）→
  空则用 m3u 头 `url-tvg` / `tvg-url` 自动提取（`LiveService.extractEpgUrl`）。
- **格式**：XMLTV（`<channel id><display-name>` + `<programme start stop>`），
  gzip 自动识别解压；时间 `yyyyMMddHHmmss [±HHMM]`（无偏移=本机时区）。
- **频道匹配**（FongMi 三级策略）：`tvgId` 直查 → `tvgName`/`display-name` 别名 →
  频道名；匹配不上的频道不显示节目（不误配）。m3u 解析同步捕获 `tvg-id`/`tvg-name`
  入 `LiveChannel`。
- **缓存**：落 `<appSupport>/epg_cache/<md5(url)>.xml`，当日有效 + 6 小时过期
  重拉（FongMi 同口径）；失败回退旧缓存；超 7 天清理。
- **两种接口形态**：
  - 整表（静态 XMLTV / gz）：reload 后异步整表拉取附到全部频道（不阻塞起播）；
  - 日模板（含 `{name}`/`{id}`/`{ch}`/`{date}`）：play 路径逐频道懒拉，
    占位符语义照 FongMi Channel 级 epg（`{id}`→tvgId、`{name}`→tvgName 优先、
    `{date}`→yyyy-MM-dd）。

### 6.2 UI（`lib/pages/live/live_page.dart`）

- **频道信息区**（`_epgSection`，移动端当前频道卡下方）：台标 + 「正在播：HH:mm-HH:mm 节目名」
  + 「下一档：HH:mm 节目名」；无节目单显示「暂无节目单信息」占位。**整卡可点**
  （触摸 onTap + 遥控 OK，DsFocusable 宿主；右侧 ⌄ 展开图标提示）→ 全天
  节目弹层（2026-10-16 用户需求：移动端空间小看不到全部时段）。
- **全天节目弹层**（`lib/pages/live/widgets/live_epg_sheet.dart`，UiActions
  `live.epg`）：头部台标+频道名+「今日节目单 · 共 N 档」；列表 `itemExtent`
  固定行高 + **自动定位**（`initialScrollOffset` 按当前档索引 -2 行，上方留
  两行上下文）；当前档主色高亮 + 「正在播」徽标、过去档灰显；行内 DsFocusable
  （TV 遥控遍历滚动 + `ensureVisible` 自动滚入）；无节目单显示 EPG 配置引导。
- **桌面频道面板**（`_channelPanel`）：同上 + 当日全天节目时间轴（当前档主色高亮，
  可滚动）；`ch.epg` 是对象内部字段更新——attach 后必须 `currentChannel.refresh()`
  显式通知（Obx 不感知，真机实锤）。
- **设置入口**：频道卡/面板右上齿轮（UiActions `live.settings`）→ 电视设置弹窗。

### 6.3 电视设置弹窗（`lib/pages/live/widgets/live_settings_sheet.dart`）

用户需求原文：「加个按钮点击后弹窗电视设置，方便设置和切换电视源，不然每次还要
跑到设置界面调整再回来」。实现：

- **切源列表**：手动地址（标「手动」）+ 接口 lives（标「接口」+ `EPG ✓` 徽标），
  点选即切换并重载频道表；手动启用中额外显示「切回接口默认电视源」项。
- **管理入口**：底部「管理电视源（增删改/排序/EPG 地址）」→ 深链设置页源管理
  tab 0（增删改仍归设置页，弹窗只做切换——职责分离）。
- **源管理页电视源区（2.2.31）**：除「添加电视地址」（输链接）外，另有
  「添加电视文件」——FilePicker 只让选 .m3u/.txt，`LiveProfiles.fromFilePath`
  按文件名起名、地址存 `file://` 路径，进同一张手动表，改名/删除/排序走
  同一 ⋮ 菜单；已加过同一文件不重复加、直接切过去；文件不复制，移走或删
  掉后该源读不到频道表。
- **刷新**：右上刷新钮重拉当前源。
- 键语义：手动源切 = 写 `customLiveUrl`；接口源切 = 写 `defaultLiveUrl` 且清
  `customLiveUrl`（与设置页两键一一对应）。
- **共享层收敛**：`lib/services/t4/live_profiles.dart`（LiveProfiles）为
  `liveProfiles`/`livesOverrides`/`customLiveUrl`/`defaultLiveUrl` 四键的
  唯一读写实现——设置页源管理与弹窗双消费，防双源漂移。

### 6.4 自动化与联调

- `live` 动作支持可选 `epg=<EPG地址>` 段（`live <url> epg=<epgUrl>`），
  EPG 联调/自动化测试通道。
- UiActions：`live.settings`（齿轮）、`live.fav`（收藏）、
  `live_settings.source.<i>` / `live_settings.follow.default` /
  `live_settings.manage` / `live_settings.refresh`。
- 真机验收（2026-10-16 当贝 MAX1 全链过）：EPG 整表显示（正在播/下一档/时间轴
  当前档高亮）/ 设置弹窗（选中态/手动接口标记/EPG 徽标）/ 切源重载 / 回切恢复。
- 单测：`test/epg_service_test.dart` 14 用例（解析/匹配/时间双形态/坏档跳过/
  gzip 全链/m3u 属性与地址提取）。

### 6.5 全局 EPG 兜底源（2026-10-16 同批次追加）

源侧 epg 缺失/失效时的稳定性保障（「稳定 EPG 服务」），详细设计
（含开源源实测对比与 iptv-tool 移植评估）见
[EPG-SERVICE-DESIGN.md](EPG-SERVICE-DESIGN.md)。要点：

- 候选链逐级兜底：**整表/** **逐频道** 均为「源配置 > m3u url-tvg >
  全局兜底（`Pref.epgGlobalUrl`）」；键缺省 = 内置**老张EPG（51zmt）
  逐频道**（实测直连稳定；112114 在部分网络不可达仅作备选预置）。
- 名称容错：匹配侧四级（精确 → 前缀模糊，最长优先防 `CCTV10` 吃 `CCTV1`）；
  拉取侧名变体（tvgName → 频道名 → 清后缀名），兼容各源命名差异；
  占位响应（`channel_name=未提供`）与广告后缀识别拦截。
- 电视设置弹窗「EPG 设置」tab：三预置源切换 + 候选链说明。

### 6.6 EPG 设置 UI 完善与降级保障（2026-10-16 第二批，用户三问）

用户问：移动端怎么设 EPG？点播接口拉取的 EPG 地址怎么在设置里看到、方便
切换「与接口一致」或自定义？接口 EPG 坏了怎么自动降级？对应三处落地：

1. **入口与可见性**（Q1/Q2）：电视页频道卡齿轮 → 「EPG 设置」tab 顶部新增
   **「当前生效源的 EPG」卡**——直显当前生效电视源的两个来源：本源自带
   `epg`（**点播接口 lives[i].epg** / 手动地址表单所配，2026-10-16 用户
   实锤澄清：epg 从来不在点播配置一级键，都在 lives 里；数据链一直正确：
   `_storeLives` 原样存 lives 含 epg → `LiveSource.fromJson` 读 epg）与
   m3u 头 `url-tvg` 提取值；都没有时明示「将直接使用下方全局兜底源」。
   卡内附「已检测到 / 已熔断·用兜底」状态徽标——**EPG 的真实状态首次
   可视**（此前完全不可见，只能靠猜「为什么没节目单」）。按源类型分述：
   手动源显示「手动地址所配 EPG：未配置（可在 设置→源管理 编辑该地址
   补填，或点下方接口地址一键套用）」；接口源显示「接口下发 EPG」。
   **「点播接口的电视源（lives）下发的 EPG」清单**（2026-10-16 第二批
   补）：列出 allFromConfig 里所有带 epg 的 lives 条目，每条「套用」
   按钮 → `LiveProfiles.updateEpg` 写入手动条目 →
   `refreshActiveSourceConfig()`（`_source` 是启动时构建的副本，只改
   存储卡片/播放链不更新——真机实锤；抽 `resolveActiveSource()` 单点
   解析，_init 与套用共用）。
2. **切换模式**（Q2）：「跟随电视源的 EPG」开关（`Pref.epgFollowInterface`，
   缺省开）——开 = 电视源自带 EPG 优先、失效自动降级；关 = 忽略电视源
   自带地址只用所选源。下方全局兜底源列表 + **「自定义 EPG 地址…」
   输入框**（支持 `{name}`/`{id}`/`{date}` 占位符；留空保存 = 关闭兜底）。
3. **降级保障**（Q3）：①候选链（已有）：源自带 → m3u url-tvg → 全局兜底，
   逐级尝试先成者胜；②**熔断**（本批新增）：某地址连续 2 次网络失败 →
   冷却 30 分钟，期间**不再发网络**（陈旧缓存兜底服务），到期自动重试，
   成功即复位；按**模板键**计数（逐频道的各名字变体共享计数，否则失败
   被名字变体打散永不触发）；③逐频道拉取超时收窄 20s→8s（挂死接口不再
   拖着每个频道等满超时）；④调试面：`EpgService.isCoolingUrl` + 设置卡
   徽标 + `[epg] breaker OPEN` 日志。真机实证：套用用户截图里那条
   crestekk 地址后（实际 404），卡片即时显示地址且徽标转「已熔断·用
   兜底」——降级链可视可证。
- UiActions：`live_settings.epg.custom` / `.follow` / `.apply.<i>`（新
  控件注册铁律）。
- 单测：`test/epg_service_test.dart` 23 用例（候选链纯函数三分支/熔断
  状态机四态/跟随开关默认值）+ `test/live_profiles_test.dart` 4 用例
  （updateEpg 命中与未命中静默/额外键 marketId 保留/overrides 双空删除）。

## 三、内核差异

| 内核 | 处置 |
|---|---|
| MPV | 直链 m3u8/flv 原生可播；`initLiveBuffer()`（低延迟小缓冲） |
| Exo | m3u8/mpegts 原生支持；flv 视源而定（不支持则自动切 MPV 内核一次，失败提示） |

## 四、边界

| 场景 | 行为 |
|---|---|
| 无 lives 配置 | 电视页空态「当前接口未提供电视源」 |
| 频道 url 非直链（网页） | 不嗅探（电视无此场景），报「不可用」 |
| 节目间切换内核 | 与点播共用 `Pref.playerKernel`，不单独存 |

## 五、实施清单与验收

1. live_service 解析器 + 单测（txt/JSON 样例各一，`test/live_test.dart`）。
2. importConfigJson 存 lives；LiveController + 页面 + shell 入口。
3. 内核创建逻辑抽共享 helper（detail 重构点，回归点播链路）。
4. 验收：真实 IPTV txt 源分组浏览 + 换台 + 备线轮换 + 收藏；双端各跑一遍。
