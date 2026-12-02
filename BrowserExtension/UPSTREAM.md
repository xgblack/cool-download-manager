# 上游来源与本仓库构建

本目录以普通子目录纳入当前 Git 仓库，基于 AB Download Manager Browser Integration 定制，独立于根目录的 SwiftPM 工程构建。

- 上游仓库：https://github.com/amir1376/ab-download-manager-browser-integration
- 导入提交：`bf6811dd8a3ee2b47b94d70e13c2c7e70be7be05`
- 上游扩展版本：`1.5.2`
- 许可证：保留上游 [Apache 2.0 LICENSE](LICENSE) 及原有声明。
- 本仓库差异：新增本说明、根 README 构建入口和独立 CI；`src/manifest/manifest.chrome.ts` 增加固定开发公钥，下载接管与通信逻辑沿用上游。

后续同步先比较上述提交与目标上游提交，再将相关变更合入本目录；不要覆盖本项目已有的定制修改。同步后更新来源提交及差异说明。

## 构建

使用 Node.js 24（与本仓库扩展 CI 一致）。从仓库根目录运行：

```sh
npm --prefix BrowserExtension ci
npm --prefix BrowserExtension run build:chrome
npm --prefix BrowserExtension run build:firefox
```

产物分别位于 `BrowserExtension/dist/chrome/` 和 `BrowserExtension/dist/firefox/`，每个目录均包含自己的 `manifest.json`。依赖目录 `node_modules/` 和构建产物 `dist/` 由上游 `.gitignore` 排除。

`.github/workflows/build-browser-extension.yml` 仅负责安装锁定依赖并构建两个浏览器版本，与 Swift 测试和 macOS 发行工作流独立。上游当前没有 `test` 脚本，构建检查不代表下载行为测试通过。扩展版本由本目录的 `package.json` 管理，客户端继续使用根目录的 `VERSION` 和 `BUILD_NUMBER`。

## 当前集成范围

当前保留上游名称、界面、下载接管逻辑、HTTP 协议、Native Messaging host 名称和 Firefox 扩展 ID；原始使用说明见 [README.md](README.md)。

Chrome/Edge 构建通过 manifest 的 `key` 固定本地开发身份，目录位置变化也使用同一 ID：

```text
开发扩展 ID：gbaomafdcphbldkjfanldianmfbooiln
Native Messaging host：com.abdownloadmanager
```

这里只保存公钥。Swift 客户端生成的 `allowed_origins` 同时包含上游 ID 和这个开发 ID，Firefox 的 `allowed_extensions` 保持上游 ID。商店发布时应根据商店分配的实际身份另行适配。

本地侧载前先退出旧客户端，再使用当前源码构建的 `.app` 启动；客户端启动后会更新浏览器的 Native Messaging 清单。随后在 `edge://extensions/` 或 `chrome://extensions/` 开启开发者模式，停用原 AB 扩展，加载 `BrowserExtension/dist/chrome/`，核对显示的 ID 与上面一致。仅构建 SwiftPM 裸可执行文件或继续运行旧版 `.app`，不会更新正式应用的授权清单。

固定身份和加入允许名单不代表浏览器端到端连接已通过；真实侧载连接仍需验证。Claude 重复下载的接管逻辑尚未修改。
