<p align="center">
  <img src="assets/logo/app_logo_with_background.svg" width="128" alt="酷的下载管理器图标">
</p>

<h1 align="center">酷的下载管理器</h1>

<p align="center">
  使用 Swift 构建的原生 macOS 下载管理器，在下载速度、资源占用和恢复可靠性之间保持可观测、可验证的平衡。
</p>

<p align="center">
  <img alt="macOS 26 及以上" src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
  <img alt="Apache 2.0 许可证" src="https://img.shields.io/badge/%E8%AE%B8%E5%8F%AF%E8%AF%81-Apache--2.0-blue.svg">
</p>

> [!IMPORTANT]
> 当前发布链使用 Sparkle 2、Ed25519 appcast 签名、ad-hoc Apple Code Signing，并同时生成手工拖拽安装 DMG。发行物仅支持 Apple Silicon（arm64）。由于没有 Developer ID 和 Apple 公证，网络下载后的首次运行可能出现 Gatekeeper 提示；线上自动更新还必须先完成真实 GitHub Release 和旧版本升级验收。

## 目录

- [核心能力](#核心能力)
- [性能设计](#性能设计)
- [快速开始](#快速开始)
- [使用说明](#使用说明)
- [架构](#架构)
- [开发与验证](#开发与验证)
- [打包 macOS 应用](#打包-macos-应用)
- [文档](#文档)
- [当前边界](#当前边界)

## 项目简介

酷的下载管理器是一款面向 macOS 的原生下载工具。应用界面使用 SwiftUI 与 AppKit，HTTP、HLS、调度、限速、恢复和持久化均由纯 Swift 下载核心完成，不依赖外部下载引擎。

项目不仅关注峰值速度，也关注多任务公平、内存背压、文件描述符占用、失败重试和崩溃恢复。HTTP Range 下载采用自适应并发：先以较低并发建立基线，只有观测到实际收益时才增加请求，不会因为设置了较高上限就固定打满连接。

## 核心能力

### 下载协议

- HTTP 与 HTTPS 下载，支持暂停、继续、取消、重试和断点恢复。
- HTTP Range 探测、并行字节范围下载及 `ETag`、`Last-Modified`、`Content-Range` 完整性校验。
- 对签名下载地址使用 `GET + Range: bytes=0-0` 探测，避免仅因 `HEAD` 不被签名策略允许而误判失败。
- HLS 主播放列表与媒体播放列表下载，自动选择最高带宽变体并按顺序组装未加密分片。
- 自定义请求头、客户端标识、系统代理、直连、手动 HTTP/HTTPS 代理与 PAC。

### 任务管理

- 新建下载、批量地址展开、搜索、按添加/开始/完成日期或保存位置排序、多选操作和重新下载。
- 添加前自动预览名称、大小、断点支持及 HLS 清单信息；可在设置中选择加载期间是否允许添加，探测失败后仍可继续。
- 选中任务摘要显示已知总大小及未知大小的数量；任务分别保存首次执行和成功完成时间。
- 下载分类、下载队列、队列并发、定时启动/停止和完成事件。
- 全局、单任务和单主机的最大连接数与速度限制；菜单栏可快捷启停全局限速并保留原上限。
- 可选择仅在使用其他应用时应用全局限速：本应用在后台且最近 30 秒有输入时限速，回到前台或进入空闲时解除全局上限。任务与主机限速始终保留。
- 文件摘要计算与校验、服务器文件名识别、重复文件自动重命名。
- 稀疏文件预分配、可选未完成文件后缀和服务器修改时间保留。

### macOS 体验

- 原生分栏界面、菜单栏入口、完成通知、进度窗口和下载详情；自动重试沿用当前进度窗口。
- 菜单栏支持启动/停止指定队列和全部停止；列表“更多”菜单可显示保存位置列，长路径支持横向滚动和悬停查看。
- 任务右键、详情或列表多选后可分享链接/完整来源二维码；长内容自动拆成兼容上游的多帧二维码，支持轮播、暂停、切换、复制当前图片、保存全部 PNG 及复制完整文本。完整来源可能含任务请求头凭据，分享前有明确提示。
- “更多”菜单可从多张图片、剪贴板或摄像头导入二维码；摄像头提供识别框，多帧显示收集进度并支持乱序、重复扫描和继续补图。收齐后选择来源并进入普通下载确认，未收齐不会创建下载。每组最多 256 帧，超限时可减少任务或复制来源文本。
- 顶部应用菜单中的“设置…”使用 `⌘,` 打开设置；右上状态栏图标菜单保留设置入口。
- 已完成任务的右键菜单、完成窗口与下载详情页按文件类型提供快捷操作：安装独立 OTF/TTF/TTC 字体、安装 APP、从 DMG 中选择并安装应用；安装窗口关闭后可从这些入口重新查看进度或结果；失败后直接显示“重试安装”，取消后恢复安装入口。
- 压缩包提供“快速解压”和“解压方式”，交给系统默认或手动选择的应用处理，不更改默认关联，也不自行解压或扫描包内内容；其他文件继续提供“打开方式”。
- DMG 已挂载时复用同一镜像的挂载卷并保留；未挂载时只读挂载，操作结束后只推出本次创建的挂载。
- 应用默认安装到 `/Applications`；写入权限不足时可选择系统管理员授权、仅安装到 `~/Applications` 或取消。取消选择或授权就结束安装，不自动切换位置。字体安装到当前用户字体库，安装保留下载原文件及隔离信息，同名替换需确认。
- 进度窗口显示“当前活动请求数 / 设置上限”、Range 工作块状态和各工作块速度。
- 进度窗口支持“停止并删除”：可仅删除记录并保留临时文件，或删除记录并将临时文件移到废纸篓；已完成文件会保留。
- 支持跟随系统、浅色与深色主题，提供界面缩放和单位设置。
- 支持登录时启动、浏览器 Native Messaging、仅本机监听的 HTTP 接口和命令行控制。

## 性能设计

### 分片下载的基本原则

分片下载并不必然更快。只有当单个请求受到服务端、链路、代理或拥塞窗口限制，而总带宽仍有余量时，并发 Range 请求才可能提高吞吐。单连接已经跑满链路时，增加请求通常只会增加 TLS/HTTP 处理、缓冲、文件描述符、乱序写入和服务端压力。

当前调度流程如下：

```mermaid
flowchart LR
    A[创建 HTTP 下载] --> B[GET + Range 探测]
    B --> C{支持 Range 且文件足够大?}
    C -- 否 --> D[普通 GET 下载]
    C -- 是 --> E[创建有界 Range 工作块]
    E --> F[从 1 个活动请求或主机画像档位开始]
    F --> G[按吞吐、响应耗时和失败反馈升降]
    G --> H[获取全局连接、缓冲与文件描述符预算]
    H --> I[固定偏移写入同一临时文件]
    I --> J[节流保存进度与恢复元数据]
```

### 连接数与工作块

这三个数字含义不同：

| 概念 | 含义 |
| --- | --- |
| 单任务最大连接数 | 用户设置的单任务 HTTP 请求上限；新安装默认为 `8`，可配置范围为 `1...64` |
| 当前连接数 | 此刻正在传输数据的 HTTP 请求数；HTTP/2 下多个请求可能复用同一条 TCP 连接 |
| Range 工作块 | 持久化的字节范围任务，不等于线程或连接；下载执行器完成一个工作块后可继续领取下一个 |

自动任务通常从 `1` 个活动请求开始，按 `1 / 2 / 4 / 8` 风格逐级试探。新任务最多创建“连接上限的 4 倍”且不超过 `128` 个工作块，因此看到 `32` 个工作块并不表示同时建立了 `32` 个连接。

HTTP 文件名自动识别依次使用服务器 `Content-Disposition`、URL 中的 Content-Disposition 参数、普通 `filename` 参数及路径名称；手动或浏览器明确提供的名称优先。

任务显式设置优先于主机设置，主机设置优先于全局设置。主机性能画像只决定自动任务的初始档位，不能突破用户设置的上限，也不会永久阻止后续试探。

### 资源预算与背压

| 机制 | 当前策略 | 作用 |
| --- | --- | --- |
| 最小 Range 工作块 | 默认 `16 MiB`，可设置 `1 KiB...2 GiB` | 文件无法形成至少两个工作块时直接使用普通 GET；修改仅影响尚未生成工作块的 HTTP 任务 |
| 全局 Range 请求预算 | `16` 个许可 | 限制所有任务合计的实际 Range 请求，按任务轮转分配 |
| 响应缓冲 | 单请求约 `1 MiB` 高水位，全局 `16 MiB` 预算 | 消费者写盘变慢时暂停网络读取，避免内存无界增长 |
| 文件描述符预算 | 默认 `128` 个预留单位 | 同时约束临时文件和 HTTP 请求，等待预算时不建立网络连接 |
| 重试预算 | 默认 `2` 个并发重试槽位 | 防止多个失败任务形成重试风暴；退避等待不占槽位 |
| 速度限制 | 全局聚合限制，再叠加任务或主机限制 | 增加分片不会复制限速额度，局部设置只能进一步收紧 |
| 进度事件 | 最快约每 `250 ms` 合并一次 | 避免高速下载持续刷新界面 |
| 持久化检查点 | 最长约 `2 s` 或新增约 `64 MiB`，状态变化时强制保存 | 降低 JSON 编码、同步写入和原子替换对吞吐的干扰 |
| 主机性能画像 | 默认保留 `7` 天，最多 `256` 条 | 复用主机级吞吐经验，不保存 URL 路径、查询参数或凭据 |

Range 请求使用明确的文件偏移直接写入同一个临时文件，不需要下载完成后再拼接多个分片文件。

当前元数据库模型为版本 `3`，新增可空的开始和完成时间。正常启动会在数据库写锁内将版本 `2` 自动迁移到 `3`：

- 历史任务新增日期留空；任务字段、分片进度、队列、分类及主机设置保留，下载文件不移动。
- Core Data 先创建包含 WAL 已提交数据的一致性备份，再使用推断映射在临时库完成对象迁移，兼容旧库的持久化历史及索引；核对各实体记录数后替换原库。
- 数据根下的 `metadata-backups/v2-to-v3-<UUID>/` 保留 `metadata-v2.sqlite` 和验证后的 `metadata-v3.sqlite` 两份恢复快照。备份包含原库的下载来源信息，应按原库同等保管。
- 迁移失败保留数据并提示原因和备份目录；只读打开不触发迁移，未知或较新的模型停止加载。

现代下载记录会把工作块元数据内嵌到记录中；记录通过同目录临时文件和原子替换保存，进程异常退出后会把失去运行任务的下载恢复为可继续的暂停状态。

### 基准结论

本地基准工具 `CoolDownloadBenchmark` 直接调用生产下载核心，在独立子进程中运行可控 HTTP/1.1 Range 服务或外部 HTTP(S) 地址，并校验最终文件。`Benchmarks/` 的源码、说明和报告仅保留在本地，不纳入版本控制。正式矩阵覆盖系统 APFS、外置 USB APFS SSD、HTTP/1.1、HTTP/2、直连、代理、低文件描述符、503 重试、总带宽限制和进程中止恢复。

| 场景 | 测量结果 | 结论 |
| --- | --- | --- |
| 系统 APFS，256 MiB 本机源 | 1/2/4/8/16 上限的中位吞吐为 `3655/2211/2153/2122/2092 MiB/s` | 单请求已跑满本机路径，多请求反而增加开销 |
| 每请求约 4 MiB/s 的受限源 | 1/2/4/8/16 上限的中位吞吐为 `3.80/6.22/7.80/7.73/7.79 MiB/s` | 并发有条件提速，但收益在 4 个请求附近平台化 |
| 总带宽固定为 16 MiB/s | 各档位中位吞吐均为 `15.86-15.95 MiB/s` | 总带宽已满时增加请求没有收益 |
| 16 MiB 与 32 MiB 最小工作块 | 相同受限负载下为 `11.94` 与 `7.45 MiB/s` | 当前保留 16 MiB 阈值 |
| 4 个任务共享 8 与 16 个 Range 许可 | 中位吞吐差约 `1.8%`，16 个许可使用更多服务端并发与文件描述符 | 16 是跨任务安全上限和余量，不是目标并发 |

这些结果只代表报告记录的机器、存储和网络条件，不代表所有服务器都能达到同样速度。USB HDD 与 NAS/NFS 尚无可写测试环境，因此没有用 APFS 数据代替这两类结论。方法和限制见[下载核心性能评估](docs/download-core-performance-evaluation.md)，本地工具说明和原始数据位于 `Benchmarks/`。

## 快速开始

### 环境要求

- macOS 26 或更高版本（优先适配 macOS 27 的 Liquid Glass）。
- Swift 6 工具链；建议使用完整 Xcode。
- 仅在生成 DMG 时需要 Homebrew 的 `create-dmg`。

### 使用 Xcode 运行

在仓库根目录打开 Swift Package：

```sh
open Package.swift
```

选择 `CoolDownloadManager` Scheme 运行应用。Xcode 直接读取 `Package.swift`，仓库不提交生成的 `.xcodeproj`。

### 使用命令行运行

```sh
swift build --disable-sandbox
swift run --disable-sandbox CoolDownloadManager
```

运行时元数据存储在 `~/Library/Application Support/com.cooldownloadmanager/metadata.sqlite`，Native Messaging 私有套接字位于同一目录；主机性能画像存储在 `~/Library/Caches/com.cooldownloadmanager/host-performance.json`。默认下载目录为 `~/Downloads/CoolDM`，未完成文件使用 `.cooldm.part` 后缀。新版本不读取或迁移旧版 `~/.cooldm`。

## 使用说明

1. 点击主窗口中的“新建下载”，输入 HTTP、HTTPS 或 HLS 地址。
2. 可选择保存目录、分类、队列以及是否立即开始。
3. 在下载详情中设置任务级最大连接数或限速；留空时依次继承主机设置和全局设置。
4. 打开下载进度窗口查看实际活动请求数、设置上限、工作块进度与实时速度。
5. 在“设置 > 下载”中调整全局连接上限、并发任务数、总速度限制与文件策略。

本机 HTTP 接口默认监听 `127.0.0.1:15151` 并启用密钥认证，可在设置中关闭接口、修改端口或管理密钥。明确允许匿名访问后，只有连通性检查、读取队列及需要用户确认的添加请求可以不带密钥；静默添加、直接下载和更新来源始终要求 `X-Api-Key`。已有匿名静默调用方需要补充此请求头。Native Messaging 私有通道不受此变更影响。接口定义见 [REST-API.yml](REST-API.yml)。

旧 AB 扩展继续兼容，使用桌面端已有的短窗口去重。仓库内定制 Chrome/Edge 扩展配合新版客户端时，先暂停浏览器下载，收到客户端持久化回执后再取消浏览器项目；一次点击的重试共用同一个接管 ID，应用重启或任务删除也不会重复添加。另一次主动点击使用新 ID，可以再次下载同一地址。回执无法确认时保留暂停并提示；明确未接收时才按设置恢复原浏览器下载。完整行为与侧载步骤见 [浏览器扩展说明](BrowserExtension/UPSTREAM.md)。

应用运行后，可使用命令行客户端执行连通性检查或添加任务：

```sh
swift run --disable-sandbox CoolDownloadManagerCLI ping
swift run --disable-sandbox CoolDownloadManagerCLI add https://example.com/file.zip
```

以下环境变量仅用于开发和集成检查：

```sh
CDM_MAX_CONCURRENT_DOWNLOADS=3
CDM_RANGE_CONNECTIONS=8
CDM_NATIVE_HOST_PATH=/path/to/CoolDownloadManagerNativeMessagingHost
```

## 架构

```mermaid
flowchart LR
    UI[SwiftUI / AppKit] --> Core[DownloadService actor]
    Core --> Network[URLSession 与调度预算]
    Core --> Storage[JSON 记录与临时文件]

    Browser[浏览器连接] --> HTTP[本机 HTTP 接口]
    Browser --> Host[Native Messaging Host]
    Host --> Socket[私有 Unix Socket]
    CLI[命令行客户端] --> Socket
    HTTP --> App[主应用]
    Socket --> App
    App --> Core
```

| 模块 | 职责 |
| --- | --- |
| `CoolDownloadCore` | HTTP/HLS、Range 调度、限速、重试、校验、持久化与恢复 |
| `CoolDownloadIntegration` | 本机 HTTP 接口、Native Messaging、Unix Socket 与浏览器清单安装 |
| `CoolDownloadManager` | SwiftUI/AppKit 主应用及 macOS 系统集成 |
| `CoolDownloadManagerNativeMessagingHost` | 浏览器标准输入输出与主应用私有 Socket 之间的轻量转发 |
| `CoolDownloadManagerCLI` | 下载请求转发及经系统授权的一次性应用安装命令 |
| `CoolFileActions` | 主应用与一次性安装命令共用的应用校验、同卷替换、回滚及字体注册 |
| `CoolDownloadBenchmark`（本地可选） | 使用生产下载核心执行可重复性能矩阵并输出结构化报告 |
| `BrowserExtension/`（独立 Node 项目） | 基于上游定制的浏览器扩展，单独构建 Chrome 和 Firefox 产物 |

主应用是下载状态的唯一写入者。浏览器宿主和命令行客户端不包含下载逻辑，下载请求只转交给正在运行的主应用。CLI 的私有应用安装命令仅在系统管理员授权后运行，安装目标限定为 `/Applications`，不接触下载元数据或运行中的下载。

## 开发与验证

从仓库根目录运行项目定义的验证命令：

```sh
swift test --filter CoolDownloadManagerTests --disable-sandbox
swift test --filter CoolDownloadCoreTests --disable-sandbox
swift test --filter CoolDownloadIntegrationTests --disable-sandbox
swift build --disable-sandbox
```

浏览器扩展源码位于 `BrowserExtension/`。使用 Node.js 24，从仓库根目录构建：

```sh
npm --prefix BrowserExtension ci
npm --prefix BrowserExtension test
npm --prefix BrowserExtension run build:chrome
npm --prefix BrowserExtension run build:firefox
```

产物分别输出到 `BrowserExtension/dist/chrome/` 和 `BrowserExtension/dist/firefox/`。扩展构建、扩展行为测试、Swift 测试和 macOS 打包相互独立。Chrome/Edge 开发版使用固定 ID `gbaomafdcphbldkjfanldianmfbooiln`，客户端授权该身份并保留上游兼容。启用新的接管修复需运行更新后的客户端并重新加载扩展，已有自定义捕获格式需确认包含 `dmg`。侧载步骤和真实网站验证边界见 [浏览器扩展来源与构建](BrowserExtension/UPSTREAM.md)。

本地存在 `Benchmarks/CoolDownloadBenchmark/main.swift` 时，SwiftPM 会自动注册基准目标；全新检出不包含该工具，也不影响常规构建、测试与打包。运行本机 Range 性能矩阵：

```sh
swift run --disable-sandbox CoolDownloadBenchmark \
  --size-mib 256 \
  --connections 1,2,4,8 \
  --repetitions 3 \
  --warmups 1 \
  --minimum-part-mib 16 \
  --output /tmp/cooldm-benchmark.json
```

基准进度写入标准错误，带版本号的 JSON 报告写入指定文件；每次测量都会校验完成文件。更多受限源、代理、外部存储、低 FD、重试压力和进程恢复参数见本地 `Benchmarks/README.md`。

## 打包 macOS 应用

生成本地 `.app`、ZIP 与拖拽安装 DMG：

```sh
brew install create-dmg
./scripts/package-macos.sh --dmg --zip
```

产物输出到 `dist/`。脚本默认读取根目录的 `VERSION` 和 `BUILD_NUMBER`，生成 ad-hoc 签名的 `.app`。ZIP 是 Sparkle 更新归档，DMG 只用于用户手工挂载并拖到“应用程序”；两者都不会要求 Developer ID：

生成 Ed25519 签名 appcast（私钥只从钥匙串账户或环境变量读取，不写入仓库）：

```sh
SPARKLE_ED25519_PRIVATE_KEY="$PRIVATE_KEY_SECRET" \
  ./scripts/publish-macos.sh --version 1.0.5 --build-number 1005
```

只有确认对应 `v<version>` Git tag 已推送且希望上传到 GitHub Releases 时才加 `--publish`。完整的版本、密钥、资产、回滚和 CI 约定见 [macOS 发布与更新](docs/macos-release.md)。

## 文档

- [下载调度概念与处理流程](docs/download-scheduling-concepts.md)：解释任务并发、连接上限、工作块和大小文件决策。
- [下载核心性能评估](docs/download-core-performance-evaluation.md)：记录性能假设、实现依据、完整矩阵和证据边界。
- 本地 `Benchmarks/README.md`：说明本机夹具、外部源、代理、存储和恢复测试参数，不随仓库分发。
- [macOS 开发与打包](macos/README.md)：记录 Scheme、应用包、DMG 与浏览器集成细节。
- [macOS 发布与更新](docs/macos-release.md)：记录 Sparkle 2、版本管理、Ed25519 密钥、GitHub Release 和 CI 发布流程。
- [本机 HTTP 接口](REST-API.yml)：OpenAPI 3.0 接口定义。
- [浏览器扩展来源与构建](BrowserExtension/UPSTREAM.md)：记录原版来源提交、独立构建命令及当前身份兼容边界。

## 当前边界

- HLS 暂不支持加密播放列表和 `EXT-X-BYTERANGE` 媒体分片。
- 队列完成后的关机、睡眠、休眠和锁屏动作只会提示用户确认，不会直接执行系统命令。
- 当前发行包使用 ad-hoc 签名，不提供 Developer ID 身份信誉或 Apple 公证；Sparkle 更新链已接入，但真实 Release、旧包升级、网络失败和 Gatekeeper 行为仍需在发布前验收。
- USB HDD、NAS 与 NFS 下载性能尚未形成有效基准证据。

## 参与贡献

提交问题或代码前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。性能改动应附带可复现负载、对照组、输出完整性校验以及 CPU、内存、文件描述符或写盘指标，不能只用“连接更多”作为提速依据。

## 许可证

项目基于 [Apache License 2.0](LICENSE) 发布。
