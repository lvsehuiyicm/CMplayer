# QJS 引擎进程隔离设计（QJS-PROCESS-ISOLATION-DESIGN）

> 状态：部分实施（A/B/C 已实施并模拟器验收；灰度开关默认关，**2026-10-06 批量源检测引擎段已强制走 IPC**（小米真机 52 引擎源全量零崩验证，检测场景先行）；D/E 待续） ｜ 最后更新：2026-10-06 ｜ 关联代码：lib/services/qjs_plugin/

## 一、背景与目标

### 1.1 崩溃实锤

QJS 引擎（dr2 源执行）当前以 dlopen 方式跑在**本体主进程**内：plugin_qjs APK 只是 so
载体（`libquickjs_bridge.so`，6.7MB，黑盒），app 进程内 worker isolate 经 FFI 创建
QuickJS 引擎执行 dr2/cat 源。JS 层异常已有完整拦截（`__w_*` 包装器 catch、
`_hostCallImpl` 最外层兜底封死、poisonMarker 强杀重建），但 **native 段错误无法拦截**——
部分华为手机（HarmonyOS/EMUI）实锤：dr2 源执行触发 so 内 SIGSEGV/SIGABRT，
Dart `try/catch` 对 native crash 无能为力，信号处理器直接终止整个 app 进程。
用户正在使用中 app 闪退，唯一现场是 worker.log 落盘（荣耀等 ROM logcat 全盲）。

历史旁证：真机多源切换 SIGABRT「Cannot invoke native callback from a different
isolate」、栈 unwind 传播 SIGABRT、疑似跨版本 .bb 反序列化 native 崩——同类 native
崩溃面在现有架构下**必然带崩壳子**，兜底手段只有「少踩」，没有「踩了不死」。

### 1.2 现状执行链（文字版）

```
主进程（UI isolate）
  QjsRunnerPool（lib/services/qjs_plugin/qjs_runner_pool.dart）
  │   maxIdle=1 ｜ callTimeout 60s ｜ 超时忙冷却 5s ｜ 空闲 10min 逐出
  │   切源/eval 前互斥杀全部 isolate（trampoline 全局单注册约束）
  │
  └─ Isolate.spawn(qjsWorkerMain) → worker isolate（每源一个，单实例）
       ├─ QuickjsEngine.createWith → dlopen libquickjs_bridge.so
       │     （plugin_qjs APK nativeLibraryDir，或 files 导入；512MB 栈 / 256MB 内存限额）
       │     └─ 3 个 NativeCallable.isolateLocal trampoline（hostCall/moduleLoad/normalize）
       │        ⚠ setCallbacks 全局静态注册 → 单实例 maxIdle=1 的根因
       ├─ JsHostApi.install()（req/_http/cancelByTag/getProxy/js2Proxy/local，
       │     http.js shim；pako/JSON5 预置全局）
       ├─ JsSpider.initialize()（__w_* 同步包装器 + native module / bundle 拍平双通路）
       └─ DartSyncHttpClient（同步 HTTP，共享内存握手 + 辅助 isolate；file:// 桥接）
  消费点：QjsSpiderClient（六方法）/ local_gateway /proxy 转发 / agent evalScript

  ⚠ 崩溃面：so 段错误发生在 worker isolate 的 OS 线程 → 信号终止整个主进程（app 闪退）
```

### 1.3 目标

1. **native 崩溃不带崩壳子**：引擎执行整体迁入独立进程，so 段错误只死引擎进程。
2. **自动恢复**：引擎进程死亡后自动重启 + 会话重建，dr2 源恢复可用，全程无需用户干预；
   在途调用以明确异常失败（UI 可重试），不悬挂。
3. **零执行层复刻**：tvbox_core/tvbox_native/qjs_worker 的 Dart 执行层（含全部实锤
   workaround：strict eval 词法绑定、512MB 栈基线、module 求值缺陷规避、.bb 版本指纹
   缓存）原样保留，不做 Kotlin 重写。
4. **时延回归受控**：热路径新增 IPC 往返 <3ms/次（对比源执行数百 ms 网络主导可忽略），
   以现状 isolate 链路 P50 为基准验收。

## 二、方案对比

### 方案 A：QJS 引擎迁入 plugin_qjs APK 的独立进程

插件 APK 含 dex + so，Service 承载（参照 PySpiderService 的 bindService + Binder 协议），
引擎在**插件进程**内执行。

**根本困难：插件进程里没有 Dart。** 执行层（QuickjsEngine 值编组/模块加载/hostCall、
JsSpider 的 `__w_*` 包装器与 bundle 拍平改写、JsHostApi 契约、DartSyncHttpClient、
module 缓存）全部是 Dart 代码，插件 APK 无 Dart 运行时。只有两条子路：

- **A1 Kotlin + JNI 复刻执行层**：数千行实锤 Dart 代码与其测试基线（conformance +
  5 源基准 + 54 用例）作废，在 Kotlin 侧重写一遍并在真机重踩全部已知坑（strict eval
  裸赋值、512MB 栈、quickjs-ng module 求值缺陷、.bb 版本指纹……）。JNI 的回调注册
  （RegisterNatives）同样是全局单注册，trampoline 约束在 Kotlin 侧原样复现。开发量
  按月计，回归风险不可控。
- **A2 插件内嵌 Flutter runtime**：libflutter.so + libapp.so 进插件——libapp.so 是宿主
  全量业务编译产物，等于把宿主塞进插件；分发/签名/升级全乱。不可行。

若 A1 中把 HTTP 留在宿主（Kotlin 只驱动引擎、req 反调宿主），drpy2 源一次 home 触发
数十次同步 `req()`，每次都是一次跨进程同步 Binder 往返 + Binder 线程池占死风险
（同步引擎执行内嵌同步反调 = 经典死锁形态）；若 HTTP 在插件进程内用 Kotlin 复刻，
GBK/file:// 桥接/cancelByTag/UA 头语义全部重做。

| 维度 | 评价 |
|---|---|
| 分发复杂度 | 插件 APK 从纯 so 载体（3MB）变为含执行层实体；插件升级 = 执行层升级，回归面翻倍 |
| 崩溃恢复 | 彻底（插件进程独立于宿主）；但 DeadObjectException 重灌链路要对齐 py 先例 |
| 时延 | 六方法同级；若 req 反调宿主则按 HTTP 请求数放大（不可接受） |
| trampoline/maxIdle 消解 | 单插件进程单引擎（同构约束平移到 JNI）；互斥杀 = 杀引擎实例 |
| 结论 | **否决**——为进程隔离重写执行层，代价与风险远超收益（QJS-PLUGIN-DESIGN §3.1 的论据依然成立） |

### 方案 B：宿主 app 的 `:qjs` 子进程（推荐）

宿主 AndroidManifest 声明独立 Service：`android:process=":qjs"`。引擎仍随本体 APK
分发（不依赖插件 APK 的任何代码），`:qjs` 进程内以 **headless FlutterEngine** 引导
Dart 运行时，现有执行层原样运行。

关键可行性：Android 同 app 多进程共享同一 UID、同一 data 目录、同一网络命名空间、
同一 APK（含 Flutter runtime）。因此：

- `qjsWorkerMain` 的执行层**零改动**——只是它所在的 isolate 从「主进程的 isolate」
  变成「`:qjs` 进程 headless engine 里的 isolate」；
- js_cache 模块缓存 / .bb bytecode / local_store.json / worker.log **原盘共享**（同
  data 目录）；
- 跨包 dlopen 插件 so 的结论平移（同 APK 代码路径、targetSdk 28 无 W^X 障碍，mpv/qjs
  已实锤）；
- `127.0.0.1:<网关端口>` 回环跨进程直达（同网络命名空间），网关仍在主进程。

| 维度 | 评价 |
|---|---|
| 分发复杂度 | **零变化**：plugin_qjs APK 仍是纯 so 载体无需重出；本体 APK 不增体积（Flutter runtime 本来就在） |
| 崩溃恢复 | so 段错误只死 `:qjs` 进程；Binder DeathRecipient 感知 → 重绑 → 会话重建（§四.5） |
| 时延 | 六方法结果本就是 JSON 字符串，Binder String 直传零转换；每方法 +1~3ms 往返；冷启动（bind + engine 引导）数百 ms 一次，懒启动 + 会话常驻摊销 |
| trampoline/maxIdle 消解 | 约束在 `:qjs` 进程内**原样保留**（仍单引擎单会话），但崩溃代价从「主进程闪退」降为「引擎进程自愈重启」——这是本方案的精髓：**不改约束本身，改约束崩溃时的爆炸半径** |
| 执行层 | 100% 复用，`qjs_worker.dart`/tvbox_core/tvbox_native 不动 |
| 结论 | **推荐** |

平台边界（桌面冻结条款，2026-09-14 制度化）：进程隔离是 Android-only 形态。桌面
（Windows）不存在 Service 进程模型，**继续走现有 QjsRunnerPool**（现状 dll 链路保留）。
这不是「if (isDesktop) 救 Android」兼容层，而是平台后端分叉的唯一表达点（同
`KernelId.platformDefault()` 哲学）：`QjsBackend.platformDefault()` → Android 返回
IPC 会话池、桌面返回现有 isolate 池。桌面代码只修崩、不新增，验收只跑 Android。

## 三、推荐方案与 IPC 协议设计

### 3.1 总体结构

```
主进程                                          :qjs 进程
─────────────────────────                       ─────────────────────────
UI isolate                                      headless FlutterEngine（root isolate = 引导 isolate）
  QjsIpcSession（替换 QjsRunnerPool）              qjsMain() @pragma('vm:entry-point')
  QjsSpiderClient（接口不变）                        └─ Isolate.spawn(qjsWorkerMain)
  local_gateway /api/<key>/ 转发                        └─ 现有 worker isolate（执行层原样）
  agent tool_executor → evalScript                    QuickjsEngine + JsHostApi + JsSpider
      │                                              DartSyncHttpClient / 模块缓存 / local 存储
  Kotlin 桥 QjsEngineBridge（挂 builder）                 │
      │ MethodChannel 'com.dsplayer/qjs_engine'          │ MethodChannel 'com.dsplayer/qjs_host'
      └────────── Binder / AIDL（String 入出）────────────┘
                 IQjsEngine.aidl（QjsEngineService，exported=false）
```

- `QjsEngineService`（宿主 APK 内新 Kotlin 文件）：`android:process=":qjs"`，
  exported=false（同 app 绑定，无暴露面；与 py 插件跨 app 的 exported=true 场景不同）。
  onCreate 用 `FlutterEngineGroup.createAndRunEngine(context, DartEntrypoint("qjsMain"))`
  引导 headless engine（不注册任何插件——QjsWorkerConfig 的 cacheDir/libPath 等全部
  由宿主解析好经 IPC 注入，engine 进程内不调 path_provider）。
- `qjsMain()`（qjs_worker.dart 新增入口）：不起 runApp，起 MethodChannel 监听指令，
  内部 `Isolate.spawn(qjsWorkerMain)` 平移现有 spawn 逻辑——**worker 协议（
  __rd/__rv、SpiderRunner 消息集）在引擎进程内原样保留**。
- `QjsEngineBridge.kt`（主进程，挂 MainActivity builder）：MethodChannel ↔
  bindService ↔ Binder.Proxy；注册 DeathRecipient 上报 Dart。

### 3.2 IPC 通道与大载荷

- **六方法 + 会话管理走 Binder/AIDL String 通道**（对齐 py 先例）：
  `init/close/call(method, argsJson)/eval(script, configJson)/cancel(reqId)/ping/shutdown/debugCrash`。
  Spider 方法返回 JSON 字符串（分类/详情/搜索 <200KB 实况），Binder 事务安全；
  Binder 1MB 上限对该通道无威胁。
- **proxyLocal 走文件中转大载荷通道**：央视频 wasm 解密 TS 分段 2.7MB 实锤，超 Binder
  1MB 硬限。协议：引擎进程把四元组 `[status, contentType, body(bytes), headers?]` 写入
  `<cacheDir>/qjs_proxy/slot_<n>.bin`（双槽轮换，单会话串行无竞争），AIDL 只回
  `{status, contentType, len, path, headersJson}` 元数据；主进程网关读文件回写
  HttpResponse 后删除。本地 flash 读 MB 级 <100ms，可接受；升级路径 = unix domain
  socket 流式（Dart 两侧原生支持、不占网络端口、无 1MB 限制），一期不做（YAGNI，
  文件中转最小实现）。
- **会话级而非 per-call**：跨进程边界只有业务方法（openSession + 六方法 + proxy），
  引擎状态（Spider 实例、模块缓存、PARSE_CACHE、globalThis、local 存储）由引擎进程
  自持，宿主不感知 worker 生命周期细节。`openSession(key, api, ext, configJson)` 一次
  绑定；drpy2 源 home→category→detail→search→play 整链在同一会话内执行，源内全局
  状态跨方法保留（现状 isolate 会话语义平移）。**禁止**把链路拆成宿主逐环调度中间
  结果的 per-call 形态——那会把协议复杂度和时延一起引爆。

### 3.3 超时 / 取消 / 热重载语义

| 语义 | 设计 |
|---|---|
| 调用超时 | 沿用 callTimeout 60s（UI 侧 Future.timeout，模拟器转译冷 spawn 40s+ 的余量不变）。超时 = 调 `shutdown()` 杀引擎进程（`Process.killProcess(myPid())`）→ 重绑即全新进程。现状「isolate 无 interrupt、强杀重建是唯一恢复手段」映射为「进程无 interrupt、杀进程重绑」，语义同构且更彻底（连 so 内泄漏状态一并清零） |
| 引擎忙冷却 | 保留 5s 拒新（超时源冷却），平移进 QjsIpcSession |
| 取消 | 引擎级无 interrupt 不可取消（现状同）。HTTP 层取消保留：DartSyncHttpClient 的 cancelByTag 在引擎进程内直接生效；跨进程 cancel(reqId) 仅转发 tag 取消，不中断 JS 执行 |
| 引擎热重载 | 插件升级 / files 导入新 so：主进程 invalidate 探测缓存 → `shutdown()` 杀进程 → 下次 openSession 以新 libPath 重绑；.bb 缓存按 libVersion 指纹自动失效（现状 W7 机制不动）。主进程无需感知「热重载」特殊流程，等价于一次崩溃恢复 |
| agent eval | 并入同一 `:qjs` 进程：eval 与源会话互斥保留（trampoline 单注册），eval 前杀源会话、现场建毁引擎（现状 qjsEvalWorkerMain 语义平移）；tool_executor 消费点不变 |

### 3.4 崩溃监控与自动重启

1. **感知**：Kotlin 桥 `linkToDeath(DeathRecipient)`——引擎进程死亡即时回调（Binder
   框架保证，不轮询）。`binding.linkToDeath` 在 onServiceConnected 注册；
   onServiceDisconnected 作双保险（两者都到，幂等处理）。
   轮询 pid 作为备选方案不实施（YAGNI；若个别 ROM DeathRecipient 延迟，表现为恢复
   慢而非不恢复，验收时观察）。
2. **在途调用回收**：每个 call 带 reqId，主进程挂 Completer 表；进程死亡 → 全部
   Completer 以 `QjsException('引擎进程崩溃，已自动重启，请重试')` 完成，杜绝悬挂。
3. **重绑**：unbind 清理 → 延迟重 bind（BIND_AUTO_CREATE）→ 重新 openSession（缓存
   最近活跃 site 的 init 参数）→ 恢复完成。重绑前指数退避：500ms 起步，连续崩溃翻倍。
4. **crash loop 防护**：60s 内崩溃 ≥3 次 → 冷却 30s + `SmartDialog.showToast` 提示
   「QJS 引擎连续崩溃，已暂停 30s」（对齐 py 忙冷却的用户感知形态）；冷却后仍崩 →
   该源标 error 态（复用源管理页 error 展示），不再无限拉锯。
5. **进程保活与回收**：懒启动（首次使用 qjs 源才 bind，py 先例）；空闲 10min（沿用
   idleExpire）宿主主动 unbind + shutdown 释放内存。bind 加 `BIND_NOT_FOREGROUND`
   （py 实锤：绑定提升会把进程抬进前台调度类与 UI 平权抢核卡 UI；qjs 单线程同步执行
   同理，但保响应不压线程优先级——短脉冲执行与 py 的长活 CPU 密集不同，取舍记录在案）。
   系统内存紧张杀 `:qjs` 空后台进程 = 一次普通崩溃恢复路径，天然兜底。

## 四、对现有链路的适配面

| 链路 | 适配 |
|---|---|
| T4Client isQjs 分流 | **不变**。`t4_client.dart` 六方法 `if (site.isQjs) return qjs.xxx()` 原样；QjsSpiderClient 接口零改动，其内部 `_pool` 字段改指 QjsIpcSession |
| QjsRunnerPool 替换 | `QjsIpcSession`（已实施，`lib/services/qjs_plugin/qjs_engine_ipc.dart`）承接对外方法集（同构六方法 + proxyLocal + evalScript + unload + killAllForEval→closeAll）；互斥杀/spawn/超时强杀逻辑内化为「杀引擎进程 + 重绑」。消费点三处：QjsSpiderClient / local_gateway / agent tool_executor，均为换实例引用级改动。桌面保留现有 QjsRunnerPool（§二方案 B 平台边界） |
| dr2 在线源拦截 | **逻辑不变，位置平移**。`api 含 drpy2 → ensureBundledDrpy2()` 的拦截判定仍在主进程 openSession 前执行（主进程算好最终 api 路径与 QjsWorkerConfig 后经 IPC 注入）；解压目录在 app data 内，`:qjs` 进程直接可读（同 UID），适配包分发链路零改动 |
| cr 跳转（CLICKER） | **无适配**。`T4Client.customList` 是纯宿主 HTTP（`_getUri` 直连，不经引擎）；qjs 源的 cr 链接渲染（clickerSpans）同样与引擎进程无关。若未来为 qjs 源补 cr 跳转的列表查询，走同一会话的 search/detail 方法即可，协议无需新增 |
| getProxy / js2Proxy 网关系列 | **回环地址与端口归属不变**：LocalGateway 在主进程，`LocalGatewayPort.proxyBase(siteKey)` 产出的 `http://127.0.0.1:<port>/api/<siteKey>/` 注入引擎进程内的源——`:qjs` 与主进程同网络命名空间，回环直达。播放器请求网关 → 网关 proxyLocal → **跨进程转发引擎进程**（§3.2 文件中转通道，这是网关系列唯一新增的跨进程段）。mediaProxy / drpy3 proxy 缓存 / 影图系 siteKey query 兜底均不涉及 |
| 模块缓存 / local 存储 / worker.log | 同 data 目录原盘共享，`_CacheModuleSource`/`_FileKeyValueStore`/debugLog 零改动；崩溃重建后缓存全命中（.bb/模块文本），会话重建秒级 |
| 跨包 dlopen 插件 so | 主进程解析 libPath 后经 config 注入，`QjsBridge.open(绝对路径)` 在 `:qjs` 进程执行——与现状同 API 同结论（同 APK 代码、targetSdk 28、useLegacyPackaging 前提全部不变） |
| DebugAutomation | 新增 `action qjsc`（debugCrash，仅 debug 生效）用于 §六验收；`source/play/dump` 全链路对 qjs 源自然覆盖，dump 增补 `:qjs` 进程 pid 与重启计数字段 |
| 搜索并发节流 | `search_controller` 的 maxQjs 并发上限语义保留（引擎进程单会话串行，节流值可维持现状） |

## 五、分阶段实施计划

> 铁律：每阶段独立 commit；Dart 改动验证 = `flutter analyze --no-pub`（0 error）+
> `flutter test --no-pub`（全绿）+ 真机热重载会话（tools/dev.ps1，设备优先级铁律）；
> 涉及 Manifest/原生改动须重装 debug 包（热重载救不了）。

### Phase A 进程骨架与通道打通

`:qjs` Service + Manifest 声明 + headless FlutterEngine 引导 + `qjsMain` 入口 +
AIDL 定义 + 主进程 Kotlin 桥 + ping 往返。
**验收**：真机 `adb shell ps -A | grep ds_player` 可见 `:qjs` 进程；`ping` 经
Binder → MethodChannel → Dart 全链往返；主进程 `/proc/<mainpid>/maps` 不含
libquickjs_bridge.so（so 只在引擎进程映射，隔离形态铁证）。

### Phase B 六方法与会话迁移

QjsIpcSession 实现六方法 + openSession/close + 超时杀进程重绑 + 忙冷却 + agent eval
并入 + 消费点切换（QjsSpiderClient/gateway/tool_executor）+ 桌面 QjsBackend 工厂分叉。
**验收**：对齐 DR2-OPT-DESIGN §W9 SOP——百忙无果[官]（home 7 分类/detail 集 列表/
play 返回含 `"jx":1` 硬断言）与央视频（home 50 部）真机全链路；`flutter test` 中
QjsRunnerPool 相关用例平移到 QjsIpcSession 语义。

### Phase C proxyLocal 大载荷通道

文件中转通道（双槽轮换 + 清理纪律）+ 网关 /api/<key>/ 转发改走 IPC + 央视频 wasm
链路联调。
**验收**：央视频播放**出画面**（wasm TS 解密分段经文件通道回主进程网关），持续 ≥30s
无花屏；proxy 单段时延对比现状增幅 <10%；崩溃/杀进程后 slot 残留文件在下次 openSession
清理。

### Phase D 崩溃监控与自动恢复

DeathRecipient + 在途调用回收 + 重绑退避 + crash loop 冷却 + DebugAutomation
`action qjsc`。
**验收**：见 §六华为机验收清单（两档触发方式全过）；K60U 同场景复验（恢复时延基线）。

### Phase E 基准回归与交付

性能对照采集与报告 + 文档回填（本文件状态推进 + DR2-OPT/QJS-PLUGIN-DESIGN 交叉引用
补注 + CLAUDE.md 已知坑补条）+ 出包。
**验收**：**性能回退基准**——同一源同网环境冷/热分开各 ≥5 轮，采集
`t4_client._timed` 各方法 P50/P95 与现状 isolate 链路基线（Phase B 前先采集）对照：
热调用 P50 增幅 ≤3ms/次；冷会话建立增幅 ≤800ms（bind+engine 引导）；源执行全程 P50
增幅 ≤5%。`plugin_qjs` APK 无改动不需重出；本体按发版三件事走 `docs/RELEASE.md`。

### 风险表

| # | 风险 | 概率 | 缓解 |
|---|---|---|---|
| 1 | headless FlutterEngine 首启数百 ms，首次切 qjs 源可感知 | 中 | 懒启动 + 切源即预绑（SiteController 切源瞬间 openSession，加载占位本来亮着）；常驻会话摊销 |
| 2 | 双 FlutterEngine 内存增量（VM 元数据 ~15-25MB） | 低 | 引擎进程无 UI 栈；256MB 引擎限额 + 空闲 10min 主动释放；so 文件页两进程共享 |
| 3 | 华为后台管控直接杀 `:qjs`（无 Activity 空进程 OOM 优先级最低） | 高 | 这正是设计要处理的场景：DeathRecipient → 重绑 → 会话重建全自动；验收清单专项覆盖 |
| 4 | crash loop（某源一跑就崩）拖垮体验 | 中 | §3.4 退避 + 冷却 + 源 error 态，绝不无限拉锯 |
| 5 | 文件中转通道残留/竞争 | 低 | 双槽轮换 + openSession 清理 + 单会话串行；daemon crash 残留由下次会话兜底 |
| 6 | 桌面/Android 双后端漂移 | 低 | QjsBackend 工厂单点分叉；桌面冻结条款兜底（只修崩）；conformance 套件两后端共用 |
| 7 | py 的 FGS 教训重演（绑定抬调度类卡 UI） | 低 | BIND_NOT_FOREGROUND 显式声明；不压线程优先级保响应（取舍已记录） |
| 8 | `.bb` 缓存跨进程并发写坏 | 低 | 单引擎会话串行写（现状同语义）；版本指纹键防跨 so 版本反序列化崩（W7 机制不动） |

## 六、华为机验收清单

> 设备：实锤崩溃的华为/荣耀机型（HarmonyOS/EMUI）+ Redmi K60U 对照。调试包
> `com.dsplayer.ds_player.debug`；语义化驱动走 DebugAutomation，禁坐标点击；
> 多设备 adb 一律 `-s <serial>`。

### 6.1 故意触发 native crash 的两种方式

1. **协议链路档（`action qjsc`，debugCrash）**：DebugAutomation 新增 action，引擎
   进程 AIDL 收到后 `Process.killProcess(Process.myPid())` 自杀——验证 DeathRecipient
   → 重绑 → 会话重建全链路（不死真信号，但走完全部恢复代码路径）。
2. **真段错误档（伪造 .bb 缓存）**：把 `js_cache/<siteKey>/*.bb.<libVersion>` 字节码
   文件替换为随机字节（`run-as com.dsplayer.ds_player.debug` 直接覆盖；.bb 反序列化
   失败是历史记录在案的 native 崩溃路径，DR2-OPT-DESIGN W7 风险条）→ 切源触发真
   SIGSEGV。验证后删除伪缓存恢复。
3. 辅助档（超时语义）：evalScript 投递 `while(true){}` 死循环 → 60s 超时 → 杀进程
   重绑（验证 §3.3 超时=杀进程语义，与崩溃恢复同链）。

### 6.2 恢复断言（每档触发后逐项核对）

1. **主进程存活**：app 不闪退，前台 UI 正常响应（崩溃瞬间在途调用出明确错误提示，
   不白屏不悬挂）；
2. **自动重绑**：logcat `[DSDEBUG]`/`[qjs]` 可见死亡感知 → 重绑 → 会话重建日志序列；
3. **源恢复可用**：重新触发 home/category **出真实数据**（dr2 规则源 + cat 源各验一个）；
4. **恢复时延**：崩溃到 home 出数据 <5s（退避 500ms + bind + 引擎引导 + 缓存命中的
   init；实测记录华为机数值）；
5. **缓存有效性**：恢复后 worker.log 无全量重编译迹象（.bb/模块缓存命中）；
6. **crash loop 防护**：连续触发 3 次崩溃 → 进入 30s 冷却 + toast 提示；冷却后手动
   重试恢复正常。

### 6.3 华为特有场景

1. 锁屏 → 解锁后切 qjs 源：`:qjs` 被系统冻结/杀掉的情况下自动重绑可用；
2. 华为省电模式（超级省电除外）下切源：懒启动能拉起 `:qjs`；
3. 后台挂起（底部上划不清后台）10 分钟后回前台：空闲 unbind 已释放，冷启动路径正常；
4. 一次会话内多源来回切 10 轮（多源互斥语义回归，对齐 9bb1a7d 场景）：无闪退、
   数据不串（会话隔离回归断言）。

## 六·五、Phase B 联调实况（2026-09-20）

### 已修（模拟器实测）

**切源 SIGABRT（trampoline 跨 isolate）**：用户实测切 dr2 源闪退，抓到的现场是
`Cannot invoke native callback from a different isolate`（isolate=qjsWorkerMain，
崩溃点 qjs_eval，触发序列=央视频 wasm 解密播放中切源）。根因是 quickjs 桥
trampoline 为进程级全局注册、新 isolate 覆盖旧注册，而旧 isolate 被强杀时仍有
native 线程在跑（wasm 解密是秒级到数十秒的同步任务，destroy 排不进队列）。
原 `_kill` 的 800ms 窗口不够且强杀后立即 spawn。止血 = `_killEntry` 三重防护
（在途时 5s 优雅窗口 → 超时才强杀 → 强杀后 600ms 稳定窗口），三处杀点统一走它。
三轮连切压测零崩溃。**根治仍需 so 支持 per-runtime 回调注册**（上游改造）。

### Phase B 灰度策略（重要）

`QjsBackend.useIpc` 受 `Pref.qjsIpcEnabled` 门禁，**默认 false = 进程内执行**
（改造前行为）。原因：雷电（arm64 转译）上开 IPC 后引擎进程首次 spawn
（约 16s）期间宿主侧出现 UI 冻结并最终重启 app。真机验证稳定后再默认启用。
开关：DebugAutomation `action qjsipc on|off`（设置页入口待补）。

### IPC 边界的坑（本轮踩完，记此备查）

1. **entrypoint 必须在 root library**（main.dart）——定义在其它库报
   `Could not resolve main entrypoint function` 且入口永不执行
2. **FlutterEngine 必须主线程构造**（@UiThread 断言）
3. **MethodChannel 必须主线程调用**（Binder 线程直调抛 RuntimeException）
4. **AIDL 是 String 通道**：Dart 传 Map 会在 Kotlin 侧 `as? String` 取成 null
   且静默丢配置 → 必须显式 jsonEncode
5. **阻塞式 Binder 调用必须移出宿主主线程**（否则源执行期间 UI 冻结）
6. **ping 通 ≠ Dart ready**：需等 ready==true 才能发 openSession
7. **并发 open 需合流**：首页并行调 home+homeVideo 会撞车
8. **`as String` 断言在参数缺失时抛异常且无上下文** → 一律 `?.toString() ?? ''`

另：回落机制（`QjsIpcUnavailable` + `QjsBackend.markIpcUnavailable`）保证
IPC 基础设施失败时源始终可用——**隔离是尽力而为，源可用性是硬要求**。

## 七、明确不做（YAGNI）

- 不做方案 A（插件 APK 内复刻执行层）——§二否决，理由与论据永久存档；
- 不做 unix socket 流式通道（一期文件中转够用，升级路径已留）；
- 不做轮询 pid 监控（DeathRecipient 足够）；
- 不做多引擎进程（`:qjs0/:qjs1` 槽位进程）——单进程单会话 + 崩溃自愈已覆盖需求，
  多进程是为不存在的并发收益付内存与复杂度；
- 不动 trampoline 单注册约束本身（maxIdle=1/互斥杀在引擎进程内原样保留；放宽仍以
  so 桥 per-runtime 回调改造为前提，QJS-PLUGIN-DESIGN 附录待办不变）；
- 不为桌面做进程隔离（桌面冻结条款）；不新增 pub 依赖。
