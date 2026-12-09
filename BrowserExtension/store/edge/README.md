# Edge Add-ons 提交材料

适用于“酷的下载器浏览器拓展”。当前商品已通过首次审核，用户已确认可从商店安装。按用户选择，以**个人开发者**注册，公开支持邮箱使用 **xgblack@qq.com**。本目录保存文案和素材；后续版本通过下方 API 工作流提交审核。

## 注册入口

https://partner.microsoft.com/dashboard/microsoftedge/public/login

使用 Microsoft 个人账户（MSA）登录并加入 Microsoft Edge 开发者计划，选择 Individual（个人），如实填写所在国家/地区、发布者名称和个人信息。Edge 开发者计划不收取注册费；工作或学校账户不能直接用来注册该计划。支持邮箱可与后台登录账户不同。

注册时提供的发布者名称、网站和支持联系方式会公开显示。国家/地区与账号类型需按真实情况选择；不要因为支持邮箱使用自有域名就登记为公司主体。

## 本地材料

| 文件 | 用途 |
| --- | --- |
| [listing-zh-CN.md](listing-zh-CN.md) | 名称、简短说明、详细说明、搜索词、版本说明、截图描述。 |
| [listing-en-US.md](listing-en-US.md) | 后台检测到英文语言时可用的英文商店说明，明确产品界面使用简体中文。 |
| [privacy-form.md](privacy-form.md) | 单一用途、每项权限、远程代码和数据使用表单的填写依据。 |
| [PRIVACY.md](../../PRIVACY.md) | 对用户公开的隐私政策；需先公开发布，再填写其 URL。 |
| [reviewer-notes-en.md](reviewer-notes-en.md) | 可粘贴至审核备注的客户端依赖、安装和测试步骤。 |
| `assets/store-icon-300.png` | 商店标志，300 × 300 PNG，沿用当前产品图标。 |
| `assets/01-capture-light.png` | 自动捕获设置，浅色，1280 × 800 PNG。 |
| `assets/02-behavior-dark.png` | 下载行为设置，深色，1280 × 800 PNG。 |
| `assets/03-connection-light.png` | 客户端连接设置，浅色，1280 × 800 PNG。 |

截图使用当前 React 组件和默认配置，在隔离预览中代替浏览器 API 渲染；连接测试返回未连接。截图不修改产品控件或虚构成功连接，不包含用户浏览数据、Cookie 或密钥。它们用于展示界面，不能证明商店安装包与客户端已完成联调。

提交使用独立的 Edge 商店 ZIP，**不上传本地开发用的 Chrome ZIP 或 Firefox ZIP**。从仓库根目录打包：

```sh
npm --prefix BrowserExtension run pack:edge
```

产物是 `BrowserExtension/dist/edge.zip`，对应构建目录为 `BrowserExtension/dist/edge/`。该构建使用 `edge-store` 模式，移除固定本地开发身份的 `key` 字段；Edge 商店拒绝包含该字段的包。`pack:chrome` 仍保留开发公钥，供 Chrome / Edge 开发者模式加载，不能直接上传 Edge 商店。

上传前确认 ZIP 根目录直接包含 `manifest.json`，版本为 `1.6.2`，没有 `key` 字段，并包含 `LICENSE`。截图、支持文案和隐私政策不需要打入扩展包；隐私政策需要放在可公开访问的网页。

## 后台填写顺序

1. 创建新的 Microsoft Edge 拓展商品，上传 `edge.zip`，从包中识别名称和版本。若之前的包因 `key` 字段被拒绝，点击 Replace，选择重新生成的商店包。
2. 首轮建议选择 **Hidden（隐藏）** 可见性，用商店链接完成安装验证，再根据发行安排公开。隐藏商品同样需要审核。
3. 属性中填写实际个人发布者名称、项目网站 `https://github.com/xgblack/cool-download-manager`，支持邮箱填写 `xgblack@qq.com`。分类可选择后台实际提供的“生产力 / Productivity”或最接近的实用工具分类。
4. 依据 `privacy-form.md` 填单一用途、权限理由及数据使用，远程代码选择“否”。不要因为数据主要留在本机而漏报 URL、Cookie、身份验证信息和网页数据的访问或传输。
5. 添加“简体中文”商品说明，使用 `listing-zh-CN.md` 中的各段；上传一个商店图标和三张截图。包中也有 `_locales/en`，当前它是中文兼容文本；若后台检测到英文语言，使用 `listing-en-US.md`，并按后台要求复制图标和截图，不宣称产品具有英文界面。
6. 在审核备注中填写 `reviewer-notes-en.md` 的安装和测试说明。明确配套客户端只支持 **Apple Silicon、macOS 26+**，不要求审核员在 Windows 上完成客户端联调。
7. 保存草稿，完成下一节的客户端身份适配、公开链接和实机验证后，再提交审核。

## 后续版本通过 API 自动提交

使用微软官方 Publish API v1.1，适用于已经上架的商品。它可以上传新包、查询上传处理结果、提交审核及查询提交操作结果；首次上架、详细介绍、截图和隐私表单仍在 Partner Center 操作。商店名称来自新包的 `manifest.json.name`，可随版本更新；改名仍要同步代码中的工具栏和界面标题。

### 一次性配置

1. 将新增工作流和提交脚本提交、推送到仓库默认分支。手动运行按钮要求 `publish-edge-extension.yml` 存在于默认分支；后续标签也必须指向包含这套流程的提交。
2. 在 Partner Center 的 Microsoft Edge → **Publish API** 启用新体验（v1.1），点击 **Create API credentials**。保存 Client ID 和 API Key，留意显示的到期日；不要把密钥提交到仓库或发到聊天中。
3. GitHub 仓库 → **Settings → Secrets and variables → Actions**，按下表添加配置。Client ID 与 API Key 放在 **Secrets**，Product ID 放在 **Variables**。

| 名称 | 类型 | 内容 |
| --- | --- | --- |
| `EDGE_CLIENT_ID` | Repository secret | Publish API 页面生成的 Client ID。 |
| `EDGE_API_KEY` | Repository secret | 同页生成的 API Key；到期后更新此 Secret。 |
| `EDGE_PRODUCT_ID` | Repository variable | `16eb371a-f6d5-4792-8be6-83e973505394`。这是当前商品 GUID，不是 CRX ID 或 Store ID。 |

GitHub 自带的 `GITHUB_TOKEN` 只负责读取本仓库已发布的安装包，不需要额外创建 GitHub PAT。Edge 商店凭据仅传给商店提交任务，分支构建与 PR 不接收这些凭据。

### 日常发版

修改拓展后，提升 `BrowserExtension/package.json` 和 `package-lock.json` 两处根版本（包含 `packages[""].version`），如 `1.6.2 → 1.6.3`。提交、推送代码后，为该提交创建并推送 `ext-v1.6.3` 标签。

**Browser extension build** 将生成三个 ZIP、创建非 Latest 的 GitHub Release，再调用 **Publish Edge extension** 下载已发布的同一份 Edge ZIP 并提交审核。不重新打包，不影响客户端的 `v<version>` 发布与 Sparkle 更新。测试仍由独立工作流运行，不作为打包或商店提交的依赖。

`reviewer-notes-en.md` 是直接发送给审核员的内容，必须非空且少于 2000 字符。当前备注包含兼容客户端的公开下载地址和测试步骤；客户端依赖或测试方式变化时同步更新。不要把本 README 或完整说明手册作为 API 备注提交。

### 手动预检查与重试

Actions → **Publish Edge extension** → **Run workflow**：

- `release_tag`：填写已有 GitHub Release 的拓展标签，例如 `ext-v1.6.3`。
- `dry_run`：默认勾选，只下载该版本的 Edge ZIP，检查根 manifest、版本、MV3、开发公钥和审核备注，不调用微软 API，也不要求配置微软凭据。正式提交时取消勾选。

手动入口不创建或覆盖 GitHub Release。若自动流程仅商店任务失败，先确认后台状态，再使用此入口重试；不要重新运行已经成功创建 Release 的任务。

历史 `ext-v1.6.2` GitHub Release 只有 Chrome 和 Firefox ZIP，缺少 Edge 商店 ZIP，不能用于此入口；已上架的 1.6.2 也不应再次提交。下一版使用包含 Edge ZIP 的新 Release，例如 `ext-v1.6.3`。

同一商品的商店任务串行执行。API 返回 `InProgressSubmission` 表示已有版本正在审核，流程明确失败，不取消当前审核；待其结束并核对新版本号后再提交。后台编辑的未发布商店资料也属于当前草稿，提交前应确认这些资料是本次计划发布的内容。

接口返回 `202` 仅表示已接收请求，脚本继续查询对应操作；只有安装包处理成功后才提交审核。最终显示“已提交审核”，不能据此判断审核已通过或已上架。完整审核和公开上架结果在 Partner Center 查看。

遇到凭据失效，更新 Secrets；遇到网络中断、缺少操作 ID 或超时，操作可能已被微软接收，应先在后台确认，不能直接反复重试。工作流摘要会显示失败原因或成功提交的操作 ID，不打印 API Key。

本地只检查已有产物：

```sh
python3 -B scripts/publish-edge-extension.py \
  --package BrowserExtension/dist/edge.zip \
  --version 1.6.2 \
  --notes BrowserExtension/store/edge/reviewer-notes-en.md \
  --dry-run
```

## 配套客户端与公开材料

**商店拓展 ID 与客户端下载适配。** 实际 Edge 商店 CRX ID 为 `jdhmkamdcopbfncobohjooccnkmfmepg`，已发布的客户端 1.2.1 将其加入 `Sources/CoolDownloadIntegration/ManifestInstaller.swift` 的 Native Messaging `allowed_origins`，并保留开发身份和上游兼容身份。打包应用启动后会刷新 Edge 正式版和 Beta 等浏览器清单。`reviewer-notes-en.md` 已包含该客户端的公开安装包链接。固定开发 ID `gbaomafdcphbldkjfanldianmfbooiln`、Store ID 和 Product ID 均不能代替 CRX ID。若通过本地 HTTP 联调，需要显式确认端口、密钥及实际下载行为，不能用该结果冒充 Native Messaging 已适配。

**隐私政策公开访问。** 商店使用以下政策地址，变更隐私行为时同步更新，提交前确认公开可访问：

https://github.com/xgblack/cool-download-manager/blob/develop/BrowserExtension/PRIVACY.md

**实机与邮箱验证。** 确认 `xgblack@qq.com` 可正常收信；使用商店实际安装身份和匹配客户端，验证连接、一次正常接管、一次关闭捕获或绕过，以及客户端未接收时的处理。尤其要核对 DMG 捕获、任务是否开始和浏览器侧结果，不能只检查 Connected。将审核备注中的客户端版本和链接更新为真正支持该商店 ID 的发行版。

## 微软官方依据

核对日期：2026-12-04。后台字段以当前实际表单为准。

- [注册开发者账户](https://learn.microsoft.com/en-us/microsoft-edge/extensions/publish/create-dev-account)
- [发布 Edge 拓展](https://learn.microsoft.com/en-us/microsoft-edge/extensions/publish/publish-extension)：详细说明 250–10,000 字符；图标推荐 300 × 300、至少 128 × 128；最多 6 张截图，尺寸 640 × 480 或 1280 × 800；支持网址或支持邮箱。
- [开发者政策](https://learn.microsoft.com/en-us/legal/microsoft-edge/extensions/developer-policies)
- [Native Messaging](https://learn.microsoft.com/en-us/microsoft-edge/extensions/developer-guide/native-messaging)
- [Chrome 拓展移植到 Edge](https://learn.microsoft.com/en-us/microsoft-edge/extensions/developer-guide/port-chrome-extension)
- [通过 API 更新拓展](https://learn.microsoft.com/en-us/microsoft-edge/extensions/update/api/using-addons-api)
- [发布 API 参考与错误码](https://learn.microsoft.com/en-us/microsoft-edge/extensions/update/api/addons-api-reference)
