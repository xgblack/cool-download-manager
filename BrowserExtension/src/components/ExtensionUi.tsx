// Modified for CoolDownloadManager: shared presentational controls and persisted settings lifecycle.
import browser from "webextension-polyfill";
import React, { useEffect, useId, useRef, useState } from "react";
import * as Configs from "~/configs/Config";
import { Config } from "~/configs/Config";

export type IconName =
    | "capture"
    | "download"
    | "connection"
    | "settings"
    | "chevron"
    | "external"
    | "info"
    | "check"
    | "shield";
const paths: Record<IconName, string> = {
    capture:
        "M8 3H5a2 2 0 0 0-2 2v3m13-5h3a2 2 0 0 1 2 2v3M3 16v3a2 2 0 0 0 2 2h3m8 0h3a2 2 0 0 0 2-2v-3M9 9h6v6H9Z",
    download: "M12 3v12m-5-5 5 5 5-5M4 16v4a1 1 0 0 0 1 1h14a1 1 0 0 0 1-1v-4",
    connection: "M8 2v5m8-5v5M5 7h14v3a7 7 0 0 1-7 7v5m-5-15v3a5 5 0 0 0 5 5",
    settings:
        "M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8ZM10 3h4l.7 2.1 1.8 1 2.2-.4 2 3.5-1.5 1.7v2.2l1.5 1.7-2 3.5-2.2-.4-1.8 1L14 22h-4l-.7-2.1-1.8-1-2.2.4-2-3.5 1.5-1.7V12L3.3 10.3l2-3.5 2.2.4 1.8-1L10 3Z",
    chevron: "m9 6 6 6-6 6",
    external: "M14 3h7v7m0-7L10 14M10 4H4v16h16v-6",
    info: "M12 11v6m0-10v.01M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20Z",
    check: "m5 12 4 4L19 6",
    shield: "m12 2 8 3v6c0 6-8 11-8 11S4 17 4 11V5l8-3Zm-4 9 3 3 5-6",
};
export function Icon({ name, className = "" }: { name: IconName; className?: string }) {
    return (
        <svg
            className={`cdm-icon ${className}`}
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.65"
            strokeLinecap="round"
            strokeLinejoin="round"
            aria-hidden="true"
        >
            <path d={paths[name]} />
        </svg>
    );
}
export function Brand({ compact = false }: { compact?: boolean }) {
    return (
        <div className="cdm-brand">
            <img src={browser.runtime.getURL("icons/app-logo.svg")} alt="" width="36" height="36" />
            <div>
                <div className="cdm-brand-title">{compact ? "酷的下载器" : "酷的下载器浏览器拓展"}</div>
                <p className="cdm-brand-subtitle">{compact ? "浏览器拓展" : "与酷的下载管理器协同工作"}</p>
            </div>
        </div>
    );
}
export function ToggleRow({
    title,
    description,
    checked,
    onChange,
    disabled = false,
}: {
    title: string;
    description: string;
    checked: boolean;
    onChange: (value: boolean) => void;
    disabled?: boolean;
}) {
    const id = useId();
    return (
        <div className="cdm-row" data-disabled={disabled}>
            <div className="cdm-row-text">
                <span className="cdm-row-title" id={`${id}-label`}>
                    {title}
                </span>
                <p className="cdm-row-description" id={`${id}-help`}>
                    {description}
                </p>
            </div>
            <button
                type="button"
                className="cdm-switch"
                role="switch"
                aria-checked={checked}
                aria-labelledby={`${id}-label`}
                aria-describedby={`${id}-help`}
                disabled={disabled}
                onClick={() => onChange(!checked)}
            >
                <span className="cdm-switch-track">
                    <span className="cdm-switch-thumb" />
                </span>
            </button>
        </div>
    );
}
export function ConnectionStatus({ connected }: { connected: boolean | null }) {
    return (
        <div
            className="cdm-connection"
            role="status"
            data-state={connected === null ? "checking" : connected ? "connected" : "offline"}
        >
            <span className="cdm-dot" />
            <span>{connected === null ? "正在检查连接" : connected ? "客户端已连接" : "客户端未连接"}</span>
            <span className="cdm-connection-hint">
                {connected === null ? "请稍候" : connected ? "可以接收下载" : "请启动下载器"}
            </span>
        </div>
    );
}

/** Connection checks must settle even when the extension background stops replying. */
export function withConnectionTimeout<T>(request: Promise<T>): Promise<T> {
    return new Promise((resolve, reject) => {
        const timeout = setTimeout(() => reject(new Error("客户端连接检查超时")), 6000);
        request.then(resolve, reject).finally(() => clearTimeout(timeout));
    });
}

/** Read existing configuration without writing defaults on mount. All writes use the existing storage contract. */
export function useExtensionConfig() {
    const [config, setConfig] = useState(Configs.getLatestConfig);
    const [saveState, setSaveState] = useState<"idle" | "saving" | "saved" | "error">("idle");
    const queue = useRef(Promise.resolve());
    const revision = useRef(0);
    const failedKeys = useRef(new Set<keyof Config>());
    useEffect(() => {
        const subscription = Configs.getOnChanged().subscribe(setConfig);
        return () => subscription.unsubscribe();
    }, []);
    function save<K extends keyof Config>(key: K, value: Config[K]): Promise<boolean> {
        const current = ++revision.current;
        setSaveState("saving");
        const write = queue.current.then(() => Configs.setConfigItem(key, value));
        queue.current = write.catch(() => {}); // Keep later edits writable after a reported storage failure.
        return write.then(
            () => {
                failedKeys.current.delete(key);
                if (current === revision.current) setSaveState(failedKeys.current.size ? "error" : "saved");
                return true;
            },
            () => {
                failedKeys.current.add(key);
                if (current === revision.current) setSaveState("error");
                return false;
            },
        );
    }
    return { config, save, saveState };
}
