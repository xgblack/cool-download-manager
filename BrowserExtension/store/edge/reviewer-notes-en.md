# Certification testing notes

Product: 酷的下载器浏览器拓展 (Cool Download Manager browser extension)
Extension version: 1.6.2
Developer type: Individual
Support: xgblack@qq.com

## Companion application and supported platform

This extension sends downloads to a separately installed local application. The current companion application supports **Apple Silicon Macs running macOS 26 or later**. There is currently no companion client for Windows, Linux, or Intel Macs. The extension's listing discloses this dependency. Please test the integration on the supported platform.

Application releases and source:
https://github.com/xgblack/cool-download-manager/releases

Current client release when these notes were prepared (December 4, 2026):
https://github.com/xgblack/cool-download-manager/releases/tag/v1.2.0

DMG for that release:
https://github.com/xgblack/cool-download-manager/releases/download/v1.2.0/CoolDownloadManager-macOS-arm64.dmg

If a newer client is supplied with the submission, use its release URL instead. The client used for Native Messaging testing must authorize the **actual Edge Add-ons extension ID**. An unpacked development ID is not evidence that the store-installed extension is authorized. Before submitting, the developer must complete this binding and update these notes with the compatible client release if required.

No extension account, paid subscription, special reviewer login, or remote backend account is required. A website may independently require an account to download its protected resources; the basic test below uses a public file.

## Installation and connection

1. Install and start the compatible companion application. Enable browser integration in its settings. Starting the packaged application installs or refreshes the local Native Messaging host registration.
2. Install the submitted Edge extension on the same Mac. Keep only one download-capture extension enabled during the test.
3. Open the toolbar popup. “客户端已连接” means that the client is reachable. It does not, by itself, prove that any download has been accepted or started.
4. Open “更多设置” (More settings), then “客户端连接” (Client connection). “原生通信” shows Native Messaging status. The optional local HTTP connection uses port 15151 by default; if testing it, enable HTTP integration in the client and match its port and API key. It sends requests only to localhost. Local HTTP is not TLS encrypted.

## Automatic download capture

1. In “自动捕获”, leave “自动捕获下载” enabled. Choose a trusted public HTTPS link to a non-sensitive ZIP, PDF, DMG, or another configured type, **larger than 500 KB**. Do not use browser-internal pages or an extension-generated download for this test.
2. Click the link once, without holding Backspace. Default settings are silent add and automatic start. Confirm that a single corresponding task appears in the desktop client and that its state/progress advances when the server is available.
3. The extension first pauses the browser item, submits a durable handoff, and cancels that browser item only after the client's acceptance is confirmed. Check both browser and client results; a connection indicator alone is insufficient.
4. Test one ordinary HTTP redirect to the same test file. The download should still be associated with its request and transferred once. Do not treat this as a guarantee that every site's protected or transient links can be downloaded.

## User controls and failure behavior

- Disable “自动捕获下载”, then click the public link again: it should stay in the browser. Re-enable capture afterwards.
- Hold the configured bypass shortcut (Backspace by default) while clicking: that attempt should stay in the browser. A file below the size threshold or on an excluded website should also remain in the browser.
- Turn off “静默添加” in “下载行为”: a captured file requires confirmation in the client instead of immediately adding and starting silently. Restore defaults after testing.
- With the client unavailable, test a new download. Once non-acceptance has been confirmed, default settings return the item to the browser. If ownership cannot be confirmed, the item remains paused and recovery checks continue; do not manually resume both sides simultaneously.
- The right-click menu can send links or selected links. “网页下载入口” (in-page download UI) is **off by default**. Enable it under “自动捕获” → “网页与菜单” before testing the floating selection/media interface on a normal website.
- Under “客户端连接”, turn off “转交 Cookie 和请求头” to prevent subsequent submissions from carrying those fields. Public downloads should still be testable. Protected downloads may fail without this context.

## Data processing and executable code

The extension observes web requests and processes source URLs, redirect chains, filenames, originating pages, selected links, and supported media metadata. When enabled, it passes matching cookies and request headers to the local companion. Settings and pending handoff journals are stored in the extension's local storage; pending journals may contain URLs and headers until resolution. Accepted tasks are retained by the desktop application.

There is no developer-operated telemetry/advertising service. The companion accesses the selected file servers, and the extension may fetch source-site media playlists. All extension executable code is bundled in the package; no remotely hosted executable code is used.

Privacy policy: use the publicly reachable URL entered in the submission's Privacy Policy URL field.

The supplied screenshots render the current React settings UI with default configuration and isolated browser-API fixtures. They do not show a simulated successful desktop connection and do not establish real Edge or companion integration test results.
