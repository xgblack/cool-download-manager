# 浏览器拓展

本文件仅适用于 `BrowserExtension/` 及其子目录。

- 修改拓展的工具栏弹窗、设置页、网页内浮层及其公共样式前，先阅读项目已有的 [Apple Design](../.agents/skills/apple-design/SKILL.md)。与桌面端共享设计方向，具体度量、状态色和材质层级参考 [DownloadVisualStyle.swift](../Sources/CoolDownloadManager/Features/Shared/DownloadVisualStyle.swift) 与 [LiquidGlassSupport.swift](../Sources/CoolDownloadManager/Features/Shared/LiquidGlassSupport.swift)，不另建一套拓展设计规范。
- 拓展名称使用“酷的下载器浏览器拓展”，界面文案使用简体中文。系统字体、语义颜色、克制的材质与明确的操作层级保持和下载器一致；浅色、深色及减弱动效均须可读可用。
- 本规范不适用于 `Sources/` 下的 SwiftUI/AppKit 桌面客户端、原生下载进度窗口或安装程序；不要据此修改它们的设计。
- 将颜色、字体、间距、圆角和动效集中到拓展自己的样式变量及主题配置；网页内浮层须隔离样式，避免影响宿主网页。
- 设计改版沿用已有下载能力与配置字段，不新增功能。连接成功、任务已添加和下载已开始是不同状态，文案须表达实际结果；不能仅为简化界面而改变下载接管协议或用户设置。
