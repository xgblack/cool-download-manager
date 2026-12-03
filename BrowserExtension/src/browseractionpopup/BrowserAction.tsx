// Modified for CoolDownloadManager: Chinese Apple-style popup, retaining the existing controls and connection command.
import React, { useEffect, useState } from "react";
import "~/assets/css/styles.css";
import browser from "webextension-polyfill";
import { sendMessage } from "webext-bridge/popup";
import {
    Brand,
    ConnectionStatus,
    Icon,
    ToggleRow,
    useExtensionConfig,
    withConnectionTimeout,
} from "~/components/ExtensionUi";
import { DefinedCommands } from "~/message/Commands";
import { defineExtensionEntry } from "~/utils/DefineExtensionEntry";
import { createRoot } from "react-dom/client";
import BrowserActionEntryType from "~/utils/EntryPointTypes/BrowserAction/BrowserActionEntryType";

export function BrowserActionUi() {
    const { config, save, saveState } = useExtensionConfig();
    const [connected, setConnected] = useState<boolean | null>(null);
    const [openError, setOpenError] = useState(false);
    useEffect(() => {
        let active = true;
        withConnectionTimeout(sendMessage(DefinedCommands.IS_APP_REACHABLE, undefined, "background"))
            .then((value) => {
                if (active) setConnected(value === true);
            })
            .catch(() => {
                if (active) setConnected(false);
            });
        return () => {
            active = false;
        };
    }, []);
    const summary =
        connected === false
            ? "请先启动酷的下载管理器，并在客户端开启浏览器集成。"
            : !config.autoCaptureLinks
              ? "自动捕获已关闭，仍可使用网页入口或右键菜单发送下载。"
              : !config.silentAddDownload
                ? "捕获后会在客户端显示确认窗口，由你确认添加。"
                : config.silentStartDownload
                  ? "捕获后直接添加，并按客户端设置开始下载。"
                  : "捕获后直接添加到下载列表，等待你在客户端开始下载。";
    return (
        <main className="cdm-popup">
            <header>
                <Brand />
            </header>
            <ConnectionStatus connected={connected} />
            <div className="cdm-popup-controls">
                <ToggleRow
                    title="自动捕获下载"
                    description="将符合规则的下载交给客户端下载"
                    checked={config.autoCaptureLinks}
                    onChange={(value) => {
                        void save("autoCaptureLinks", value);
                    }}
                />
                <ToggleRow
                    title="网页下载入口"
                    description="选中链接或发现媒体时显示下载入口"
                    checked={config.popupEnabled}
                    onChange={(value) => {
                        void save("popupEnabled", value);
                    }}
                />
                <ToggleRow
                    title="静默添加"
                    description="不弹出确认窗口，直接添加到下载列表"
                    checked={config.silentAddDownload}
                    onChange={(value) => {
                        void save("silentAddDownload", value);
                    }}
                />
            </div>
            <div className="cdm-note cdm-popup-summary" aria-live="polite">
                <Icon name="info" />
                <span>{summary}</span>
            </div>
            {(saveState === "error" || openError) && (
                <p className="cdm-status cdm-popup-error" role="alert" data-state="error">
                    {openError ? "无法打开设置，请关闭弹窗后重试。" : "设置未能保存，请重试刚才的操作。"}
                </p>
            )}
            <button
                type="button"
                className="cdm-popup-settings"
                onClick={() => {
                    browser.runtime.openOptionsPage().catch(() => setOpenError(true));
                }}
            >
                <span>
                    <Icon name="settings" />
                    更多设置
                </span>
                <Icon name="chevron" />
            </button>
        </main>
    );
}

export default defineExtensionEntry()
    .withType(BrowserActionEntryType)
    .withInit(async () => {
        createRoot(document.getElementById("app")!).render(<BrowserActionUi />);
    });
