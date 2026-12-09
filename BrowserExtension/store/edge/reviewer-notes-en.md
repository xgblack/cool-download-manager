No test account, credentials, or subscription is required.

This extension requires the Cool Download Manager desktop application on an Apple Silicon Mac running macOS 26 or later. No companion client is available for Windows, Linux, or Intel Macs. The extension interface is in Simplified Chinese.

Compatible client: 1.2.1 (build 1113) or later.
Client download:
https://github.com/xgblack/cool-download-manager/releases/download/v1.2.1/CoolDownloadManager-macOS-arm64.dmg

Install and start the client before testing. Starting the packaged application registers the Native Messaging host. Client 1.2.1 authorizes Edge CRX ID jdhmkamdcopbfncobohjooccnkmfmepg. Native Messaging requires no manual API key.

Test steps:
1. Install the extension in Edge on the same Mac. Disable other download-capture extensions during testing.
2. Open the popup and check the client connection. Connection alone does not prove a download has started.
3. With automatic capture enabled, click a public HTTPS ZIP, PDF, or DMG link larger than 500 KB. Defaults silently add and start the task. Confirm one task appears in the client and its progress advances. The browser item is canceled only after the client accepts the handoff.
4. Test a redirect to the public file; it should transfer once.
5. Disable capture, or hold Backspace while clicking: the download should stay in the browser.
6. With the client unavailable, confirmed non-acceptance returns the download to the browser. Uncertain ownership leaves it paused pending recovery.

No developer-operated telemetry or advertising service is used. Please test desktop integration on the supported Mac platform.
