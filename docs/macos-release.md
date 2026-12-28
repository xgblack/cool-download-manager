# macOS 发布与更新

本项目的 macOS 更新链使用 Sparkle 2.9.6。应用本体和 Sparkle 组件使用 ad-hoc Apple Code Signing，更新 ZIP 和 appcast 使用 Sparkle Ed25519 签名。发行物固定为 Apple Silicon（arm64），不支持 Intel Mac。Sparkle 及其依赖的版权和许可文本会复制到应用包的 `Contents/Resources/Licenses`。由于当前没有 Developer ID，发布包不是经过 Apple 公证的安装包；手工 DMG 始终保留，作为更新失败或用户不接受自动更新时的回退路径。

## 版本约定

- 根目录的 `VERSION` 是唯一维护的版本文件。使用 `主版本.次版本.修订版本`，各段为无前导零的非负整数，写入 `CFBundleShortVersionString`。
- 递增、打包和发布脚本共用 [macos_version.py](../scripts/macos_version.py)，按 `主版本 × 10000 + 次版本 × 100 + 修订版本` 计算 `CFBundleVersion`。主版本使用自然位数。次版本和修订版本分别限于 0～99，越界时脚本报错，由维护者选择要升级的上一级版本。
- 例如 `1.2.2 → 10202`、`1.10.0 → 11000`、`9.99.99 → 99999`、`10.0.0 → 100000`。构建号须为有符号 64 位正整数。Sparkle 通过它判断更新顺序，同一版本重复打包会得到相同构建号。
- Git tag 使用 `v<产品版本>`，例如 `VERSION=1.0.5` 对应 `v1.0.5`。同一个 tag 和同一个发布资产不覆盖重用。
- 当前稳定 feed 不发布 beta/RC。若以后需要预发布，应增加独立 Sparkle channel 和独立 feed，不能让 GitHub `latest` 把预发布推送给稳定用户。
- Core Data schema、REST API 和 Native Messaging 协议版本独立维护，不用应用构建号代替。

### 升级版本

在仓库根目录刷新标签。默认递增修订版本，升级次版本或主版本时使用 `--part 2` 或 `--part 1`。如果已手动更新 `VERSION`，直接执行 `--check`，避免重复递增。

```sh
git fetch origin --tags
python3 .agents/skills/cooldm-bump-version/scripts/bump_version.py --dry-run
python3 .agents/skills/cooldm-bump-version/scripts/bump_version.py
python3 .agents/skills/cooldm-bump-version/scripts/bump_version.py --check
env -u CDM_VERSION ./scripts/package-macos.sh --zip --dmg
```

检查生成的应用、ZIP 和 DMG 中的版本与签名。确认无误后，将 `VERSION` 随代码提交，再对该提交创建对应的 `v<版本>` 标签。打包脚本自动写入并核对应用的 `Info.plist`，无需手改模板。GitHub Actions 是否成功以对应标签的实际运行结果为准。

从 `1.2.2` 起，发布检查从新标签的 `VERSION` 推算构建号。旧标签保留其 `BUILD_NUMBER` 原值，例如 `v1.2.1` 仍为 `1113`。没有这两项元数据的上游标签不参与比较。新版本和构建号都必须高于历史发布值，避免切换编号规则后把旧版误推给用户。

修改版本逻辑后，可单独运行 `python3 -B -m unittest discover -s scripts/tests -p 'test_macos_version.py'`。

## 密钥

Sparkle 的 Ed25519 私钥只存放在开发机钥匙串或 CI Secret，不进入 Git、app 包、appcast、日志和命令行参数。首次配置可在依赖构建完成后运行：

```sh
.build/XcodePackageData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys
```

把工具输出的公钥写入 `packaging/macos/Info.plist` 的 `SUPublicEDKey`。当前仓库已经写入对应公钥；不要把 `generate_keys -x` 导出的私钥文件提交到仓库。CI 使用名为 `SPARKLE_ED25519_PRIVATE_KEY` 的 GitHub Actions Secret，发布脚本只通过标准输入传给 `generate_appcast --ed-key-file -`。

如果更换 Ed25519 密钥，不能直接从新版本删除旧 key。应按 Sparkle 的 key rotation 流程发布包含新公钥的过渡版本，并确保过渡版本仍能被旧版本验证；密钥轮换前先在隔离的测试 Release 验证。

## 应用行为

打包应用在应用级启动回调中初始化 `SPUUpdater`，不依赖主窗口出现。`AppUpdateController` 和侧栏使用同一份更新状态：

- “设置 → 通用 → 软件更新”提供自动检查、检查间隔（6、12、24、48 小时或 7 天）和后台自动下载。默认开启两个开关、每 24 小时检查一次。设置编辑使用草稿，保存后生效；放弃修改不生效，恢复默认也需保存。
- `SUEnableAutomaticChecks=true` 与 `SUScheduledCheckInterval=86400` 只提供初始默认值，持久化及调度由 Sparkle 管理。启动时依据上次检查时间判断是否到期，不会每次启动都强制检查。网络从断开恢复时，只重试失败或已到期的检查。
- 关闭自动检查时停止后续后台检查、测速和换源重试；间隔与下载选项置灰但保留原值，手动检查仍可用。`SUAllowsAutomaticUpdates=true` 使下载偏好独立保留，应用自行限制只有自动检查与自动下载同时开启时才自动下载。关闭自动下载后只显示新版本提醒，由用户点击下载；已开始的下载和已准备的更新保留。
- `SUAutomaticallyUpdate=true`，默认允许后台下载、验签和准备安装。准备完成后侧栏底部显示“重启以更新”，用户点击后由 Sparkle 退出、安装并重新启动；普通工作期间不会强制重启。
- `SURequireSignedFeed=true`、`SUSignedFeedFailureExpirationInterval=0` 与 `SUVerifyUpdateBeforeExtraction=true`，要求签名 appcast，并在解压前验证 ZIP。第三方镜像故障不能使清单验签在一段时间后自动降级。
- 菜单、关于窗口和侧栏共享状态与操作。侧栏只展示新版本、下载准备进度和重启更新入口，检查、切换线路及失败状态仅在菜单与关于窗口展示；失败后菜单恢复为可点击的重试入口。手动检查没有新版本时显示结果，后台检查保持静默。安装授权等系统交互仍由 Sparkle 管理。
- 显示“正在下载更新”和“正在准备更新”时不提供重启动作。“重启以更新”仅由 Sparkle 的安装就绪回调触发，不能根据 ZIP 下载完成推断。
- 用户主动重启更新时，先在现有 UserDefaults 保存升级前活动下载的 ID；新构建启动后一次性恢复仍处于暂停状态的这些任务。普通退出及原本手动暂停的任务不受影响。恢复记录超过 24 小时、安装未成功或记录损坏时不自动启动任务。

SwiftPM/Xcode 的开发运行没有发布 `Info.plist` 中的 `SUFeedURL` 和公钥，因此不会启动 updater，也不会把开发构建误当成可更新版本。

自动检查只发生在应用运行期间，不创建 LaunchAgent、登录项或常驻后台服务。用户退出应用后不会由独立进程唤醒检查。

### 内置 GitHub 更新线路

应用内置 GitHub 官方原地址、`gh-proxy.com`、`ghfast.top` 和 `ghproxy.net`，用户无需配置代理。线路只作用于本项目的 GitHub Releases 更新资源，不修改普通下载任务或发布资产中的 URL。

到期或手动触发且测量已过期的检查先并发探测清单（最多两个请求同时进行，单份正文不超过 256 KiB）。各镜像返回的 appcast 必须使用应用公钥验证 Ed25519 签名，才能参与版本比较；优先较新的稳定构建，再比较清单响应耗时。错误、过旧或不可用的源保留在回退队列末尾，官方原地址始终保留。

只有发现新版本且允许自动下载，或用户明确点击下载后，才对该版本的固定 ZIP 地址探测最多前 256 KiB。关闭自动下载时，检查阶段只测量清单线路。必须返回匹配的 206/Content-Range，忽略 Range 的服务会立即停止读取；下载顺序按小样本吞吐单独排序。相同固定版本的下载测量缓存 6 小时，测量结果只保存在 UserDefaults，不发送遥测，也不构成镜像长期可用性承诺。

实际更新仍由 Sparkle 再次验证原始清单和完整 ZIP。取清单失败或 ZIP 下载/验证失败时，在上一更新会话结束后依次切换线路；各阶段的失败只向下一候选线路推进，不循环；下载重试会重新读取当前有效清单。用户取消、没有更新及本地安装权限错误不会触发换源。自动检查的排期仍由 Sparkle 管理，实际检查与下载统一走静默、可取消的用户驱动通道，显示真实字节进度并允许取消。真实用户意图单独记录，程序调用用户驱动通道不会变成用户手动检查，也不会绕过自动检查或自动下载开关。

正式清单请求每条线路最多等待 20 秒，一轮检查（含测速及换线）总计最多 120 秒；下载连续 30 秒没有数据或累计超过 30 分钟时取消并按剩余预算换线。超时会调用 Sparkle 的取消回调，取消清理超过 5 秒仍未完成时先退出忙碌状态，晚到的完成回调不会重新发起已结束的重试。换线在更新结束回调内同步衔接；框架调度暂时忙碌时保留待检查请求，待空闲后执行，不丢弃请求，也不依赖固定延时猜测空闲时机。

验证命令（完整 Xcode 环境）：

```sh
swift test --disable-sandbox --filter UpdateRoutingTests
# 显式联网验证真实公开清单；常规回归不依赖外部服务
COOLDM_LIVE_UPDATE_PROBE=1 swift test --disable-sandbox --filter UpdateRoutingTests/publishedSignedFeed
```

镜像选择和网络故障可以用注入传输的确定性测试验证；安装、退出和重启必须用旧/新两个发行包验收。本地单元测试和打包成功不代表已完成真实 GitHub Release 升级。

历史上没有集成 Sparkle 的版本无法凭空获得 updater。首次升级必须让用户先通过手工 DMG 安装一个带 Sparkle 的版本，之后才能使用应用内的自动检查和自动安装。

## 资产和托管

资产托管在 GitHub Releases（当前仓库为 `xgblack/cool-download-manager`）：

| 资产 | 用途 |
| --- | --- |
| `CoolDownloadManager-macOS-arm64.zip` | Sparkle enclosure，包含完整 `.app`，必须有 `sparkle:edSignature` |
| `CoolDownloadManager-macOS-arm64.dmg` | 用户手工下载、挂载并拖到“应用程序” |
| `appcast.xml` | Ed25519 签名的更新 feed |

应用内 feed 使用稳定地址：

```text
https://github.com/xgblack/cool-download-manager/releases/latest/download/appcast.xml
```

appcast 的 enclosure 使用不可变的 tag 地址，例如：

```text
https://github.com/xgblack/cool-download-manager/releases/download/v1.0.5/CoolDownloadManager-macOS-arm64.zip
```

DMG 不放入 appcast，因为它是人工拖拽安装介质；Sparkle 只消费 ZIP。稳定 appcast 每次只保留当前 Release 的一个 arm64 enclosure，旧版本的 ZIP/DMG 保留在各自不可变的 GitHub Release 中，但不合并进更新 feed。若未来改用其他托管，需要同步修改 `Info.plist`、发布脚本、CI 和更新路由的资源范围；代理前缀只改写清单已指定的请求地址，不根据版本号推测或拼接 ZIP 文件名。

## 本地构建和发布

只构建本地资产，不上传：

```sh
DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer" \
  ./scripts/package-macos.sh --zip --dmg
```

生成 appcast 并使用钥匙串中 `ed25519` 账户签名：

```sh
DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer" \
  ./scripts/publish-macos.sh
```

在 CI 或没有可交互钥匙串的环境中，注入 Secret（脚本不会打印 Secret）：

```sh
SPARKLE_ED25519_PRIVATE_KEY="$PRIVATE_KEY_SECRET" \
  ./scripts/publish-macos.sh
```

只有明确需要上传时才加 `--publish`。脚本的上传顺序固定为：

1. 构建应用、浏览器通信组件和命令行工具。
2. ad-hoc 签名 `.app`，生成 ZIP 和手工 DMG。
3. 对 ZIP 生成 enclosure Ed25519 签名，并生成签名 appcast。
4. 创建 draft GitHub Release。
5. 上传 ZIP 和 DMG。
6. 最后上传 `appcast.xml`，再把 Release 从 draft 发布。

`--publish` 要求本地和远端都已经存在对应 tag，并拒绝覆盖已有 Release；脚本传给 `gh release create` 的 `--verify-tag` 会阻止 GitHub 从默认分支偷偷创建 tag。发布完成时显式设置该 Release 为 Latest，确保稳定 `latest/download/appcast.xml` 指向刚发布的 feed。上传失败时 Release 保持 draft，稳定 URL 不会提前指向不完整资产。发布模式禁止 `--skip-build`，避免把旧的 Xcode 产物发布到新 tag。

本地试包可通过 `--version` 或 `CDM_VERSION` 指定产品版本，构建号随之计算。原有调用方应移除 `--build-number` 和 `CDM_BUILD_NUMBER`。正式发布时版本必须与提交的 `VERSION` 一致，历史比较仅排除本次发布标签。

发布门禁还包括：工作树必须干净、tag 必须解析到当前 `HEAD`、tag 必须严格匹配
`v<version>`，并且目标 GitHub Release 不能已经存在。脚本会先在本地完成构建、DMG、ZIP
签名和 appcast 验签，再创建 draft；不会用 `--clobber` 覆盖历史资产。发布后发现问题时，
不要移动或重用旧 tag，也不要覆盖历史 Release；Sparkle 的版本比较不会可靠地把用户降级。
需要回滚时，提交修复并发布更高的产品版本，例如从 `1.2.2` 升至 `1.2.3`，构建号随之升至 `10203`。

## CI 自动发布

`.github/workflows/release-macos.yml` 在推送 `v*` tag 或手工触发时运行，要求：

- runner 提供 Python 3、Xcode 27 和 macOS 27 SDK；
- 仓库 Secret `SPARKLE_ED25519_PRIVATE_KEY` 与 `SUPublicEDKey` 匹配；
- workflow 具有 `contents: write` 权限；
- 包签名、appcast 签名和包结构验证全部成功后才上传 Release。测试由独立工作流执行。

手工触发时必须在 `release_tag` 输入中选择已经推送的 `v<version>` tag；workflow 会检出该
tag，而不是使用触发页面所在的分支。`version`（如填写）必须与 tag 去掉 `v` 后的值完全一致，
否则直接失败。推送新版本时，建议使用 tag 事件触发，避免从未提交的分支发布。

首次正式发布前必须先创建一个私有/草稿测试 Release，验证从旧 ad-hoc 包到新 ad-hoc 包的下载、验签、退出安装和重启。没有成功发布至少一个包含 `appcast.xml` 的 Release 前，不能宣称线上自动更新已可用。

## 验证清单

本地发行包至少检查：

```sh
plutil -lint "dist/酷的下载管理器.app/Contents/Info.plist"
codesign --verify --deep --strict "dist/酷的下载管理器.app"
otool -L "dist/酷的下载管理器.app/Contents/MacOS/CoolDownloadManager"
xmllint --noout "dist/appcast.xml"
grep -F 'sparkle:edSignature=' "dist/appcast.xml"
grep -F '<!-- sparkle-signatures:' "dist/appcast.xml"
```

测试场景应覆盖：无新版本、签名 feed 被篡改、ZIP 签名被篡改、下载失败、旧 ad-hoc 包升级到新包、手工 DMG 安装回退。源码和本地包验证不能替代真实 GitHub Release、安装目录权限、退出重启和 Gatekeeper 行为验收。

也可以直接用 Sparkle 工具验签 ZIP 和 feed（下面的 `sign_update` 路径按本机依赖位置调整）：

```sh
SIGN_UPDATE=".build/XcodePackageData/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
ZIP="dist/CoolDownloadManager-macOS-arm64.zip"
SIG="$(xmllint --xpath 'string(/rss/channel/item/enclosure/@*[local-name()="edSignature"])' dist/appcast.xml)"
"$SIGN_UPDATE" --verify "$ZIP" "$SIG"
"$SIGN_UPDATE" --verify dist/appcast.xml
```

`--verify` 失败时应停止发布，不要把只通过 XML 语法检查的 feed 当成已签名 feed。

发行脚本固定生成 arm64 ZIP、DMG 和单条 appcast，不接受架构参数，避免同一 Release 出现不匹配的更新资产。

## ad-hoc 的边界

ad-hoc 签名能让 Sparkle 比较并验证同一更新密钥链上的包，但不提供 Developer ID 身份信誉或 Apple 公证。用户从网络下载 DMG/ZIP 时仍可能看到 Gatekeeper 警告；这不是 Sparkle 签名失败。当前产品应在发行说明中明确这一点，并把手工 DMG 作为可见回退。ad-hoc 包不启用 hardened runtime：它没有 Team ID，若开启 library validation，主程序会拒绝加载同样 ad-hoc 签名的 Sparkle framework。获得 Developer ID 后，可在不改变 Sparkle Ed25519 feed 的前提下，把 `CDM_SIGNING_IDENTITY` 切换为 Developer ID，重新签名所有嵌套组件并增加公证/Staple 步骤。
