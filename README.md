<div align="center">

# CMplayer

**AI 多功能智能规则聚合 · 跨平台应用外壳**

跨平台应用外壳 + 内置浏览器 + 规则编辑器 + 运行环境管理工具  
基于 Flutter · GetX · Hive · media_kit / ExoPlayer

[![License](https://img.shields.io/badge/License-GPL--3.0-blue.svg)](https://www.gnu.org/licenses/gpl-3.0)
[![Flutter](https://img.shields.io/badge/Flutter-3.47.2-02569B)](https://flutter.dev)

</div>

---

## 项目定位

CMplayer 是一个**通用的规则聚合与运行环境管理工具**：以「浏览器 + 规则编辑器 + 运行环境管理器」这套通用工具链为立身之本。它不内置、不分发任何内容——所有内容来源取决于用户自行配置的规则源。协议相关的细节仅作为技术实现存在于文档与源开发者指南中，而非产品定义。

> 使用前请阅读并同意 [《免责声明》](DISCLAIMER.md) 与 [《隐私政策》](PRIVACY.md)。

本仓库为去授权化的 **open 版**：不含任何激活码 / 授权校验 / 服务端授权逻辑，全部功能对所有人开放。

---

## 功能特性

### 浏览器（基础能力，开箱即用）
- 完整浏览器体验：多**标签页**、**书签**、**历史**（按日分组 / 搜索 / 清空）、**下载**（系统 DownloadManager）
- 页内查找、桌面版站点、`window.open` 新窗口、长按链接菜单
- 基于 `flutter_inappwebview`，原生请求拦截统一嗅探链路

### 规则引擎（drpy2 / drpy3 / 自定义源）
- 多套规则运行时：**QuickJS** 引擎（drpy2）+ **drpy3** 引擎（自研 quickjs 桥 + C 扩展），fjs 引擎已退役
- 源管理：URL 导入（校验 `sites` 数组）、手动增删、源测活、JSON 导入导出、全局当前源
- 首页 / 分类 / 详情 / 搜索 / 播放 / 电视（lives）+ **聚合并行搜索**（信号量限流）
- 小说 / 漫画（`novel://`/`pics://`）阅读器 + 书架

### 播放器内核（三内核，自研统一抽象）
- `PlayerKernel` 抽象基类统一数据状态 / 播放控制 / 全屏 / 手势 / 音量亮度平台层
- **ExoPlayer**（Android 默认，轻量）+ **MPV**（media_kit 自研 `MpvKernel`，全功能）+ **IJK**（可选桥接插件）
- 手势层：倍速 / 长按 2x / 左右滑亮度音量 / 水平滑 seek / 双击三区 seek
- 桌面全屏 / PiP / 弹幕 / 字幕渲染 / 保存封面到相册 / 播放进度记忆与断点续播

### 运行环境管理（插件化）
- **前端执行层插件**：QJS（QuickJS 引擎）、FFmpeg（软解）、Python（Chaquopy，独立进程）、Node/PHP 服务插件
- **播放内核插件**：MPV / IJK（跨包 dlopen / DexClassLoader 桥接）
- **Agent 插件**：内置 Coding Agent + AI 助手
- 插件中心：apk/zip 导入 files 免安装 + 一键转换，市场分发（`hjdhnx/dsplayer-plugin`）

### 其它
- 主题：Material 3 + material_ui fork、动态取色、明暗双主题
- 数据：Hive 存储 + 多层崩溃兜底（site 三层备份 + history 独立备份）
- 远程控制 / 自动化：DebugAutomation 广播 + UiActions 语义 id + MCP 控制面
- 桌面：Windows 托盘（关闭到托盘 / 退出清算）、最小化到托盘

---

## 快速开始（获取）

预编译产物见 [Releases](https://github.com/lvsehuiyicm/OpenDsPlayer/releases)（推 tag 自动构建发布）：

- **Android 本体**：arm64（主发）/ arm32（老设备）/ x86_64（模拟器），含 ExoPlayer 内核
- **MPV 内核插件 APK**：安装后可在播放器设置中切换 MPV 内核
- **Python / 其它插件 APK**：按需安装
- 校验和见附件 `SHA256SUMS.txt`

---

## 从源码构建

### 环境要求

| 依赖 | 版本 | 说明 |
|---|---|---|
| Flutter | **3.47.2** | fork 生态耦合，勿升 |
| Dart | 3.13+ | 随 Flutter |
| JDK | **24** | Gradle 9.x Kotlin DSL 必需 |
| Android SDK | platform 36 / NDK 随 Flutter | 构建 Android 所需（targetSdk 显式钉 28，为端内执行插件保留 exec/dlopen 能力，勿升） |
| VS2022 Build Tools | C++ 工作负载 | 构建 Windows 桌面所需 |

### 构建命令

```bash
flutter pub get
flutter analyze                   # 0 error / 0 warning / 0 info
flutter test --exclude-tags=live  # 单元测试（live 用例需本地 drpyS 服务，默认排除）

# —— Android release（arm64 单包，建议带 --obfuscate）——
flutter build apk --release --split-per-abi --target-platform android-arm64 \
  --obfuscate --split-debug-info=build/symbols
# 产物：build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
# 全 ABI fat 包（~107MB）：flutter build apk --release

# —— Windows 桌面 ——
flutter build windows --release   # 产物 build/windows/x64/runner/Release/

# —— 出包（推荐用 dev.ps1，内置 split-per-abi + obfuscate + 拷 dist + SHA256）——
.\tools\dev.ps1 build-release
```

> **弱网 / 镜像注意**：若环境变量 `PUB_HOSTED_URL` / `FLUTTER_STORAGE_BASE_URL` 指向失效镜像，先 `unset` 再执行 flutter 命令，否则 pub 引导与 Android 引擎构件解析会失败。公开仓库所有 git 依赖均已钉 commit，`flutter pub get --offline` 也可稳定解析。

> **可复现性**：本仓库构建链路不依赖任何本机绝对路径，其他开发者 clone 后即可从零出包。完整核验与提交前自检见 [docs/OPENSOURCE-BUILD.md](docs/OPENSOURCE-BUILD.md)。

### 开发调试

项目封装了开发 CLI `tools/dev.ps1`（热重载会话 / analyze / test / 出包 / 真机自动化，环境铁律自动处理）：

```powershell
.\tools\dev.ps1 run          # 启动热重载会话
.\tools\dev.ps1 reload       # hot reload（改 UI / 方法体）
.\tools\dev.ps1 verify       # 改动面验证（自动选受影响测试集）
.\tools\dev.ps1 analyze      # 静态质量门（0 issue）
```

---

## 项目结构

```
OpenDsPlayer/
├── lib/                         # 业务代码（Dart）
│   ├── main.dart                # 启动：binding → GStorage → 服务装配 → GetMaterialApp
│   ├── router/  http/           # 路由表 / 网络层（dio：http2 / 重试 / gzip+br）
│   ├── models/                  # 数据模型（t4 / video / danmaku / common，手写 fromJson）
│   ├── services/                # 四层单向依赖（禁止反向，见 docs/DESIGN.md）：
│   │                            #   L1 基础设施 infra / log / diag / backup
│   │                            #   L2 运行时适配 qjs_plugin / py_plugin / drpy3 / binary_plugin
│   │                            #   L3 领域 site / t4 / music / media / cast / subtitle / security / …
│   │                            #   L4 编排 gateway / agent / automation / browser / plugin_center / …
│   ├── pages/                   # 页面模块：<mod>_controller + <mod>_page + widgets/
│   │                            #   shell / home / vod / search / detail / live / browser /
│   │                            #   reader / music / web / workspace / agent / plugins / settings / …
│   ├── plugin/                  # 播放内核：player_kernel/（PlayerKernel 抽象 + ExoKernel +
│   │                            #   kernel_view 唯一分叉点）+ mpv_kernel/（media_kit 自研 MpvKernel）
│   └── common/  utils/          # 共享组件 / 常量 / 设计令牌 / 存储工具
├── packages/                    # 自研子包：tvbox_core（协议内核）/ tvbox_native（QuickJS 桥 so）
├── ext/                         # 7 个原生插件 gradle 工程：qjs / mpv / ffmpeg / ijk / python /
│   │                            #   agent / bundle（安装器）+ build-conventions（共享构建约定）
├── third_party/                 # vendored：video_player_android（fork）/ media3-fongmi-repo /
│   │                            #   media_kit_libs_windows_video / toolkit_src
├── android/  windows/           # Android 宿主 / Windows 桌面壳
├── tools/                       # dev.ps1 开发 CLI + code_check / doc_check 门禁 + 出包脚本
├── pack/                        # 图标源 / 发版说明（dist/ 产物 gitignore）
├── docs/                        # 设计文档与版本档案（入口 docs/README.md）
└── test/                        # 契约测试（live 标签用例需外部服务，默认排除）
```

---

## 文档

完整的架构设计、协议细节与《路线图》见 **`docs/`** 目录，入口为 **[docs/README.md](docs/README.md)**（全量文档地图 + 目录速览）。

**写给开发者：**
- [docs/DESIGN.md](docs/DESIGN.md) —— 项目定位 / T4 协议规格 / 架构分层（协议基线）
- [docs/ROADMAP.md](docs/ROADMAP.md) —— 开发路线图总调度（阶段划分 / 任务 → 文档索引 / 完成标记）
- [docs/RELEASE.md](docs/RELEASE.md) —— 出包 / 版本规则 / 回归门禁
- [docs/SOURCE-COMPAT.md](docs/SOURCE-COMPAT.md) —— 源兼容矩阵（已知差异，新坑先补表再修）
- [docs/plugin/PLUGIN-DESIGN.md](docs/plugin/PLUGIN-DESIGN.md) —— 插件机制设计（跨包 dlopen / 插件规格 / 降级策略）

历史版本记录在 [docs/changelog/](docs/changelog/README.md)。

---

## 技术栈

Flutter 3.47.2 · GetX · Hive (hive_ce) · dio · media_kit (MPV) / video_player (ExoPlayer) · flutter_inappwebview · canvas_danmaku · qjs_ultra (QuickJS 规则引擎)

---

## License

[GPL-3.0](https://www.gnu.org/licenses/gpl-3.0) — 本软件依据通用公共许可协议发布。内容来源完全取决于用户自行配置的规则源，本项目不提供、不内置任何内容。

---

**致贡献者**：本仓库由 AI 全面辅助开发，代码与文档对人机协作保持高度可读性。提交前请参阅 `docs/` 的文档规范（元信息块 / 发版三件事 / 活文档维护），并保持 analyze 零 issue。感谢你的参与。