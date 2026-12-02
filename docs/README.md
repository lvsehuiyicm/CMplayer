# docs/ 文档地图（README）

> 状态：持续维护 ｜ 最后更新：2026-12-01
> 本页是 `docs/` 的入口与全量地图。**改代码先读 [ROADMAP.md](ROADMAP.md)（任务总调度）；动 T4 协议先读 [SOURCE-COMPAT.md](SOURCE-COMPAT.md)（已知差异矩阵，新坑先补表再修）**。
> 全量覆盖当前 `git ls-files docs` 的受控文件（本页自身除外）；**状态以各文档元信息块为唯一源**，本表只做镜像。
> 本表**不含日期列**——日期是各文档元信息块的职责，复制到这里必然漂移（2026-12-01 清理时发现有 39 处日期与元信息块不一致）。

## 目录速览（收纳标准）

| 目录 | 收纳标准 |
|---|---|
| `docs/（顶层）` | 顶层仅放活文档 / 总纲：ROADMAP / SOURCE-COMPAT / RELEASE / DESIGN |
| `t4` | T4 协议 / 源管理 / 播放链路协议 |
| `web` | Web 源（HTML UI 自由源 / window.ds 桥） |
| `player` | 播放器内核 / 控制栏 / 渲染 / 播放期行为与伴生能力 |
| `plugin` | 插件体系全机制 / 中心 / 分发 / 各引擎插件 |
| `agent` | App 内置 Coding Agent |
| `lab` | 实验室孵化功能（Linux 沙盒等） |
| `archive` | 被明确取代 / 降级为背景资料 |
| `music` | 音乐播放器及其形态演进 |
| `reader` | 小说 / 漫画阅读与书架 |
| `ui` | 页面 / 交互 / 视觉设计 + App 级体验功能 |
| `infra` | 横切基建与专项审计（网关 / 日志诊断 / 体积性能复用审计） |
| `reference` | 外部资料快照（原文不改动） |
| `changelog` | 版本档案，一版一档（v<版本>.md） |

## 地图主表

### 顶层 · 活文档 / 总纲

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/DESIGN.md](DESIGN.md) | 项目定位 / T4 协议规格 / 架构分层（其余文档的协议基线） | 持续维护 |
| [docs/RELEASE.md](RELEASE.md) | 出包步骤 / 版本规则 / 回归门禁 / crash.log | 持续维护 |
| [docs/ROADMAP.md](ROADMAP.md) | 任务总调度：阶段划分 / 任务→文档索引 / 完成标记 | 持续维护 |
| [docs/SOURCE-COMPAT.md](SOURCE-COMPAT.md) | 源兼容矩阵（已知差异），新坑先补表再修 | 持续维护 |
| [docs/plugin-build.md](plugin-build.md) | 插件制作通用指导（AI 提示词模板）：六形态判定 / binary·server·source·live·apk 真实 schema / 源引擎对照与四类源格式 / action 协议 / 打包与上架纪律 | 已实施 |
| [docs/OPENSOURCE-BUILD.md](OPENSOURCE-BUILD.md) | 开源可复现构建核验：全量扫描依赖项是否引用本机绝对路径（pub path/git 源 / gradle 仓库与签名 / 原生 so / tools 脚本），结论=build 层已可复现，脚本层 4 处本机路径已参数化；附提交前自检与 fresh clone 出包前提 | 已实施 |
| [docs/ARCHITECTURE.md](ARCHITECTURE.md) | 目录结构与架构统筹：开源前收敛 lib/ 与工程根目录布局到声明式、可一眼读懂的职责分层；纯搬家+import 对齐的零功能回退迁移方案（pages/common 拆分 / services 分域 / 死目录与 pro 命名清理 / 根目录收敛），分 6 批独立可交付（B1–B6 已全部落地） | 已实施 |

### security/ · 源码风险审计

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/security/SOURCE-RISK-CHECK-DESIGN.md](security/SOURCE-RISK-CHECK-DESIGN.md) | 源检测·风险检测模式：批量静态扫描本地 py/js(dr2/dr3/cat)/php/html 源代码风险（双视图清洗 + v2 评分 + 邻近启发式，移植 PythonSourceSecurityAuditor）；**规则集=JSON 规则包插件化**（assets 内置基线 + 导入整体替换，市场 type=riskrules 预留），Isolate.run 并发纯 CPU 毫秒级/源 | 已实施（真机 136 源 2s 扫完：safe 111/warn 5/block 4/skipped 16） |

### t4/ · T4 协议、源管理与播放链路协议

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/t4/ACTION-DESIGN.md](t4/ACTION-DESIGN.md) | T4 Action 动态页面设计（设置中心 / 插件 UI 基座） | 已实施 |
| [docs/t4/ACTION-INTEGRATION-GUIDE.md](t4/ACTION-INTEGRATION-GUIDE.md) | T4 Action 对接完整指南（壳子无关） | 设计稿 |
| [docs/t4/CMS-ADAPTER-DESIGN.md](t4/CMS-ADAPTER-DESIGN.md) | CMS 资源站（t0 XML/t1 JSON）适配器：CmsClient + 播放分流 + 导入收录 | 已实施 |
| [docs/t4/FOLDER-DESIGN.md](t4/FOLDER-DESIGN.md) | vod_tag=folder 目录型条目适配（文件管理器式源） | 已实施 |
| [docs/t4/MERGE-LIST-DESIGN.md](t4/MERGE-LIST-DESIGN.md) | 合并分类（mergeList=1）：整分类并表单线路选集 | 已实施 |
| [docs/t4/PARSE-MANAGE-DESIGN.md](t4/PARSE-MANAGE-DESIGN.md) | 解析管理（用户自定义 jx 解析接口管理/启停/探活/官源识别） | 已实施 |
| [docs/t4/PROXY-PLAY.md](t4/PROXY-PLAY.md) | 代理播放模板（unified-proxy） | 已实施 |
| [docs/t4/PUSH-PROTOCOL.md](t4/PUSH-PROTOCOL.md) | push:// 与 co@ 聚合标识（push_agent 中转） | 已实施 |
| [docs/t4/SNIFFER-DESIGN.md](t4/SNIFFER-DESIGN.md) | 无感嗅探 / 自定义规则页 / 超时重试 / Windows headless | 已实施（Windows 按决策禁用） |
| [docs/t4/SOURCE-CHECK-DESIGN.md](t4/SOURCE-CHECK-DESIGN.md) | 批量源检测（在线/手动/本地全类型四步链式检测 + 分桶并发 + 三态评分）+ 源级启用/禁用（disabledSiteKeys）+ 删除进回收站（/sdcard/dsplayer/trash，30 天可恢复） | 部分实施（当贝 MAX1 真机遥控验收待做） |
| [docs/t4/SOURCE-PROFILE.md](t4/SOURCE-PROFILE.md) | 多配置接口管理（单选启用 / 拖拽排序 / 整体切换） | 已实施 |
| [docs/t4/TEXT-PREVIEW-ACTION-DESIGN.md](t4/TEXT-PREVIEW-ACTION-DESIGN.md) | 文本类文件直通预览（py/md/html/pdf 等动作通道跳过详情页；text/markdown 新组件 + webview 复用 + PdfRenderer 桥） | 已实施 |

### web/ · Web 源（HTML UI 自由源）

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/web/WEB-SOURCE-DESIGN.md](web/WEB-SOURCE-DESIGN.md) | Web 源设计（TVBox type=3 家族 html 分支）：api=HTML 页面的「UI 即源」（sourceType='web'，py 先判同构 isPy），spider/html 自动扫描 + 手动 web:// 添加，首页/点播内容区整体让位 WebView 渲染 + 全屏路由页 + window.ds 桥（env/req 免跨域/store/打开详情页/播放/导航全能力）+ webview 动作与文本预览页统一注入 + fm 兼容别名 | 部分实施（P0 已落地 + tv34 播放链全绿；TV 真机与 Windows WebView2 PoC 待做，验收结果见 tmp/t3-implementation/REPORT.md） |
| [docs/web/web-source-prototype.html](web/web-source-prototype.html) | Web 源交互原型（html，手机壳/TV 壳/全屏三态 + 暗色星云示例源卡片墙 + ds 桥 API 控制台信封演示 + fm→ds 映射表，配套 WEB-SOURCE-DESIGN.md） | 设计稿 |
| [docs/web/WEB-FM-FULL-COMPAT-DESIGN.md](web/WEB-FM-FULL-COMPAT-DESIGN.md) | ds 桥全量升级设计（webhtv WebHome fm 对象完整对标）：fm 兼容层从标杆源子集扩到 webhtv 公开 API 全集——fm.vod/stat/ctrl/history/device/site/config/pan 降级/reload/openKeep·openSetting/urlchange 事件/CSS 变量补齐，webhtv 首页应用零改动可跑 | 已实施（P0+P1+P2 全落地；真机自验页 28PASS/0FAIL/1SKIP + GM 探针 8/8 + stat·ctrl 往返全过；残余人工项见 tmp/fm-full-compat/REPORT.md） |
| [docs/web/WEB-WINDOW-DESIGN.md](web/WEB-WINDOW-DESIGN.md) | Web 源多开挂机窗口 v2：WebPane 链接钮菜单「新窗口打开」→ 原生 WebView 独立任务栈（taskAffinity 裂栈 + MULTIPLE_TASK 多卡多开，上限 3）沉浸全屏（#fs=1 + 浮钮 + BACK 三层），**ds 桥全能力**——信封经 webwin 通道转发主引擎 DsBridge（req/store/openVod/播放），哨兵 resolver 借道窗口 evalJs 回查，Cookie 与主窗互通登录态 | 已实施（真机桥链路/BACK/多开核心全过；登录态与沉浸视觉留日常确认） |

### player/ · 播放器内核 / 控制栏 / 渲染 / 伴生能力

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/player/BUILD-MPV-LITE.md](player/BUILD-MPV-LITE.md) | 自编译精简 MPV 构建指南（插件瘦身） | 部分实施（构建脚本已固化，NDK 编译待 WSL2 执行） |
| [docs/player/BRIDGE-KERNEL-DESIGN.md](player/BRIDGE-KERNEL-DESIGN.md) | 桥接式内核插件设计（IJK 首发，DexClassLoader 同进程桥接） | 已实施（Ali 部分待立项） |
| [docs/player/CONTROL-BAR-UNIFY-DESIGN.md](player/CONTROL-BAR-UNIFY-DESIGN.md) | 控制栏统一与内核无缝切换设计 | 已实施 |
| [docs/player/CONTROLBAR-VISUAL-REWORK.md](player/CONTROLBAR-VISUAL-REWORK.md) | 控制栏视觉规格返工任务书（P5） | 已实施 |
| [docs/player/DANMAKU-DEFLATE-FIX.md](player/DANMAKU-DEFLATE-FIX.md) | 弹幕 deflate 压缩修复任务书 | 已实施 |
| [docs/player/DANMAKU-DESIGN.md](player/DANMAKU-DESIGN.md) | 弹幕：解析 → 渲染 → 设置/快捷开关 全链路 | 已实施 |
| [docs/player/DANMAKU-API-INTEGRATION.md](player/DANMAKU-API-INTEGRATION.md) | 弹幕服务（danmu_api）接入参考 + 本仓实现差距核对 | 背景资料 |
| [docs/player/DLNA-CAST-DESIGN.md](player/DLNA-CAST-DESIGN.md) | DLNA 投屏（手机控制点 → 盒子 MediaRenderer：SSDP 发现 + AVTransport SOAP 控制 + mediaProxy 转发可达） | 已实施 |
| [docs/player/EXO-EMBEDDED-SUBTITLE-DESIGN.md](player/EXO-EMBEDDED-SUBTITLE-DESIGN.md) | Exo 内嵌字幕轨透出（video_player fork D5 补丁）：原生 onCues/onTracksChanged → 旁路 MethodChannel → 现有自绘层，HLS WebVTT/容器文本轨文本形式出字（与 MPV 口径对齐） | 已实施（真机 K60U 验收过；样式 9 项走共享 Overlay 链未逐项复测） |
| [docs/player/FIXAD-M3U8-DESIGN.md](player/FIXAD-M3U8-DESIGN.md) | m3u8 智能去广告（fixAdM3u8Ai 依托 qjs eval 档清洗清单，网关 /fixad 代理路由 + 三级降级 + 三内核三点面板开关） | 已实施（真机验收待做） |
| [docs/player/DOLBY-VISION-HDR-DESIGN.md](player/DOLBY-VISION-HDR-DESIGN.md) | 杜比视界 / HDR 播放支持（探测驱动按需启用：DV 源探测 → MPV gpu-next → 设备能力探测自动软解 → Exo decoderFallback 恒开；参照 FongMi TV 调研） | 设计稿 |
| [docs/player/EXO-DECODER-MODE-DESIGN.md](player/EXO-DECODER-MODE-DESIGN.md) | Exo 解码方式切换（硬解 / 软解透明化） | 部分实施（G3 鸿蒙真机复测待做） |
| [docs/player/HARMONY-DECODER-OPTIONS-DESIGN.md](player/HARMONY-DECODER-OPTIONS-DESIGN.md) | 鸿蒙 4.2 解码器备选方案（media3 升级 / 预编译软解扩展） | 设计稿 |
| [docs/player/HARMONY-DIAG-DESIGN.md](player/HARMONY-DIAG-DESIGN.md) | 鸿蒙 4.2 播放兼容性诊断与日志增强 | 部分实施（P4 社群灰度待发版） |
| [docs/player/HARMONY-EXO-COMPAT-DESIGN.md](player/HARMONY-EXO-COMPAT-DESIGN.md) | 鸿蒙 / 华为设备 Exo 解码兼容性处理 | 部分实施（G4 鸿蒙真机灰度复测待做） |
| [docs/player/PLAYBACK-COMPAT-DESIGN.md](player/PLAYBACK-COMPAT-DESIGN.md) | 播放兼容性补齐（probe 自查 / 电视协议预判选核 / 探测增强） | 已实施 |
| [docs/player/LIVE-DESIGN.md](player/LIVE-DESIGN.md) | 电视：lives 解析 / 三列布局 / 双内核 / 收藏 + EPG 节目单与电视设置弹窗（§六，2026-10-16，推翻原 YAGNI 否决） | 已实施 |
| [docs/player/EPG-SERVICE-DESIGN.md](player/EPG-SERVICE-DESIGN.md) | EPG 稳定服务：全局兜底链（源自配 > m3u url-tvg > 全局预置）+ 名称容错四级匹配 + 开源源实测调研（51zmt 默认/112114 备选）+ iptv-tool 移植评估（PHP 运行时扩展实测齐备，方案 A 待许可拍板） | 已实施 |
| [docs/player/MPV-RENDER-DESIGN.md](player/MPV-RENDER-DESIGN.md) | MPV 插件三联修复（渲染分支化 / 控制栏 loading 兜底 / 开关生效时机） | 已实施 |
| [docs/player/MPV-UPSTREAM-REFERENCE-DESIGN.md](player/MPV-UPSTREAM-REFERENCE-DESIGN.md) | 上游参考工程：Predidit/media-kit 零回归摘取框架（MPV 优化完善阶段任务书，T1 已实施） | 部分实施（真机回归矩阵待做） |
| [docs/player/PLAYER-DISPLAY-DESIGN.md](player/PLAYER-DISPLAY-DESIGN.md) | 播放器分辨率直显 + 竖屏短剧全屏适配 | 已实施 |
| [docs/player/PLAYER-ENHANCE.md](player/PLAYER-ENHANCE.md) | 跳过片头片尾 / 倍速记忆 / 循环模式 / Android PiP | 已实施 |
| [docs/player/PLAYER-FIX-BATCH4-DESIGN.md](player/PLAYER-FIX-BATCH4-DESIGN.md) | 播放器问题批次④设计文档 | 已实施 |
| [docs/player/PLAYER-REMOTE-KEYMAP.md](player/PLAYER-REMOTE-KEYMAP.md) | 播放器遥控键位与交互规范（全屏两段式路由/预览净化/坑清单，活文档） | 部分实施（菜单钮面板化/上键长按倍速待跟进） |
| [docs/player/SUBTITLE-DESIGN.md](player/SUBTITLE-DESIGN.md) | 字幕功能设计（外挂字幕双管线：MPV uri + Exo/IJK 自绘 · 轨道面板 · 样式系统 · assrt 在线搜索 P1 · T4 subs 协议 P2；参照 FongMi TV） | 已实施（P2 括注：drpyS 服务端下发待生态） |
| [docs/player/TOUCH-GESTURE-DESIGN.md](player/TOUCH-GESTURE-DESIGN.md) | 播放器触摸手势增强（Exo/IJK 补齐亮度/音量/快进快退，参照 FongMi TV 调研） | 已实施 |
| [docs/player/VIDEO-SCALE-DESIGN.md](player/VIDEO-SCALE-DESIGN.md) | 画面比例设置三内核统一（FongMi 同款，基准盒+FittedBox 同构） | 已实施 |
| [docs/player/control-bar-mockup.html](player/control-bar-mockup.html) | 控制栏原型（html） | 设计稿 |
| [docs/player/subtitle-prototype.html](player/subtitle-prototype.html) | 字幕功能原型（html，轨道/样式/搜索三面板交互 + 实时字幕预览） | 设计稿 |

### plugin/ · 插件体系全家族

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/plugin/BATCH-20260917-DESIGN.md](plugin/BATCH-20260917-DESIGN.md) | 2026-09-17 需求批次（tmp/todo/todo1.md 11 项）：IDM+/首页错位/搜索布局/py 回归回收 1.0.5/内置服务 drpys+T4-PHP/运行时路径统一/PHP_PATH 统一 | 已实施 |
| [docs/plugin/BINARY-PLUGIN-DESIGN.md](plugin/BINARY-PLUGIN-DESIGN.md) | 二进制插件机制设计（通道②落地） | 已实施 |
| [docs/plugin/DR2-DR3-ARCHITECTURE-FAQ.md](plugin/DR2-DR3-ARCHITECTURE-FAQ.md) | DR2/DR3 架构与链路 FAQ（dr2 侧有效，dr3 部分已被换核取代） | 已实施 |
| [docs/plugin/DR2-OPT-DESIGN.md](plugin/DR2-OPT-DESIGN.md) | DR2（drpy2/QJS）适配优化方案 | 已实施 |
| [docs/plugin/DR3-QJS-ULTRA-MIGRATION.md](plugin/DR3-QJS-ULTRA-MIGRATION.md) | drpy3 换核迁移：fjs → qjs_ultra（现行权威；含 2026-10-01 引擎 worker isolate 化与 qjs ≥ 1.0.5 前提；取代已退役的 DRPY3-PLUGIN-DESIGN） | 已实施 |
| [docs/DR3-PROBE-DESIGN.md](DR3-PROBE-DESIGN.md) | drpy3 能力探针源设计（分类=手册章节，条目点击实测引擎能力） | 设计稿 |
| [docs/plugin/PC-PLUGIN-DESIGN.md](plugin/PC-PLUGIN-DESIGN.md) | PC 端插件机制：五种 PC 形态（QJS 内置 dll/官方运行时 win32 包/系统探测/binary 服务/资源数据包），APK 形态不移植；插件中心三 Tab 硬门放开 + 市场 PC 化 + 本地源目录桌面化（P0/P1/P2 分期） | 部分实施（本体代码面 P0/P1/P2 已落地；§八 PC 端到端验收待 Windows 安装包装机） |
| [docs/plugin/PC-PY-EXEC-DESIGN.md](plugin/PC-PY-EXEC-DESIGN.md) | PC 端 Python 源本地执行：python-win 常驻 HTTP worker（127.0.0.1 端口段 57591~57610 探测递补）复用移动端 manager.py 引擎，PyPluginManager 唯一分叉点（PyWorkerClient HTTP 适配），py-local 目录/依赖管理入口/检测文案 PC 放开 | 部分实施（P0+P1 已完成 2026-10-10，P2 观察项未做；live 端到端 6/6 全绿，真机 UI 验收待用户） |
| [docs/plugin/pc-plugin-prototype.html](plugin/pc-plugin-prototype.html) | PC 端插件中心原型（html，桌面窗口 Rail 形态，插件/服务/市场三 Tab + 平台徽标 + 系统运行时探测态） | 设计稿 |
| [docs/plugin/PLAYGROUND-DESIGN.md](plugin/PLAYGROUND-DESIGN.md) | 编程调试界面：workspace 工作区（js/php/py + hello 示例）+ 编辑器（二期 re_editor 高亮已实施）/终端控制台 + 四运行时通道（qjs evalScript 现成 / php·node one-shot / py AIDL 新增 execCode） | 部分实施（仅 node 通道实跑待验） |
| [docs/plugin/playground-prototype.html](plugin/playground-prototype.html) | 编程调试界面原型（html，配套 PLAYGROUND-DESIGN.md） | 设计稿 |
| [docs/plugin/PLUGIN-DESIGN.md](plugin/PLUGIN-DESIGN.md) | 内核插件机制（检测 / 跨包 dlopen / 回退；§八 import 型统一生命周期） | 已实施 |
| [docs/plugin/PLUGIN-DISTRIBUTION.md](plugin/PLUGIN-DISTRIBUTION.md) | 插件分发与版本管理 | 已实施 |
| [docs/plugin/PY-FS-GUARD-DESIGN.md](plugin/PY-FS-GUARD-DESIGN.md) | py 源文件系统守卫（零存储权限铁律 + fs_guard 白名单 + 逃逸面封堵） | 部分实施（真机验收待做） |
| [docs/plugin/PY-PLUGIN-DESIGN.md](plugin/PY-PLUGIN-DESIGN.md) | Py 爬虫源插件设计（Chaquopy） | 已实施 |
| [docs/plugin/PY-SOURCE-PROTECT-RESEARCH.md](plugin/PY-SOURCE-PROTECT-RESEARCH.md) | py 源代码保护（pyc/so/PyArmor 对比；路线 A pyc 已落地） | 部分实施（A 已实施；B 未做） |
| [docs/plugin/QJS-PLUGIN-DESIGN.md](plugin/QJS-PLUGIN-DESIGN.md) | QJS 插件（mpv 式 so 载体 + 宿主 FFI 执行） | 已实施 |
| [docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md](plugin/QJS-PROCESS-ISOLATION-DESIGN.md) | QJS 引擎进程隔离（:qjs 子进程 + 会话级 IPC + 崩溃自愈，华为崩溃根治） | 部分实施（A/B/C 已实施，灰度开关待真机验证；D/E 待续） |
| [docs/plugin/SERVICES-DESIGN.md](plugin/SERVICES-DESIGN.md) | 服务：插件中心 Tab 化 + 用户自定义进程服务（占位符四件套/自启/常驻/探活/导入导出；nodejs/php 运行时插件包已交付） | 部分实施（拖动排序/导入导出真机交互验收待做） |
| [docs/plugin/services-prototype.html](plugin/services-prototype.html) | 服务页原型（html） | 设计稿 |
| [docs/plugin/SERVICE-DEMO-DESIGN.md](plugin/SERVICE-DEMO-DESIGN.md) | 服务 Demo 引导（一键创建 node/php 探针服务）+ 「打开 Web」通用按钮 + server/<运行时>/<用途> 目录约定 | 已实施（真机 K60 Ultra 双 demo 全链路验收） |
| [docs/plugin/service-demo-prototype.html](plugin/service-demo-prototype.html) | 服务 Demo 引导原型（html） | 设计稿 |
| [docs/plugin/SERVICE-PATH-INSERT-DESIGN.md](plugin/SERVICE-PATH-INSERT-DESIGN.md) | 服务表单路径插入：SAF 选文件/目录一键回填启动参数（tree/document URI 解码 + __sdcard__ 归一） | 已实施（真机验收通过） |
| [docs/plugin/service-path-insert-prototype.html](plugin/service-path-insert-prototype.html) | 服务表单路径插入原型（html） | 设计稿 |
| [docs/plugin/PC-NATIVE-PLUGIN-SPLIT-DESIGN.md](plugin/PC-NATIVE-PLUGIN-SPLIT-DESIGN.md) | PC 原生库插件拆包 + MDK 缺省内核：qjs-win/mpv-win 市场插件化（native-lib 消费模式）+ fvp(MDK) 内置为 Windows 缺省内核，本体 46→约33MB。§〇=实施结论（四处偏差：libmpv: 直载替 SetDllDirectoryW、/DELAYLOAD 延迟加载、空壳保留 pluginClass+CMake、win 包不进 PluginDescriptors.all） | 已实施 |
| [docs/plugin/binary-plugin-prototype.html](plugin/binary-plugin-prototype.html) | 二进制插件原型（html） | 设计稿 |

### agent/ · App 内置 Coding Agent

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/agent/AGENT-DESIGN.md](agent/AGENT-DESIGN.md) | App 内置 Coding Agent（NextChat H5 + AgentRuntime + 本地脚本工具闭环） | 已实施 |
| [docs/agent/AICHAT-REMOTE-DESIGN.md](agent/AICHAT-REMOTE-DESIGN.md) | AI 远程遥控：aichat 局域网直达（网关 bootstrap 注入）+ MCP 重构标准 Streamable HTTP（session/SSE 双模/GET 长流/进度）+ 工具注册表单源化（MCP/aichat/语音三端消费）+ app_action/截图控制五件 | 已实施（§九清单验收与多设备并发实测待做） |
| [docs/agent/MCP-CAPABILITY-DESIGN.md](agent/MCP-CAPABILITY-DESIGN.md) | **MCP 能力全景与扩展指南**：79 工具全清单（源查询 11 / 源管理 19 / 媒体库 13 / 系统 19 / 源开发 7 / 沙盒 4 / 壳子控制 6）+ 按域拆分的代码组织 + annotations/instructions 协议增强 + 通用作业表模式 + 后来者扩展手册（加工具/加设置项/加长任务/加引擎调试通道） | 已实施 |

### lab/ · 实验室孵化功能

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/lab/SANDBOX-PROOT-DESIGN.md](lab/SANDBOX-PROOT-DESIGN.md) | 实验室·Linux 沙盒（PRoot）：市场 proot 插件四件套 + rootfs 安装器/自研 tar 解压器/快速命令/服务注册（Android 专用，小米真机全链验收过） | 已实施 |
| [docs/lab/SHELL-TO-T4-DESIGN.md](lab/SHELL-TO-T4-DESIGN.md) | 实验室·壳转 T4 服务：网关 `/t4.json` 动态生成配置 + `/t4/<key>` 协议翻译端点（六接口 → T4Client 引擎矩阵）+ play 代理地址回写重写，其他壳子一址订阅本机全部源 | 已实施（小米真机端到端验证） |
| [docs/lab/shell-t4-prototype.html](lab/shell-t4-prototype.html) | 壳转 T4 交互原型（html，实验室入口/配置页/t4.json 预览三视图 + 源勾选联动，配套 SHELL-TO-T4-DESIGN.md） | 设计稿 |
| [docs/lab/LAB-SNIFF-MODE.md](lab/LAB-SNIFF-MODE.md) | 实验室·嗅探测试双模式：后台（屏外自动，默认）/ 前台（可交互 WebView，手动点播放触发资源后取回直链——应对播放器加密站） | 已实施 |

### archive/ · 被取代 / 降级为背景资料

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/archive/AGENT_INTEGRATION.md](archive/AGENT_INTEGRATION.md) | 早期「极简自主 Coding Agent」实施文档（被 AGENT-DESIGN 取代） | 背景资料 |
| [docs/archive/DRPY3-PLUGIN-DESIGN.md](archive/DRPY3-PLUGIN-DESIGN.md) | drpy3 规则集成设计（fjs 引擎时代；被 DR3-QJS-ULTRA-MIGRATION 取代，2026-09-27 退役） | 背景资料 |
| [REFACTOR-REPORT.md](archive/REFACTOR-REPORT.md) | 一次性无人值守安全重构报告（历史快照） | 背景资料 |
| [NIGHTLY-REPORT.md](archive/NIGHTLY-REPORT.md) | 夜间批次实施历史验收报告 | 背景资料 |
| [docs/archive/PLUGIN-BUNDLE-DESIGN.md](archive/PLUGIN-BUNDLE-DESIGN.md) | 插件整合包（安装器壳）设计（Stage 5e 随插件中心删除） | 背景资料 |
| [docs/archive/PLUGIN-CENTER-DESIGN.md](archive/PLUGIN-CENTER-DESIGN.md) | 插件中心：zip/apk 导入 files 免安装 + 一键转换（Stage 5e 删除） | 背景资料 |
| [docs/archive/PLUGIN-CENTER-UI-REDESIGN.md](archive/PLUGIN-CENTER-UI-REDESIGN.md) | 插件中心 UI 重构（AppBar 紧凑化 + 摘要条对齐与主题色适配）（Stage 5e 删除） | 背景资料 |
| [docs/archive/plugin-center-redesign-prototype.html](archive/plugin-center-redesign-prototype.html) | 插件中心 UI 重构原型（html）（Stage 5e 删除） | 背景资料 |
| [docs/archive/plugin-center-unify-prototype.html](archive/plugin-center-unify-prototype.html) | 插件中心统一 UI 原型（html）（Stage 5e 删除） | 背景资料 |
| [docs/archive/PLUGIN-MARKET-DESIGN.md](archive/PLUGIN-MARKET-DESIGN.md) | 插件市场：市场索引 JSON 在线安装插件 + 多市场归并择优（Stage 5e 删除） | 背景资料 |
| [docs/archive/PLUGIN-MARKET-UI-REDESIGN.md](archive/PLUGIN-MARKET-UI-REDESIGN.md) | 市场弹层 UI 重构（Stage 5e 删除） | 背景资料 |
| [docs/archive/market-prototype.html](archive/market-prototype.html) | 插件市场原型（html）（Stage 5e 删除） | 背景资料 |
| [docs/archive/market-ui-redesign-prototype.html](archive/market-ui-redesign-prototype.html) | 市场弹层 UI 重构原型（html）（Stage 5e 删除） | 背景资料 |
| [docs/archive/MARKET-ABI-ADAPT-DESIGN.md](archive/MARKET-ABI-ADAPT-DESIGN.md) | 市场架构（ABI）适配：abis 字段 + 宿主进程 ABI 判定（Stage 5e 删除） | 背景资料 |
| [docs/archive/MARKET-PLATFORM-ADAPT-DESIGN.md](archive/MARKET-PLATFORM-ADAPT-DESIGN.md) | 市场多架构适配 + 仓库规范化（Stage 5e 删除） | 背景资料 |

### music/ · 音乐播放器及其形态演进

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/music/MUSIC-BALL-FUSION-DESIGN.md](music/MUSIC-BALL-FUSION-DESIGN.md) | 音乐挂件融合（悬浮球 × 迷你条 × 灵动岛） | 已实施 |
| [docs/music/MUSIC-BALL-FUSION-PROTOTYPE.html](music/MUSIC-BALL-FUSION-PROTOTYPE.html) | 挂件融合原型（html） | 设计稿 |
| [docs/music/MUSIC-PLAYER-DESIGN.md](music/MUSIC-PLAYER-DESIGN.md) | 音乐播放器（悬浮球 / 通知栏 / 锁屏 / 我的音乐） | 已实施 |
| [docs/music/MUSIC-PLAYER-PROTOTYPE.html](music/MUSIC-PLAYER-PROTOTYPE.html) | 音乐播放器六屏原型（html） | 设计稿 |
| [docs/music/MY-MUSIC-UPGRADE-DESIGN.md](music/MY-MUSIC-UPGRADE-DESIGN.md) | 我的音乐升级（背景适配 / 本地音乐 / 直链下载 / 音乐雷达） | 已实施 |
| [docs/music/MY-MUSIC-UPGRADE-PROTOTYPE.html](music/MY-MUSIC-UPGRADE-PROTOTYPE.html) | 我的音乐升级五屏原型（html） | 设计稿 |

### reader/ · 小说 / 漫画阅读与书架

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/reader/BOOKSHELF-DESIGN.md](reader/BOOKSHELF-DESIGN.md) | 书架迭代三：本地 TXT 导入 / 导出 TXT / 统一书柜 / 搜索筛选统计 | 已实施（模拟器验收；真机复验待补） |
| [docs/reader/READER-DESIGN.md](reader/READER-DESIGN.md) | novel:// 与 pics:// 阅读协议：小说 / 漫画阅读器 + 书架 Tab + 离线下载 | 已实施 |
| [docs/reader/READER-UPGRADE-DESIGN.md](reader/READER-UPGRADE-DESIGN.md) | 小说阅读器专业级升级（对照竞品）：四 tab 设置面板 / 13 主题 / 翻页模式与分页排版器 / 页脚信息 / 亮度 / 自动滚动 | 部分实施（P1a/P1b/P2 已落地；TV 焦点与字号长按连发待验） |
| [docs/reader/READER-UPGRADE-PROTOTYPE.html](reader/READER-UPGRADE-PROTOTYPE.html) | 升级三屏交互原型（html）：阅读态+面板主交互 / 翻页模式 / TV 横屏，全控件真实可交互 | 设计稿 |

### ui/ · 页面 / 交互 / 视觉设计 + App 级体验

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/ui/HOME-BROWSER-DESIGN.md](ui/HOME-BROWSER-DESIGN.md) | **首页浏览器模式设计**（对标 Via 的纯浏览能力，产品的中立门面）：地址栏三态（idle/editing/loading）+ URL/关键词判定 + 前进/停止 + **多标签与 window.open 新开窗口**（`supportMultipleWindows` + `onCreateWindow` + windowId 透传，漏传=白屏）+ 会话恢复 + 后台标签媒体暂停 + 书签/历史/下载（DownloadManager）+ 页内查找 + 长按链接菜单 + 电脑版 UA + 返回键四层分流；**不注入 ds 桥/不挂 booster/不复用 WebWindowActivity/**；含 adb+MCP 双通道动作 | 部分实施（T0–T9 代码完成；真机 18 项待验） |
| [docs/ui/prototype/28-home-browser.html](ui/prototype/28-home-browser.html) | 原型 28：首页浏览器十屏（起始页 / 浏览中 idle / 加载中 / 标签面板 / 主菜单 / 书签 / 历史 / 页内查找 / 长按链接菜单 / 错误态，日夜可切） | 设计稿 |
| [docs/ui/UI-MATURITY-REFACTOR-PLAN.md](ui/UI-MATURITY-REFACTOR-PLAN.md) | **UI 机制成熟度重构方案**（对标 Immich 90 分，Pro 2.x 质量工程，不改功能不改视觉）：现状六层评估（弹层骨架 90 / 组件复用 80 / 焦点双形态 95 / 分离 85 / token 45 / 行级 DSL 30）+ 对标系实测（RustDesk/Immich/AppFlowy/Spotube）+ 四任务（**T1** SettingGroup+SettingTile 行级 DSL · T2 AppText/AppSpacing 字号间距 token · T3 列表三态收口 · T4 site_manage 拆分）+ 四批次与 90 分六条达标判定 + 否决项在案（JSON/amis UI、链式 DSL、独立包、「压到 2 万行」）；与 DEGPL-B3 边界=不碰播放器 chrome，两线并行 | 待实施 |
| [docs/ui/BINGE-WATCH-DESIGN.md](ui/BINGE-WATCH-DESIGN.md) | 刷剧模式（对标红果短剧）：竖屏沉浸播放皮肤——同一内核/源/解析/弹幕能力，只换 chrome（顶栏集数+倍速 / 右侧真实动作列 / 底部片名·进度·选集胶囊 / 中区上滑切集）；三入口（详情页胶囊/播放器面板/自动化）统一总开关，退出即回详情且播放不断；三内核零改动、标准控制层不挂载（单一活层）；控制栏常显+显式收起、面板半屏可拖、横屏剧竖屏锁死+全屏观看分流、系统状态栏常显 | 已实施（小米 K60 Ultra 真机验收过） |
| [docs/ui/prototype/27-binge-watch.html](ui/prototype/27-binge-watch.html) | 原型 27：刷剧模式七屏（详情入口 / chrome 显示 / chrome 隐藏+暂停 / 选集面板刷剧形态 / 播放器面板入口 / 设置开关+剧终卡 P1 / 横屏视频形态，日夜可切） | 设计稿 |
| [docs/ui/CATEGORY-SWIPE-DESIGN.md](ui/CATEGORY-SWIPE-DESIGN.md) | 首页/点播页分类左右滑手势：内容区（拇指区）横滑切分类，左滑下一个/右滑上一个、到头不循环；竖向滚动与内层横滑行不受影响；含 chips 定位键 `identical` 坑根修 | 已实施（真机验收过） |
| [docs/ui/VOD-FILTER-MODE2-DESIGN.md](ui/VOD-FILTER-MODE2-DESIGN.md) | 点播/首页筛选 · 方案 2「常驻筛选行」：每个筛选条件各占一行常驻分类下方（内容多的行横滚 + ⌄ 展开该组单组面板；内容少的整组平铺无 ⌄）；设置-外观切换（默认方案 1 弹层）；仅竖屏/窄窗生效，宽屏/TV/横屏恒左栏 | 已实施（小米真机验收过） |
| [docs/ui/VOD-FILTER-MODE2-PROTOTYPE.html](ui/VOD-FILTER-MODE2-PROTOTYPE.html) | 原型：常驻筛选行六屏（点播多组源·每组一行 / ⌄ 单组面板双向同步 / 首页单组源 / 方案 1 对照 / 设置入口 / 整块折叠态，日夜可切） | 设计稿 |
| [docs/ui/WEB-BROWSER-BAR-DESIGN.md](ui/WEB-BROWSER-BAR-DESIGN.md) | Web 源浏览器式头部改造：导航组（后退/前进/刷新/回源）+ 紧凑地址钮三态 + ⧉ 工具箱 + 链接钮嗅探测试（透传用户嗅探超时 + 超时即停） | 已实施 |
| [docs/ui/WEB-BROWSER-BAR-PROTOTYPE.html](ui/WEB-BROWSER-BAR-PROTOTYPE.html) | 原型：Web 源浏览器式头部（导航组/地址钮三态/工具箱菜单/嗅探测试结果态，日夜可切；配套 WEB-BROWSER-BAR-DESIGN.md） | 设计稿 |
| [docs/ui/CUSTOM-NAV-TAB-DESIGN.md](ui/CUSTOM-NAV-TAB-DESIGN.md) | 自定义底部导航标签页：用户自建特化 tab（名称/图标/源过滤条件自定义不穷举）= 点播页镜像 + 换源/收藏/历史按源范围收敛 + tab 级源作用域互不污染 | 已实施（真机验收待做） |
| [docs/ui/prototype/26-cast.html](ui/prototype/26-cast.html) | 原型 26：DLNA 投屏四屏（播放器顶栏投屏入口 / 设备列表态 / 远程控制面板态 / 空态引导，日夜可切；配套 player/DLNA-CAST-DESIGN.md） | 设计稿 |
| [docs/ui/prototype/25-source-check.html](ui/prototype/25-source-check.html) | 原型 25：批量源检测与回收站七屏（源管理入口 / 配置态 / 检测中 / 失效筛选+多选批量 / 逐源明细 / 回收站 / TV 横屏，日夜可切） | 设计稿 |
| [docs/ui/prototype/24-custom-nav-tab.html](ui/prototype/24-custom-nav-tab.html) | 原型 24：自定义标签页七屏（外观入口 / 管理页 / 编辑弹层 / tab 生效态 / 换源过滤态 / 收藏过滤态 / 横屏 Rail） | 设计稿 |
| [docs/ui/LOADING-ANIM-CUSTOM-DESIGN.md](ui/LOADING-ANIM-CUSTOM-DESIGN.md) | 首页/点播加载动画自定义：外观选择行 4 卡（关闭→骨架屏/内置 dance/内置 hudie/自定义多素材管理）+ LoadingAnim.resolve() 分叉点唯一化 + SAF 导入校验 | 已实施（真机验收待做；小米导入链已实锤修复 324c484） |
| [docs/ui/FOLDER-UI-REDESIGN.md](ui/FOLDER-UI-REDESIGN.md) | 文件浏览器式源（vod_tag=folder）界面重设计：路径层/工具层/内容层三层结构 + 列表默认网格为辅 + 类型色彩系统 + TV 焦点与菜单键（行为基座 t4/FOLDER-DESIGN.md） | 已实施（用户长周期自测观察中） |
| [docs/ui/prototype/23-folder-browser.html](ui/prototype/23-folder-browser.html) | 原型 23：文件浏览器式源自适应交互稿（日/夜 · 列表/网格 · 面包屑跳级 · 排序菜单 · TV 横屏焦点态） | 设计稿 |
| [docs/ui/AGENT-TAB-DESIGN.md](ui/AGENT-TAB-DESIGN.md) | AI 助手底栏 Tab 化：nav.agent 插入（我的前）+ 外观底部导航开关（默认开）+ AgentPane 懒建单实例 + 路由退役 + 窄屏溢出预案 | 已实施（真机验收过） |
| [docs/ui/prototype/22-agent-tab.html](ui/prototype/22-agent-tab.html) | 原型 22：AI 底栏 tab 三屏（对话遥控 7 项态 / 360dp 挤压态 / 外观开关分组） | 设计稿 |
| [docs/ui/CHANGELOG-VIEWER-DESIGN.md](ui/CHANGELOG-VIEWER-DESIGN.md) | 更新日志入壳：「我的」入口 + 版本倒序阅读页（docs/changelog 直挂资产零拷贝） | 已实施 |
| [docs/ui/CHILD-LOCK-DESIGN.md](ui/CHILD-LOCK-DESIGN.md) | 童锁（启动验证）：七段 LED 拼数字 + 设置页安全卡片 | 已实施（模拟器全链验收；TV/盒子真机动线三轮修复实锤） |
| [docs/ui/DISCLAIMER-DESIGN.md](ui/DISCLAIMER-DESIGN.md) | 免责声明：「我的」入口 + 阅读页 + 已读记忆（条款版本化） | 已实施 |
| [docs/ui/PROFILE-THEME-DESIGN.md](ui/PROFILE-THEME-DESIGN.md) | 「我的」页主题快捷设置：主题模式 + 主题色内联卡（单一事实源直读直写外观页键） | 已实施 |
| [docs/ui/VOICE-REMOTE-DESIGN.md](ui/VOICE-REMOTE-DESIGN.md) | 智能语音遥控器：UiActions 工具表化 + L0 规则/L1 本地小模型/L2 云端三层漏斗 + 会话状态机 + plugin_llm，TV 优先全离线 | 设计稿 |
| [docs/ui/HISTORY-FAV-LAYOUT-DESIGN.md](ui/HISTORY-FAV-LAYOUT-DESIGN.md) | 历史 / 收藏页布局切换 | 已实施 |
| [docs/ui/TV-FOCUS-NAV-DESIGN.md](ui/TV-FOCUS-NAV-DESIGN.md) | TV / 盒子形态：一体包定案 + 竖屏/横屏双界面模式（自动识别 + 设置可调）+ 焦点导航与遥控设计（形态判定/方向布局联动/焦点体系/逐页改造/键位表/验收/分阶段） | 已实施（P0–P4 + 当贝 MAX1 真机验收；随 v0.7.0 发版） |
| [docs/ui/TV-FOCUS-FIX-DESIGN.md](ui/TV-FOCUS-FIX-DESIGN.md) | TV 焦点六问题集中整改（盒子真机实锤）：主题层按钮焦点强化/DsFocusable focusFill/弹窗 autofocus/TvSlider 上下放行/输入框 TV 键盘下沉/播放器小窗接焦 + 童锁动线，含归因证据与批次 | 已实施 |
| [docs/ui/TV-DETAIL-TWO-COLUMN-DESIGN.md](ui/TV-DETAIL-TWO-COLUMN-DESIGN.md) | TV 详情页两列布局：横屏左列=播放器+海报/文字/主按钮、右列=线路+选集独占全高（选集纵向空间翻倍） | 已实施（c85f4c6，tv34 验收） |
| [docs/ui/prototype/21-tv-detail-two-column.html](ui/prototype/21-tv-detail-two-column.html) | 原型：TV 详情两列（视频形态/阅读形态 + 焦点流，960×540dp；取代原型 19 · 03 横屏详情形态） | 设计稿 |
| [docs/ui/TV-KEYBOARD-PUSH-DESIGN.md](ui/TV-KEYBOARD-PUSH-DESIGN.md) | TV 键盘与手机推送输入：FongMi 范式移植——搜索页左置 7 列自绘键盘 + 右历史/热词词区 + 网关 /action 推送协议 + 手机 Web 面板（推词搜索/推链接电视/设定预填） | 部分实施（词区显式导航与待议协议项待后续） |
| [docs/ui/COMPETITIVE-GAP-ANALYSIS.md](ui/COMPETITIVE-GAP-ANALYSIS.md) | 竞品对照（vs FongMi/TV）：代码量、结构、能力差距与三块该补的短板 | 背景资料 |
| [docs/ui/UI-POLISH-PROTOTYPE-AUDIT.md](ui/UI-POLISH-PROTOTYPE-AUDIT.md) | 原型 × 代码逐页核对表：功能回退排查（缺/走样/多出判定）与逐页修复记录 | 已实施（十页全部对齐；余「待实施项」逐条列明） |
| [docs/ui/UI-POLISH-PROTOTYPE.md](ui/UI-POLISH-PROTOTYPE.md) | 全站 UI 美化原型总说明：令牌基线 / 四条骨架变动 / 十九屏清单 / 易用性红线 / 布局完整性 / 落地顺序（十九屏已定稿） | 已实施 |
| [docs/ui/prototype/tokens.css](ui/prototype/tokens.css) | 原型共享样式·唯一视觉来源（日/夜令牌 + 间距档位 + 动效常量 + 圆角分级） | 设计稿 |
| [docs/ui/prototype/proto.js](ui/prototype/proto.js) | 原型公共脚本：52 图标集 + 主题切换 + 声明式交互（tab/弹层/开关） | 设计稿 |
| [docs/ui/prototype/site-picker.js](ui/prototype/site-picker.js) | 原型共享组件：换源弹层（搜索/tag 筛选/刷新/统计/四布局，四入口共用） | 设计稿 |
| [docs/ui/prototype/13-site-picker.html](ui/prototype/13-site-picker.html) | 原型：换源弹层四布局 + 筛选态 + 空态（易用性返工页） | 设计稿 |
| [docs/ui/prototype/layouts.js](ui/prototype/layouts.js) | 原型共享组件：卡片布局七档真渲染 + 布局面板（列数按 vodGridColumns 实算） | 设计稿 |
| [docs/ui/prototype/14-layouts.html](ui/prototype/14-layouts.html) | 原型：卡片布局七档画廊 + 各页布局键与规格对照表 | 设计稿 |
| [docs/ui/prototype/15-music-library.html](ui/prototype/15-music-library.html) | 原型：我的音乐（收藏列表 / 失效置灰 / 播放全部 · 随机 / 长按移出） | 设计稿 |
| [docs/ui/prototype/16-downloads.html](ui/prototype/16-downloads.html) | 原型：下载管理（任务卡 / 暂停继续 / 重试失败章 / 逐章状态 / 导出 TXT） | 设计稿 |
| [docs/ui/prototype/17-log.html](ui/prototype/17-log.html) | 原型：悬浮日志窗（悬浮球角标 / 窗口四档 / 级别过滤 / tag·行·导出三弹层 / 精简模式） | 设计稿 |
| [docs/ui/prototype/18-py-sources.html](ui/prototype/18-py-sources.html) | 原型：Py 源管理（在线源缓存 / 本地源两 tab / 批量操作 / 性能设置） | 设计稿 |
| [docs/ui/prototype/19-tv-landscape.html](ui/prototype/19-tv-landscape.html) | 原型：横屏模式 / TV 布局（960×540dp 逻辑视口六屏：首页·点播·详情·播放器·搜索·设置 + D-pad 焦点态与遥控键位；05 搜索屏已被原型 20 取代） | 设计稿 |
| [docs/ui/prototype/20-tv-keyboard-push.html](ui/prototype/20-tv-keyboard-push.html) | 原型：TV 键盘与手机推送（搜索键盘态/结果态 + 推送引导页 + 手机 Web 面板，960×540dp 四屏 + 焦点态） | 设计稿 |
| [docs/ui/prototype/00-index.html](ui/prototype/00-index.html) | 原型总览：设计令牌色卡 + 四条骨架变动 + 页面导航（日/夜可切） | 设计稿 |
| [docs/ui/prototype/01-shell-home.html](ui/prototype/01-shell-home.html) | 原型：壳与首页（轮播/分类 chips/热播横滑/换源入口） | 设计稿 |
| [docs/ui/prototype/02-vod.html](ui/prototype/02-vod.html) | 原型：点播（移动 + 桌面双档，含筛选侧栏） | 设计稿 |
| [docs/ui/prototype/03-detail.html](ui/prototype/03-detail.html) | 原型：详情 + 全屏播放器控制栏（含选集半屏弹层） | 设计稿 |
| [docs/ui/prototype/04-live.html](ui/prototype/04-live.html) | 原型：电视三列（移动 104/flex/68，桌面 160/240/自适应） | 设计稿 |
| [docs/ui/prototype/05-search.html](ui/prototype/05-search.html) | 原型：搜索 / 收藏 / 历史（结果·热搜·历史三 tab + 观看进度） | 设计稿 |
| [docs/ui/prototype/06-profile.html](ui/prototype/06-profile.html) | 原型：我的（品牌卡 + 快捷宫格 + 色带实时换肤） | 设计稿 |
| [docs/ui/prototype/07-settings.html](ui/prototype/07-settings.html) | 原型：设置外观（背景参数滑条）/ 源管理（手动源分离与排序） | 设计稿 |
| [docs/ui/prototype/08-music.html](ui/prototype/08-music.html) | 原型：音乐播放页 + 悬浮球/迷你条/灵动岛三形态 | 设计稿 |
| [docs/ui/prototype/09-reader.html](ui/prototype/09-reader.html) | 原型：阅读器（纸面五主题）/ 漫画 / 书架（双维筛选 + 长按菜单） | 设计稿 |
| [docs/ui/prototype/10-plugins.html](ui/prototype/10-plugins.html) | 原型：插件中心三 tab（插件 / 服务 / 市场） | 设计稿 |
| [docs/ui/prototype/11-motion.html](ui/prototype/11-motion.html) | 原型：动效常量 / 间距档位 / 圆角分级 / 字阶 / 图标集 / 按压反馈 | 设计稿 |
| [docs/ui/prototype/12-desktop.html](ui/prototype/12-desktop.html) | 原型：断点三档与桌面布局（线框对照 + 吸收/否决决议表） | 设计稿 |
| [docs/ui/HOME-SITE-ENTRY-DESIGN.md](ui/HOME-SITE-ENTRY-DESIGN.md) | 首页换源入口恒驻（分类行 trailing，原型 home-site-entry-prototype.html） | 已实施 |
| [docs/ui/home-site-entry-prototype.html](ui/home-site-entry-prototype.html) | 首页换源入口原型（html） | 已实施 |
| [docs/ui/IMPORT-AUTO-ROUTE-DESIGN.md](ui/IMPORT-AUTO-ROUTE-DESIGN.md) | 外部导入自动路由（dr3 等；spider/drpy3→dr3 更名） | 已实施 |
| [docs/ui/IMPORT-BACK-NAV-DESIGN.md](ui/IMPORT-BACK-NAV-DESIGN.md) | 外部导入的返回导航与任务栈隔离 | 已实施 |
| [docs/ui/INPUT-CLEARABLE-DESIGN.md](ui/INPUT-CLEARABLE-DESIGN.md) | 输入框统一 Clearable（清除按钮） | 已实施 |
| [docs/ui/PROFILE-DESIGN.md](ui/PROFILE-DESIGN.md) | 「我的」页面重设计 | 已实施 |
| [docs/ui/PROFILE-PROTOTYPE.html](ui/PROFILE-PROTOTYPE.html) | 「我的」页原型（html） | 设计稿 |
| [docs/ui/SITE-MANUAL-SPLIT-DESIGN.md](ui/SITE-MANUAL-SPLIT-DESIGN.md) | 源管理手动源分离：条目常驻+编辑补齐+搜索+接口源列表惰性构建 | 已实施 |
| [docs/ui/SITE-PICKER-UPGRADE-DESIGN.md](ui/SITE-PICKER-UPGRADE-DESIGN.md) | 换源弹层升级：布局盒子面板化 + 刷新源列表 + 源数量统计 | 已实施 |
| [docs/ui/UI-COMPACT-REDESIGN.md](ui/UI-COMPACT-REDESIGN.md) | UI 紧凑化整改计划（Phase 4 · Density） | 已实施 |
| [docs/ui/UI-DESIGN.md](ui/UI-DESIGN.md) | 成品（peekpro）逐屏拆解 / 交互需求来源 | 设计稿 |
| [docs/ui/UI-REDESIGN-PHASE2.md](ui/UI-REDESIGN-PHASE2.md) | 阶段 2–5 组件 / 页面级实施规格 | 已实施（详情页 Tab 化被单页版覆盖） |
| [docs/ui/UI-REDESIGN-PHASE3.md](ui/UI-REDESIGN-PHASE3.md) | 日场/夜场令牌双轨 + 背景系统 2.0 + 外观四分组 + 纯黑主题入口 | 部分实施（手动验收待做） |
| [docs/ui/UI-REDESIGN.md](ui/UI-REDESIGN.md) | 「放映手册」设计语言总纲（现行基准） | 已实施 |
| [docs/ui/VOD-PAGING-DESIGN.md](ui/VOD-PAGING-DESIGN.md) | 翻页健壮性（重复页判到底 / 失败可重试 / footer 三态）+ 分类选择面板 | 已实施 |
| [docs/ui/VOD-PERF-OPT-DESIGN.md](ui/VOD-PERF-OPT-DESIGN.md) | VOD 列表图片管线性能优化 | 部分实施（P2-1 待真机 A/B 决定） |
| [docs/ui/VOD-PUSH-ENTRY-DESIGN.md](ui/VOD-PUSH-ENTRY-DESIGN.md) | 点播页主动推送入口 | 已实施 |
| [docs/ui/VOD-REFRESH-DESIGN.md](ui/VOD-REFRESH-DESIGN.md) | 点播页分类切换局部刷新（loading 收窄到网格 sliver） | 已实施 |
| [docs/ui/changelog-prototype.html](ui/changelog-prototype.html) | 更新日志入壳原型（html） | 设计稿 |
| [docs/ui/child-lock-prototype-flutter.html](ui/child-lock-prototype-flutter.html) | 童锁 Flutter 原型（html） | 设计稿 |
| [docs/ui/child-lock-prototype.html](ui/child-lock-prototype.html) | 童锁原型（html） | 设计稿 |
| [docs/ui/disclaimer-prototype.html](ui/disclaimer-prototype.html) | 免责声明原型（html） | 设计稿 |
| [docs/ui/profile-theme-prototype.html](ui/profile-theme-prototype.html) | 「我的」主题快捷设置原型（html，可交互换肤） | 设计稿 |
| [docs/ui/import-route-prototype.html](ui/import-route-prototype.html) | 导入路由原型（html） | 设计稿 |
| [docs/ui/site-manual-split-prototype.html](ui/site-manual-split-prototype.html) | 源管理手动源分离原型（html，可交互编辑/删除/切源） | 设计稿 |
| [docs/ui/site-picker-prototype.html](ui/site-picker-prototype.html) | 换源弹层升级原型（html） | 设计稿 |

### infra/ · 横切基建与专项审计

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/infra/AGILE-FOUNDATION-PLAN.md](infra/AGILE-FOUNDATION-PLAN.md) | 敏捷地基工程：四指标增量整改（重复层/弹层复发/三件套收敛）+ 测试与调试提速（live 标签排除/受影响测试选择器 verify/测试基建收敛）+ G 系防复发闸门 | 部分实施（B0-B4 已落地、B5 跳过，真机验收待做） |
| [docs/infra/APK-SIZE-20MB.md](infra/APK-SIZE-20MB.md) | APK 极致精简调研（20MB 档） | 已实施（§6 附加项全部有结论） |
| [docs/infra/BACKUP-RESTORE-DESIGN.md](infra/BACKUP-RESTORE-DESIGN.md) | 数据加固 + 备份与恢复：丢失根因四模式与风险清单（R1-R10）→ 加固 G1-G8（删库保底降级/六箱 JSON 防损/剪枝防误伤/平台层声明）+ 用户级全量备份（自动快照/手动导出/恢复预览与冲突策略/插件引导重装） | 部分实施（B1-B5 代码全量落地，真机验收八条待做） |
| [docs/infra/backup-restore-prototype.html](infra/backup-restore-prototype.html) | 备份与恢复四屏原型（html）：数据管理入口 / 备份中心 / 恢复预览与执行（可交互）/ 结果报告，配套 BACKUP-RESTORE-DESIGN.md | 部分实施（备份中心/恢复预览/结果页已落地，真机验收待做） |
| [docs/infra/FILE-PROXY-DESIGN.md](infra/FILE-PROXY-DESIGN.md) | 本地 file:// 接口配置适配：网关 /file 文件代理 + 相对路径归一（入库 file://、消费时现拼） | 部分实施（真机验收待做） |
| [docs/infra/GATEWAY-HOME-DESIGN.md](infra/GATEWAY-HOME-DESIGN.md) | 9978 网关首页（Web 控制台）：品牌条/状态卡/正在播放/快速入口（aichat+MCP 配置）/源代理 API，服务端渲染单文件零依赖 | 已实施（360dp 窄屏目测与 Claude 实连待人工） |
| [docs/infra/gateway-home-prototype.html](infra/gateway-home-prototype.html) | 网关首页原型（自包含响应式 PC/移动，日夜双态） | 设计稿 |
| [docs/infra/LOCAL-PROXY-MCP-DESIGN.md](infra/LOCAL-PROXY-MCP-DESIGN.md) | 本地网关 9978（代理 + mediaProxy）+ MCP 源调试服务 | 已实施 |
| [docs/infra/LOGGER-DESIGN.md](infra/LOGGER-DESIGN.md) | 日志审计机制与悬浮日志窗（LogBus + 审计轨 + 悬浮窗） | 已实施 |
| [docs/infra/PY-QJS-DR3-PROXY-INJECTION-AUDIT.md](infra/PY-QJS-DR3-PROXY-INJECTION-AUDIT.md) | PY / QJS / DR3 三引擎本地代理 getProxyUrl 注入适配审计 | 已实施 |
| [docs/infra/REUSE-AUDIT.md](infra/REUSE-AUDIT.md) | 代码复用性审计报告 | 已实施 |
| [docs/infra/logger-mockup-flutter.html](infra/logger-mockup-flutter.html) | 悬浮日志窗 Flutter 原型（html） | 设计稿 |
| [docs/infra/logger-mockup.html](infra/logger-mockup.html) | 悬浮日志窗原型（html） | 设计稿 |

### reference/ · 外部资料快照（原文不改动）

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/reference/_apidoc.txt](reference/_apidoc.txt) | 外部 API 文档快照（txt） | 背景资料 |
| [docs/reference/deepseek_markdown_20260912_65f101.md](reference/deepseek_markdown_20260912_65f101.md) | 外部资料：Flutter 小说阅读器沉浸式全屏阅读方案 | 背景资料 |
| [docs/reference/quickjs-android-api-docs.html](reference/quickjs-android-api-docs.html) | QuickJS Android 2026 JS API 完整文档（§23 全局速查表）；so 源码仓 `hjdhnx/qjs_ultra` 有同份副本（引擎能力权威清单） | 背景资料 |
| [docs/reference/android-dns-solution.go](reference/android-dns-solution.go) | Android DNS 解析问题解决方案（Go 参考实现：env→resolv.conf→getprop net.dns*→网关→静态 DNS 分层收集 + UDP/TCP 回退 + TTL 缓存）；musl/Go/静态二进制等非 bionic 运行时通用参考，铁律见 CLAUDE.md「Android DNS 铁律」条 | 背景资料 |

### changelog/ · 版本档案（一版一档）

| 路径 | 一句话说明 | 状态 |
|---|---|---|
| [docs/changelog/README.md](changelog/README.md) | changelog 索引：版本一览（倒序）+ 维护规则 | 版本档案 |
| [docs/changelog/v0.1-0.2-summary.md](changelog/v0.1-0.2-summary.md) | 早期 0.1.0–0.2.9 二十版汇总（含版本连续性说明） | 版本档案 |
| [docs/changelog/v0.3.0.md](changelog/v0.3.0.md) | v0.3.0 版本档案 | 版本档案 |
| [docs/changelog/v0.3.1.md](changelog/v0.3.1.md) | v0.3.1 版本档案 | 版本档案 |
| [docs/changelog/v0.3.2.md](changelog/v0.3.2.md) | v0.3.2 版本档案 | 版本档案 |
| [docs/changelog/v0.3.3.md](changelog/v0.3.3.md) | v0.3.3 版本档案 | 版本档案 |
| [docs/changelog/v0.3.4.md](changelog/v0.3.4.md) | v0.3.4 版本档案 | 版本档案 |
| [docs/changelog/v0.3.5.md](changelog/v0.3.5.md) | v0.3.5 版本档案 | 版本档案 |
| [docs/changelog/v0.3.6.md](changelog/v0.3.6.md) | v0.3.6 版本档案 | 版本档案 |
| [docs/changelog/v0.3.7.md](changelog/v0.3.7.md) | v0.3.7 版本档案 | 版本档案 |
| [docs/changelog/v0.3.8.md](changelog/v0.3.8.md) | v0.3.8 版本档案 | 版本档案 |
| [docs/changelog/v0.3.9.md](changelog/v0.3.9.md) | v0.3.9 版本档案 | 版本档案 |
| [docs/changelog/v0.3.10.md](changelog/v0.3.10.md) | v0.3.10 版本档案 | 版本档案 |
| [docs/changelog/v0.4.0.md](changelog/v0.4.0.md) | v0.4.0 版本档案 | 版本档案 |
| [docs/changelog/v0.4.2.md](changelog/v0.4.2.md) | v0.4.2 版本档案 | 版本档案 |
| [docs/changelog/v0.4.3.md](changelog/v0.4.3.md) | v0.4.3 版本档案 | 版本档案 |
| [docs/changelog/v0.4.5.md](changelog/v0.4.5.md) | v0.4.5 版本档案 | 版本档案 |
| [docs/changelog/v1.0.2.md](changelog/v1.0.2.md) | v1.0.2 版本档案（流程维护版：无用户可感知变化，发版链路自动化上线，产物与手工出包同参） | 版本档案 |
| [docs/changelog/v1.0.1.md](changelog/v1.0.1.md) | v1.0.1 版本档案（DsPlayer Open 首版：相比 1.0.0 的新增/变化 + 去授权化 + 覆盖升级） | 版本档案 |
| [docs/changelog/v1.0.0.md](changelog/v1.0.0.md) | v1.0.0 版本档案（MCP 能力面 25→79 工具：源筛选读取/分类 ext/详情选集 URL/完整解析/跨源搜索/全域读写工具/通用作业表/annotations·instructions + Web 源按源默认全屏 + 小屏弹窗折行与统一宽度 + 运行日志自动滚动） | 版本档案 |
| [docs/changelog/v0.9.14.md](changelog/v0.9.14.md) | v0.9.14 版本档案（刷剧模式全链 对标红果：三入口+总开关/竖屏沉浸 chrome/控制栏常显+显式收起/切集无感/选集面板半屏可拖+双 tab/横屏剧竖屏锁死+全屏观看分流/系统状态栏常显 + 分类左右滑手势 + 长按倍速提示全局去重） | 版本档案 |
| [docs/changelog/v0.9.13.md](changelog/v0.9.13.md) | v0.9.13 版本档案（播放器稳定性三笔 画面比例跨内核/长按3倍速卡住/极速播放双豁免 + 本地源限速全链 三档位统一超时·源检测等全入口生效·切源繁忙根修 + 漫画阅读器快速滚动残废根修 + 实验室嗅探前台双模式 + 风险检测启动根修；同版重发） | 版本档案 |
| [docs/changelog/v0.9.12.md](changelog/v0.9.12.md) | v0.9.12 版本档案（播放器四笔 切内核根修/电视嗅探链/极速播放·旋转·去广规避电视 + 沙盒一键装运行环境与软件源体系 + 市场下架机制 delisted + 底部安全区全仓整改 + UI 杂症五项 + 源质量五笔 + python DNS shim 提速） | 版本档案 |
| [docs/changelog/v0.9.11.md](changelog/v0.9.11.md) | v0.9.11 版本档案（电视 EPG 节目单全链 + 三站审计整改 源删除链/备份还原链/AI·MCP + qjs 稳定性批 + PC 桌面托盘与退出清算 + 源检测风险检测模式 + 筛选方案2/底栏胶囊/横屏预览窗） | 版本档案 |
| [docs/changelog/v0.9.10.md](changelog/v0.9.10.md) | v0.9.10 版本档案（fm 全量兼容 webhtv WebHome 对标 + Web 源多开窗口 v2 + qjs 池多实例并发 + 源导入 AI 风险扫描智能安装 + 实验室 Linux 沙盒补齐 + 壳转 T4 服务 + 插件中心置顶根修 + 电视源包重装叠加根修） | 版本档案 |
| [docs/changelog/v0.9.9.md](changelog/v0.9.9.md) | v0.9.9 版本档案（Python 引擎性能大重构「源忙」根除 + 插件中心统一搜索与置顶 + 自定义标签页源类型维 + 阅读器自动全屏与溢出根修 + 实验室 + Web 源头部重构 + 通知网关地址 + 端口强杀 + flutter_svg 移除） | 版本档案 |
| [docs/changelog/v0.9.8.md](changelog/v0.9.8.md) | v0.9.8 版本档案（嗅探引擎大换血 flutter_inappwebview 全仓统一 + PC 内嵌 WebView 启用 + FongMi/pup-sniffer 优势移植 + iframe 五件套 + Web 源浏览器头部与嗅探测试 + html/批量分享导入 + SVG 封面） | 版本档案 |
| [docs/changelog/v0.9.7.md](changelog/v0.9.7.md) | v0.9.7 版本档案（Web 网页源全链原 T3 + 页面增强器 booster 与提取本页播放 + m3u8 去广告体验四笔 + 手动添加源改版 + 音乐起播误杀根修） | 版本档案 |
| [docs/changelog/v0.9.6.md](changelog/v0.9.6.md) | v0.9.6 版本档案（IDM+ 整剧批量下载 + m3u8 智能去广告 + PC py 源本地执行 python-win worker + qjs-win dll 1.0.6 Windows WebAssembly 根修 + Windows 分发包 7z 化 38.5→25MB） | 版本档案 |
| [docs/changelog/v0.9.5.md](changelog/v0.9.5.md) | v0.9.5 版本档案（PC 端插件时代收官：插件体系 PC 化 P0-P2 + 原生库拆包 fvp(MDK) 缺省/qjs-win/mpv-win 市场 51.3→38.5MB + Exo 内嵌字幕轨 + 市场多架构适配 + Windows 数据安全根治） | 版本档案 |
| [docs/changelog/v0.9.4.md](changelog/v0.9.4.md) | v0.9.4 版本档案（外挂字幕全链 T0-T7 三内核双管线 + 截图三内核统一 + 播放器控制栏批次 + 解析管理 TV 遥控 + PC 插件基建三运行时条目） | 版本档案 |
| [docs/changelog/v0.9.2.md](changelog/v0.9.2.md) | v0.9.2 版本档案（TV 遥控焦点覆盖整改一~九期收官 + 稳定性根修：启动白屏/清空收藏历史两遍生效/电视全屏面板/音乐连播误熔断） | 版本档案 |
| [docs/changelog/v0.9.3.md](changelog/v0.9.3.md) | v0.9.3 版本档案（桌面恒横屏形态统一 + 设置页 TV 遥控三修 + 源检测三层根修 + 返回转场半透明透视根修） | 版本档案 |
| [docs/changelog/v0.9.1.md](changelog/v0.9.1.md) | v0.9.1 版本档案（cat 源精准识别双特征置顶判定 + 同名源覆盖收敛防多版本堆积） | 版本档案 |
| [docs/changelog/v0.9.0.md](changelog/v0.9.0.md) | v0.9.0 版本档案（DLNA 投屏 P0 纯 Dart SSDP+AVTransport + 播放协议兼容大补齐：Exo RTMP/RTSP/预判选核/probe 增强/IJK 白名单/显式嗅探前缀 + 批量源检测与回收站 + 海报墙三态 + catLib 库包 + py 双引擎） | 版本档案 |
| [docs/changelog/v0.8.5.md](changelog/v0.8.5.md) | v0.8.5 版本档案（Python musl 运行时插件全链：依赖管理/爬虫一键装/musllinux wheel 直装 + drpys python 检测根修 PYTHON_PATH 三件套 + 弹层键盘避让 + 换源弹层自动定位 + RouteBackdrop 残影根治） | 版本档案 |
| [docs/changelog/v0.8.4.md](changelog/v0.8.4.md) | v0.8.4 版本档案（备份与恢复体系 B1-B5 + 自定义标签页交互完善：底栏溢出菜单/图标选择器/匹配语义并集/五连实锤修复 + 裸本地路径自适应 + 市场 binary 兜底） | 版本档案 |
| [docs/changelog/v0.8.3.md](changelog/v0.8.3.md) | v0.8.3 版本档案（Workspace 终端 tab + SAF 选路径归位 PathPickerBridge/FongMi 级兼容 + 接口列表红屏根修 + 备份恢复设计稿） | 版本档案 |
| [docs/changelog/v0.8.2.md](changelog/v0.8.2.md) | v0.8.2 版本档案（文件浏览器式源首页适配 + msearch 搜索词条目跳全局搜索，含就地重搜/热搜搜词统一） | 版本档案 |
| [docs/changelog/v0.8.1.md](changelog/v0.8.1.md) | v0.8.1 版本档案（SAF 选路径通道根修：钉 DocumentsUI 防厂商接管 + 假 cancel「选了不回填」根修 + PathPicker 统一封装） | 版本档案 |
| [docs/changelog/v0.8.0.md](changelog/v0.8.0.md) | v0.8.0 版本档案（阅读器专业级升级：四tab面板/13主题/翻页排版器/字体下载 + 源导入 ds 路由三连） | 版本档案 |
| [docs/changelog/v0.7.10.md](changelog/v0.7.10.md) | v0.7.10 版本档案（敏捷地基 B0-B4：测试提速/重复层清理/弹层收敛+闸门/测试基建/注册表化 + 播放器音量三内核统一） | 版本档案 |
| [docs/changelog/v0.7.9.md](changelog/v0.7.9.md) | v0.7.9 版本档案（dr3/qjs 随机爆栈三连根修 + 插件 so 并存仲裁 + 画面比例三内核统一 + 幽灵播放根治） | 版本档案 |
| [docs/changelog/v0.7.8.md](changelog/v0.7.8.md) | v0.7.8 版本档案（dr3 引擎 worker isolate 化 + 编辑器二期 re_editor 高亮 + QJS 插件 1.0.5 + 全量文档对账） | 版本档案 |
| [docs/changelog/v0.7.7.md](changelog/v0.7.7.md) | v0.7.7 版本档案（编程调试 Workspace：js/php/py 四通道运行沙盒 + py 插件 1.1.4 execCode 通道 + 真机验收批次修复） | 版本档案 |
| [docs/changelog/v0.7.6.md](changelog/v0.7.6.md) | v0.7.6 版本档案（封面海报放大查看 + 音量手势起点修复 + MPV 属性写守卫 + 资源管理坏字节名加固） | 版本档案 |
| [docs/changelog/v0.7.5.md](changelog/v0.7.5.md) | v0.7.5 版本档案（dr3 引擎随机损坏根修三部曲 + release 音乐控制栏根修 + 市场源码包 target=dsplayer + QJS 插件 1.0.4） | 版本档案 |
| [docs/changelog/v0.7.4.md](changelog/v0.7.4.md) | v0.7.4 版本档案（我的音乐升级四件套 + 加载动画自定义 + 雷达/下载连环修） | 版本档案 |
| [docs/changelog/v0.7.3.md](changelog/v0.7.3.md) | v0.7.3 版本档案（文件浏览器式源界面 + 漫画阅读器连环修十案 + assets:// 图标协议 + 文本直通预览 + cr 词条键名兼容 + py 引擎并发自愈） | 版本档案 |
| [docs/changelog/v0.7.2.md](changelog/v0.7.2.md) | v0.7.2 版本档案（嗅探超时窗口竞争死锁修复 + AI 源开发工具链 + dr3 能力探针源 + 测活/限流/热更三缺口） | 版本档案 |
| [docs/changelog/v0.7.1.md](changelog/v0.7.1.md) | v0.7.1 版本档案（补丁：Exo 自动连播断链回归修复 + SMB 死重剔除 15.6MB） | 版本档案 |
| [docs/changelog/v0.7.0.md](changelog/v0.7.0.md) | v0.7.0 版本档案（FFmpeg 软解兜底插件 + TV 遥控 FongMi 化与焦点大修 + drpy3 换核 qjs_ultra + py 1.1.0） | 版本档案 |
| [docs/changelog/v0.5.11.md](changelog/v0.5.11.md) | v0.5.11 版本档案（网关 SSE 流崩溃修复：flush bound 窗口根治 AI 对话无返回） | 版本档案 |
| [docs/changelog/v0.6.1.md](changelog/v0.6.1.md) | v0.6.1 版本档案（首页换源空态两根因修复/换源面板自动化 id） | 版本档案 |
| [docs/changelog/v0.6.0.md](changelog/v0.6.0.md) | v0.6.0 版本档案（触摸手势三内核/网关首页与网页遥控器/AI 底栏 tab/mgtv 400 根治） | 版本档案 |
| [docs/changelog/v0.5.10.md](changelog/v0.5.10.md) | v0.5.10 版本档案（TV 横屏三修 + 冰蓝电路图标焕新） | 版本档案 |
| [docs/changelog/v0.5.9.md](changelog/v0.5.9.md) | v0.5.9 版本档案（AI 远程遥控 + Agent UI 1.1.0 + 首页空态自愈 + 评审修复收口） | 版本档案 |
| [docs/changelog/v0.5.8.md](changelog/v0.5.8.md) | v0.5.8 版本档案（音乐系统通知权限兜底：Android 13+ POST_NOTIFICATIONS，荣耀无通知栏排查） | 版本档案 |
| [docs/changelog/v0.5.7.md](changelog/v0.5.7.md) | v0.5.7 版本档案（横屏体验三修：状态栏沉浸/壳顶栏移除/挖孔黑条/童锁横屏布局重排） | 版本档案 |
| [docs/changelog/v0.5.6.md](changelog/v0.5.6.md) | v0.5.6 版本档案（TV 形态深耕：自绘键盘+手机推送输入/侧栏补我的入口+常驻开关联动/页内返回补齐） | 版本档案 |
| [docs/changelog/v0.5.5.md](changelog/v0.5.5.md) | v0.5.5 版本档案（性能后半 + 回归审查五修复：转发 isolate/首页自愈/桌面窗口自适应） | 版本档案 |
| [docs/changelog/v0.5.4.md](changelog/v0.5.4.md) | v0.5.4 版本档案（全仓代码整改四指标 P0-P4 + 性能专项 B0/B1/B2 + py 槽文件直传 + 网关转发 isolate） | 版本档案 |
| [docs/changelog/v0.5.3.md](changelog/v0.5.3.md) | v0.5.3 版本档案（插件体验补全：IJK 卡切换内核 + 桥接插件零壳子接入 + 接入约定与杜绝机制） | 版本档案 |
| [docs/changelog/v0.5.2.md](changelog/v0.5.2.md) | v0.5.2 版本档案（补丁：release 切 IJK ClassCastException——R8 保留桥接契约接口原名） | 版本档案 |
| [docs/changelog/v0.5.1.md](changelog/v0.5.1.md) | v0.5.1 版本档案（补丁：IJK 插件卡片缺失 + 市场判定未安装——descriptor 双映射补登记） | 版本档案 |
| [docs/changelog/v0.5.0.md](changelog/v0.5.0.md) | v0.5.0 版本档案（IJK 第三播放内核 + 三内核切换 + 连播断链根修系列） | 版本档案 |
| [docs/changelog/v0.4.10.md](changelog/v0.4.10.md) | v0.4.10 版本档案（补丁：音乐悬浮球 ParentData 断链回归修复——鸿蒙「一团白雾」） | 版本档案 |
| [docs/changelog/v0.4.9.md](changelog/v0.4.9.md) | v0.4.9 版本档案（弹幕手动搜索 + 全屏弹幕开关修复 + 恢复出厂设置 + 服务源竞态自愈 + 后台播放对 Exo 生效 + 音乐 todo8 三项） | 版本档案 |
| [docs/changelog/v0.4.8.md](changelog/v0.4.8.md) | v0.4.8 版本档案（弹幕接口多配置 + dr2 空数据根治 + Exo 防锁屏 + 全仓审计整改） | 版本档案 |
| [docs/changelog/v0.4.7.md](changelog/v0.4.7.md) | v0.4.7 版本档案（DASH 原生播放 + todo7 批次 + 弹幕匹配补齐 + QJS 源码入仓） | 版本档案 |
| [docs/changelog/v0.4.6.md](changelog/v0.4.6.md) | v0.4.6 版本档案（todo4 全量批次 + 市场应用类条目） | 版本档案 |
| [docs/changelog/v0.4.4.md](changelog/v0.4.4.md) | v0.4.4 版本档案 | 版本档案 |
| [docs/changelog/v0.4.1.md](changelog/v0.4.1.md) | v0.4.1 版本档案 | 版本档案 |

## changelog 索引

版本档案见 [changelog/README.md](changelog/README.md)（倒序版本一览 + 维护规则）。规则一句话：**发版时新建 `v<版本>.md`（六节结构）并在索引表顶部登记一行，依据须给可复核锚点（`chore(release)` 提交 / tag / 产物名），不得编造**。另：发版时在 `changelog/README.md` 的「版本一览」表顶部加一行即完成索引登记。

## 已知历史遗留

下列 `docs/<NAME>`（无扩展名）引用指向的文档**不存在**，判定为历史遗留，本轮保持原状：

| 引用原文 | 位置 | 判断 | 状态 |
|---|---|---|
| `docs/GLOBAL-ACTION-DESIGN` | `lib/pages/action/global_action_sheet.dart:15` | 指向不存在的文档 | 保留 · 待处置 |
| `docs/GLOBAL-ACTION-DESIGN` | `lib/services/global_actions.dart:1` | 指向不存在的文档 | 保留 · 待处置 |
| `docs/DEEP-LINK-SUB` | `docs/ui/IMPORT-BACK-NAV-DESIGN.md:4` | 指向不存在的文档 | 保留 · 待处置 |

另有两处为**误报**（非文档引用），已排除：

| 引用原文 | 位置 | 判断 | 状态 |
|---|---|---|
| `drpy3` 包内路径 | `docs/archive/DRPY3-PLUGIN-DESIGN.md:330` | 非本仓文档引用 | 排除（误报） |
| 目录分层描述 | `docs/plugin/BINARY-PLUGIN-IMPL-PROMPT.md:13` | 非文档引用 | 排除（误报） |

## 维护规则

1. **新文档落位**：按上方「目录速览」收纳标准放进对应主题目录；顶层只放活文档 / 总纲。
2. **状态字段规范（6+1）**：元信息块 `> 状态：…` 的**合法状态 = 6 值枚举**（`已实施` / `部分实施` / `待实施` / `设计稿` / `持续维护` / `背景资料`）**+ changelog 11 篇专用「版本档案」**；`部分实施` 必须括注剩余项；`背景资料` 限 `archive/`（被取代文档）与 `reference/`（外部资料快照）。文档所描述功能落地 / 验收后回填对应状态。
3. **活文档随手维护**：ROADMAP / SOURCE-COMPAT / RELEASE / 本页随开发随手更新，不作为一次性交付。
