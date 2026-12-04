# Edge Add-ons 提交材料

适用于“酷的下载器浏览器拓展” **1.6.2**。按用户选择，以**个人开发者**注册，公开支持邮箱使用 **xgblack@qq.com**。本目录是提交所需的文案和素材，不会自动注册账号或提交审核。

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

## 账号创建后才能完成的事项

**商店拓展 ID 与客户端下载适配。** 实际 Edge 商店 CRX ID 为 `jdhmkamdcopbfncobohjooccnkmfmepg`，客户端 1.2.1 源码已将其加入 `Sources/CoolDownloadIntegration/ManifestInstaller.swift` 的 Native Messaging `allowed_origins`，并保留开发身份和上游兼容身份。打包应用启动后会刷新 Edge 正式版和 Beta 等浏览器清单。客户端公开发布仍需完成；提交审核前在 `reviewer-notes-en.md` 填入实际可下载、包含该授权的客户端发行链接。固定开发 ID `gbaomafdcphbldkjfanldianmfbooiln`、Store ID 和 Product ID 均不能代替 CRX ID。若通过本地 HTTP 联调，需要显式确认端口、密钥及实际下载行为，不能用该结果冒充 Native Messaging 已适配。

**隐私政策公开访问。** 本次文件提交、推送后，计划使用：

https://github.com/xgblack/cool-download-manager/blob/develop/BrowserExtension/PRIVACY.md

这不是当前已经发布的网页。提交审核前必须在未登录窗口打开验证，若尚未推送就先保留草稿。

**实机与邮箱验证。** 确认 `xgblack@qq.com` 可正常收信；使用商店实际安装身份和匹配客户端，验证连接、一次正常接管、一次关闭捕获或绕过，以及客户端未接收时的处理。尤其要核对 DMG 捕获、任务是否开始和浏览器侧结果，不能只检查 Connected。将审核备注中的客户端版本和链接更新为真正支持该商店 ID 的发行版。

## 微软官方依据

核对日期：2026-12-04。后台字段以当前实际表单为准。

- [注册开发者账户](https://learn.microsoft.com/en-us/microsoft-edge/extensions/publish/create-dev-account)
- [发布 Edge 拓展](https://learn.microsoft.com/en-us/microsoft-edge/extensions/publish/publish-extension)：详细说明 250–10,000 字符；图标推荐 300 × 300、至少 128 × 128；最多 6 张截图，尺寸 640 × 480 或 1280 × 800；支持网址或支持邮箱。
- [开发者政策](https://learn.microsoft.com/en-us/legal/microsoft-edge/extensions/developer-policies)
- [Native Messaging](https://learn.microsoft.com/en-us/microsoft-edge/extensions/developer-guide/native-messaging)
- [Chrome 拓展移植到 Edge](https://learn.microsoft.com/en-us/microsoft-edge/extensions/developer-guide/port-chrome-extension)
