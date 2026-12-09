# 上游来源与本仓库构建

本目录以普通子目录纳入当前 Git 仓库，基于 AB Download Manager Browser Integration 定制，独立于根目录的 SwiftPM 工程构建。

- 上游仓库：https://github.com/amir1376/ab-download-manager-browser-integration
- 导入提交：`bf6811dd8a3ee2b47b94d70e13c2c7e70be7be05`
- 上游扩展版本：`1.5.2`
- 许可证：保留上游 [Apache 2.0 LICENSE](LICENSE) 及原有声明。
- 本仓库差异：固定 Chromium 开发公钥；Chrome/Edge MV3 下载接管改为暂停、回执确认、取消的单一路径，增加持久化恢复和接管 ID；HTTP 与 Native Messaging 增加能力查询和接管接口；定制默认捕获格式及下载偏好；新增独立行为测试。拓展界面设计复用项目已有的 Apple 规范。修改过的上游源码带有 `Modified for CoolDownloadManager` 声明。

后续同步先比较上述提交与目标上游提交，再将相关变更合入本目录；不要覆盖本项目已有的定制修改。同步后更新来源提交及差异说明。

## 构建

使用 Node.js 24（与本仓库扩展 CI 一致）。从仓库根目录运行：

```sh
npm --prefix BrowserExtension ci
npm --prefix BrowserExtension test
npm --prefix BrowserExtension run build:chrome
npm --prefix BrowserExtension run build:edge
npm --prefix BrowserExtension run build:firefox
```

产物分别位于 `BrowserExtension/dist/chrome/`（Chrome / Edge 本地开发）、`BrowserExtension/dist/edge/`（Edge 商店）和 `BrowserExtension/dist/firefox/`，每个目录均包含自己的 `manifest.json`。依赖目录 `node_modules/` 和构建产物 `dist/` 由上游 `.gitignore` 排除。

本地生成 ZIP 时，使用 `npm --prefix BrowserExtension run pack:chrome`、`npm --prefix BrowserExtension run pack:edge` 或 `npm --prefix BrowserExtension run pack:firefox`，分别生成 `BrowserExtension/dist/chrome.zip`、`BrowserExtension/dist/edge.zip` 和 `BrowserExtension/dist/firefox.zip`。Chrome 包保留固定开发公钥，用于 Chrome / Edge 本地侧载；Edge 商店包移除商店不接受的 `key` 字段。三个包均保留 Apache 2.0 LICENSE，重复打包会覆盖构建目录中的同名 ZIP；Firefox 包未签名。

`.github/workflows/build-browser-extension.yml` 负责构建和打包上述三个产物；`test-browser-extension.yml` 使用 Node.js 内置测试运行器重放真实接管源码的浏览器事件和通信故障。构建、测试和 macOS 发行各自独立，没有测试依赖或共享取消分组。扩展版本由本目录的 `package.json` 管理，客户端继续使用根目录的 `VERSION` 和 `BUILD_NUMBER`。

## GitHub 自动打包与发布

- 日常构建：`BrowserExtension/` 或拓展构建工作流有变更并推送到 `develop`、提交拉取请求或手动运行构建时，Actions 打包并上传 `cooldm-extension-<version>` 产物，包含 `cooldm-extension-chrome-<version>.zip`、`cooldm-extension-edge-<version>.zip` 和 `cooldm-extension-firefox-<version>.zip`。其中只有 edge ZIP 用于 Edge 商店上传。
- 正式发布：推送 `ext-v<version>` 标签后，同一工作流自动打包并创建独立 GitHub Release，附上三个 ZIP；Release 发布成功后，调用 `publish-edge-extension.yml`，下载其中同一份 Edge ZIP，通过官方 API v1.1 提交商店审核。标签必须与 `BrowserExtension/package.json` 及锁文件版本一致，版本不匹配时在安装依赖前失败。
- 客户端继续使用 `v<version>` 标签。拓展 Release 显式设为非 Latest，避免影响客户端下载更新使用的 `releases/latest/download/appcast.xml`。
- 构建任务只有读取仓库的权限；写入 Release 的权限仅授予标签发布任务。Release 先创建为草稿，三个包上传成功后再发布；失败的上传会保留草稿，不覆盖已有 Release。
- Edge 自动提交需配置 `EDGE_CLIENT_ID`、`EDGE_API_KEY` Secrets 和 `EDGE_PRODUCT_ID` Variable；缺失时商店任务明确失败，已完成的 GitHub Release 保留。手动预检查或重试入口为 Actions → **Publish Edge extension**，操作和失败处理见 [store/edge/README.md](store/edge/README.md#后续版本通过-api-自动提交)。普通分支构建不会提交商店。

先提升拓展版本并提交、推送修改，再为该提交创建并推送新标签。例如下一版本升为 `1.6.3` 后：

```sh
git tag -a ext-v1.6.3 -m "浏览器拓展 1.6.3"
git push origin ext-v1.6.3
```

日常包从 Actions 对应运行的 Artifacts 下载，正式包从对应 `ext-v<version>` Release 下载。仅修改 `package.json` 的版本号或创建本地标签不会发布，必须推送标签；拓展标签应指向已提交的版本，未提交的工作区修改不会进入发行包。已发布标签不重复使用。

## 当前集成范围

### Edge 商店提交准备

个人开发者注册入口、商店文案、权限理由、审核测试说明和图片素材见 [store/edge/README.md](store/edge/README.md)，公开支持邮箱为 `xgblack@qq.com`，数据处理方式见 [PRIVACY.md](PRIVACY.md)。实际商店 CRX ID `jdhmkamdcopbfncobohjooccnkmfmepg` 已获客户端 1.2.1 授权，该客户端已公开发布；用户已确认拓展通过首次审核且可从商店安装。后续版本可使用 API 更新，真实网站接管效果仍按兼容客户端和商店安装版分别验证。

### 客户端与浏览器兼容

保留旧 `/add` 协议、Native Messaging host 名称和 Firefox 扩展 ID；上游名称与界面已替换为本项目的中文 Apple 风格界面，原始上游说明见 [README.md](README.md)。Firefox 保留可阻塞请求的原接管路径，下面的暂停与回执流程用于 Chrome/Edge MV3。

拓展界面直接复用项目已有的 [Apple Design](../.agents/skills/apple-design/SKILL.md)，入口见本目录 [AGENTS.md](AGENTS.md)。名称为“酷的下载器浏览器拓展”，文案使用简体中文；工具栏弹窗、三组设置页与两个网页内浮层共用系统明暗配色、字体与状态色，支持减弱动效、减弱透明度和高对比度。网页浮层通过 Shadow DOM 隔离，媒体文字作为纯文本呈现。设置页沿用现有配置字段，打开时不回写默认值，保存失败与连接测试结果在页面内反馈；本次改版不修改桌面端或下载接管协议。Open Artifact 设计稿位于本机用户目录 `~/OpenArtifact/artifacts/browser-extension-apple/`，产物标识为 `open-artifact://artifact/art_0mx7e6eqracce941ff1ee96ce`；运行界面以本目录源码和最新构建为准。

默认开启自动捕获、右键菜单、静默添加、自动开始和发送 Cookie，关闭划词弹窗；最小捕获大小为 500 KB，绕过快捷键为 `Backspace`，忽略网址与 API Key 为空，端口为 15151。默认捕获 32 种格式，完整列表以 `src/configs/Config.ts` 为准。预设用于新安装及缺失或无效的配置字段，升级不会覆盖已有用户设置。

Chrome/Edge 本地开发构建通过 manifest 的 `key` 固定身份，目录位置变化也使用同一 ID；Edge 商店构建会移除该字段：

```text
开发扩展 ID：gbaomafdcphbldkjfanldianmfbooiln
Edge 商店 CRX ID：jdhmkamdcopbfncobohjooccnkmfmepg
Native Messaging host：com.abdownloadmanager
```

这里只保存公钥。客户端 1.2.1 起生成的 `allowed_origins` 同时包含上游 ID、开发 ID 和上述 Edge 商店 CRX ID，Firefox 的 `allowed_extensions` 保持上游 ID。商店 ID 来自 Partner Center 分配的实际 CRX 身份，不能使用 Store ID 或 Product ID 代替；Edge 商店 ZIP 继续移除 `key`。

本地侧载前先退出旧客户端，再使用当前源码构建的 `.app` 启动；客户端启动后会更新浏览器的 Native Messaging 清单。随后在 `edge://extensions/` 或 `chrome://extensions/` 开启开发者模式，停用原 AB 扩展，加载 `BrowserExtension/dist/chrome/`，核对显示的 ID 与上面一致。仅构建 SwiftPM 裸可执行文件或继续运行旧版 `.app`，不会更新正式应用的授权清单。

## Chrome/Edge 的下载交接

扩展只从 `downloads.onCreated` 提交自动捕获的任务。`webRequest` 记录 GET 请求、完整重定向链和最终站点请求头；下载项可通过入口、中间地址或 `finalUrl` 对应这些记录。没有观察到 GET、其他扩展发起、已完成、手动暂停、黑名单和绕过快捷键命中的下载留在浏览器。

交接顺序为：保存接管记录与随机 `captureId`、设置恢复闹钟、暂停并确认浏览器下载、查询客户端能力、提交、收到持久化回执后取消浏览器下载。只移除已取消项目的下载历史，不调用 `removeFile` 删除用户文件。扩展后台重启从本地记录恢复；终态会清除记录，闹钟不会持续空转。

客户端的 `captureProtocolVersion: 1` 使用现有元数据库保存回执，并与静默暂存任务或用户确认添加的任务在同一事务提交。同一个 `captureId` 在 HTTP/Native Messaging 重试、应用重启和任务删除后均不会再次建任务；另一次主动点击产生新的 ID，允许重新下载同一地址。

回执丢失时，扩展调用 `capture-status` 并设置 `releaseIfMissing: true`。客户端已接收则继续取消浏览器项目；尚未接收则持久化 `released`，拒绝该 ID 后续迟到的提交，再按“客户端无响应时交给浏览器”的设置恢复原下载。无法确认时保持暂停、通知用户并重试，不能仅凭超时恢复。旧客户端不支持该协议时，在提交之前返回浏览器所有权，提示更新。

HTTP 接口见根目录 [REST-API.yml](../REST-API.yml)；Native Messaging 对应 action 为 `capabilities`、`capture`、`capture-status`，payload 与 HTTP 相同，沿用私有同用户通道。旧扩展和手动发送操作继续使用旧协议及桌面端原有短窗口去重。

## 本地验证

使用本轮构建的客户端，并在扩展管理页点击“重新加载”。`Connected` 只能证明基础连接正常，不能证明正在运行的旧客户端已支持新协议。已有用户自定义捕获格式不会被覆盖；下载 Claude 的 macOS 安装包前确认捕获格式包含 `dmg`。

行为测试覆盖重复事件、多跳重定向、HTTP/Native Messaging 重试、回执丢失、取消/恢复/存储失败和后台重启。Claude 风格重定向使用可控事件重放，不能等同于 Claude 官网真实下载验收；真实网站仍需用上述客户端与扩展组合完成一次下载检查。
