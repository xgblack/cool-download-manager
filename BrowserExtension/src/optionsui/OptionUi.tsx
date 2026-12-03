// Modified for CoolDownloadManager: Chinese Apple-style settings over the existing configuration and backend commands.
import React, { useEffect, useRef, useState } from "react";
import "~/assets/css/styles.css";
import { getDefaultConfig, MAX_ALLOWED_PORT, MIN_ALLOWED_PORT, Config } from "~/configs/Config";
import { Brand, Icon, ToggleRow, useExtensionConfig, withConnectionTimeout } from "~/components/ExtensionUi";
import { sendMessage } from "webext-bridge/options";
import { DefinedCommands } from "~/message/Commands";
import { defineExtensionEntry } from "~/utils/DefineExtensionEntry";
import { createRoot } from "react-dom/client";
import OptionUiEntryType from "~/utils/EntryPointTypes/OptionUi/OptionUiEntryType";
import { isModifierKey, normalizeShortcut, parseShortcut } from "~/utils/Shortcut";
import { isMac } from "~/utils/platform/Platform";
import Constants from "~/utils/Constants";

type Section = "capture" | "behavior" | "connection";
type Save = <K extends keyof Config>(key: K, value: Config[K]) => Promise<boolean>;
const sections = [
    { id: "capture", title: "自动捕获", icon: "capture", description: "让需要的下载，顺手交给酷的下载器。" },
    { id: "behavior", title: "下载行为", icon: "download", description: "先确认，还是直接开始，由你决定。" },
    {
        id: "connection",
        title: "客户端连接",
        icon: "connection",
        description: "保持拓展与酷的下载管理器之间的通信。",
    },
] as const;
function currentSection(): Section {
    const hash = location.hash.slice(1);
    return sections.some((section) => section.id === hash) ? (hash as Section) : "capture";
}
function UtilityLinks() {
    return (
        <footer className="cdm-utility">
            <a href={Constants.downloadAppUrl} target="_blank" rel="noreferrer">
                下载客户端 <Icon name="external" />
            </a>
            <div className="cdm-utility-links">
                <a href={Constants.website} target="_blank" rel="noreferrer">
                    项目主页
                </a>
                <a href={Constants.repository} target="_blank" rel="noreferrer">
                    源代码
                </a>
            </div>
            <a
                href="https://chromewebstore.google.com/detail/bbobopahenonfdgjgaleledndnnfhooj/reviews"
                target="_blank"
                rel="noreferrer"
            >
                评价上游拓展
            </a>
            <p className="cdm-utility-name">酷的下载器浏览器拓展</p>
        </footer>
    );
}
export function OptionUi() {
    const { config, save, saveState } = useExtensionConfig();
    const [section, setSection] = useState<Section>(currentSection);
    const [narrow, setNarrow] = useState(() => matchMedia("(max-width: 760px)").matches);
    const heading = useRef<HTMLHeadingElement>(null);
    useEffect(() => {
        const onHash = () => {
            setSection(currentSection());
            requestAnimationFrame(() => heading.current?.focus());
        };
        const media = matchMedia("(max-width: 760px)");
        const onWidth = () => setNarrow(media.matches);
        window.addEventListener("hashchange", onHash);
        media.addEventListener("change", onWidth);
        return () => {
            window.removeEventListener("hashchange", onHash);
            media.removeEventListener("change", onWidth);
        };
    }, []);
    const active = sections.find((item) => item.id === section)!;
    return (
        <div className="cdm-settings">
            <aside className="cdm-sidebar">
                <Brand compact />
                <nav className="cdm-nav" aria-label="设置分区">
                    {sections.map((item) => (
                        <a
                            href={`#${item.id}`}
                            key={item.id}
                            aria-current={section === item.id ? "page" : undefined}
                        >
                            <Icon name={item.icon} />
                            <span>{item.title}</span>
                        </a>
                    ))}
                </nav>
                {!narrow && <UtilityLinks />}
            </aside>
            <main className="cdm-settings-main">
                <div className="cdm-settings-content">
                    <header className="cdm-page-header">
                        <h1 ref={heading} tabIndex={-1}>
                            {active.title}
                        </h1>
                        <p>{active.description}</p>
                    </header>
                    {saveState === "error" && (
                        <p role="alert" className="cdm-status cdm-settings-error" data-state="error">
                            有设置未能保存，请重试未保存的更改。
                        </p>
                    )}
                    {section === "capture" && <CaptureSettings config={config} save={save} />}
                    {section === "behavior" && <BehaviorSettings config={config} save={save} />}
                    {section === "connection" && <ConnectionSettings config={config} save={save} />}
                    <div className="cdm-status cdm-save-status" role="status" data-state={saveState}>
                        <Icon name={saveState === "error" ? "info" : "check"} />
                        <span>
                            {saveState === "saving"
                                ? "正在保存更改…"
                                : saveState === "saved"
                                  ? "更改已保存"
                                  : saveState === "error"
                                    ? "有更改未保存"
                                    : "更改会自动保存"}
                        </span>
                    </div>
                </div>
            </main>
            {narrow && <UtilityLinks />}
        </div>
    );
}

function ArrayField({
    id,
    label,
    value,
    defaults,
    help,
    placeholder,
    onSave,
    multiline = false,
}: {
    id: string;
    label: string;
    value: string[];
    defaults: string[];
    help: string;
    placeholder?: string;
    onSave: (value: string[]) => Promise<boolean>;
    multiline?: boolean;
}) {
    const [draft, setDraft] = useState(() => value.join(multiline ? "\n" : " "));
    const editing = useRef(false);
    useEffect(() => {
        if (!editing.current) setDraft(value.join(multiline ? "\n" : " "));
    }, [value, multiline]);
    const isDefault = JSON.stringify(value) === JSON.stringify(defaults);
    function parse(text: string) {
        return [
            ...new Set(
                multiline
                    ? text
                          .split(/\r?\n/)
                          .map((line) => line.trim())
                          .filter(Boolean)
                    : text
                          .toLowerCase()
                          .split(/\s+/)
                          .map((type) => type.replace(/^\./, ""))
                          .filter(Boolean),
            ),
        ];
    }
    return (
        <section className="cdm-section">
            <div className="cdm-field-heading">
                <label className="cdm-label" htmlFor={id}>
                    {label}
                </label>
                <button
                    className="cdm-link-button"
                    type="button"
                    disabled={isDefault}
                    onClick={() => {
                        setDraft(defaults.join(multiline ? "\n" : " "));
                        void onSave(defaults);
                    }}
                >
                    恢复默认
                </button>
            </div>
            <textarea
                id={id}
                className="cdm-field"
                value={draft}
                placeholder={placeholder}
                rows={multiline ? 3 : 2}
                spellCheck={false}
                autoCapitalize="off"
                aria-describedby={`${id}-help`}
                onFocus={() => {
                    editing.current = true;
                }}
                onChange={(event) => {
                    setDraft(event.target.value);
                    void onSave(parse(event.target.value));
                }}
                onBlur={() => {
                    editing.current = false;
                }}
            />
            <p className="cdm-help" id={`${id}-help`}>
                {help}
            </p>
        </section>
    );
}
function CaptureSettings({ config, save }: { config: Config; save: Save }) {
    const defaults = getDefaultConfig();
    const [minimum, setMinimum] = useState(String(config.captureFileSizeMinimumKb));
    const [minimumError, setMinimumError] = useState(false);
    const minimumEditing = useRef(false);
    useEffect(() => {
        if (!minimumEditing.current) setMinimum(String(config.captureFileSizeMinimumKb));
    }, [config.captureFileSizeMinimumKb]);
    function changeMinimum(raw: string) {
        setMinimum(raw);
        const value = Number(raw);
        const invalid = raw.trim() === "" || !Number.isSafeInteger(value) || value < 0;
        setMinimumError(invalid);
        if (!invalid) void save("captureFileSizeMinimumKb", value);
    }
    const preset = [102400, 512000, 1048576].includes(config.captureFileSizeMinimumKb)
        ? String(config.captureFileSizeMinimumKb)
        : "custom";
    return (
        <>
            <ToggleRow
                title="自动捕获下载"
                description="只接管符合下方规则的下载"
                checked={config.autoCaptureLinks}
                onChange={(v) => {
                    void save("autoCaptureLinks", v);
                }}
            />
            <ArrayField
                id="file-types"
                label="捕获文件类型"
                value={config.registeredFileTypes}
                defaults={defaults.registeredFileTypes}
                help="多个类型用空格或换行分隔，无需输入圆点。"
                onSave={(v) => save("registeredFileTypes", v)}
            />
            <ArrayField
                id="excluded-sites"
                label="不捕获的网站"
                value={config.blacklistedUrls}
                defaults={defaults.blacklistedUrls}
                placeholder="例如：*://example.com/*"
                help="每行一条网址规则，支持通配符 *。这些网站的下载会留在浏览器。"
                multiline
                onSave={(v) => save("blacklistedUrls", v)}
            />
            <div className="cdm-grid-fields">
                <div>
                    <label className="cdm-label" htmlFor="minimum-preset">
                        最小捕获文件大小
                    </label>
                    <select
                        id="minimum-preset"
                        className="cdm-field cdm-preset"
                        value={preset}
                        onChange={(e) => changeMinimum(e.target.value === "custom" ? "0" : e.target.value)}
                    >
                        <option value="custom">自定义 / 不限制</option>
                        <option value="102400">100 MB</option>
                        <option value="512000">500 MB</option>
                        <option value="1048576">1 GB</option>
                    </select>
                    <div className="cdm-input-with-unit">
                        <input
                            id="minimum-size"
                            className="cdm-field"
                            type="number"
                            min="0"
                            step="1"
                            aria-label="最小捕获文件大小，自定义 KB"
                            aria-invalid={minimumError}
                            aria-describedby="minimum-help"
                            value={minimum}
                            onFocus={() => {
                                minimumEditing.current = true;
                            }}
                            onBlur={() => {
                                minimumEditing.current = false;
                            }}
                            onChange={(e) => changeMinimum(e.target.value)}
                        />
                        <span>KB</span>
                    </div>
                    <p id="minimum-help" className={`cdm-help ${minimumError ? "cdm-error" : ""}`}>
                        {minimumError ? "请输入大于或等于 0 的整数。" : "0 表示不限制文件大小"}
                    </p>
                </div>
                <ShortcutCapture
                    value={config.bypassShortcut}
                    defaultValue={defaults.bypassShortcut}
                    onChange={(v) => {
                        void save("bypassShortcut", v);
                    }}
                />
            </div>
            <section className="cdm-section">
                <h2>网页与菜单</h2>
                <ToggleRow
                    title="网页下载入口"
                    description="选中链接或检测到媒体时显示浮层"
                    checked={config.popupEnabled}
                    onChange={(v) => {
                        void save("popupEnabled", v);
                    }}
                />
                <ToggleRow
                    title="右键菜单"
                    description="在浏览器右键菜单中提供下载命令"
                    checked={config.contextMenuEnabled}
                    onChange={(v) => {
                        void save("contextMenuEnabled", v);
                    }}
                />
            </section>
        </>
    );
}
function shortcutDisplay(shortcut: string) {
    const names: Record<string, string> = {
        Backspace: "退格键 ⌫",
        Delete: "删除键 ⌦",
        Control: "Control ⌃",
        Alt: isMac() ? "Option ⌥" : "Alt",
        Shift: "Shift ⇧",
        Meta: isMac() ? "Command ⌘" : "Windows",
        Space: "空格键",
        Enter: "回车键 ↩",
        ArrowUp: "上方向键 ↑",
        ArrowDown: "下方向键 ↓",
        ArrowLeft: "左方向键 ←",
        ArrowRight: "右方向键 →",
    };
    return parseShortcut(shortcut)
        .map((key) => names[key] ?? key)
        .join(" + ");
}
function ShortcutCapture({
    value,
    defaultValue,
    onChange,
}: {
    value: string;
    defaultValue: string;
    onChange: (value: string) => void;
}) {
    const [capturing, setCapturing] = useState(false);
    const [modifiers, setModifiers] = useState<string[]>([]);
    function end() {
        setCapturing(false);
        setModifiers([]);
    }
    return (
        <div>
            <label className="cdm-label" htmlFor="bypass-shortcut">
                临时绕过捕获
            </label>
            <input
                id="bypass-shortcut"
                className="cdm-field"
                readOnly
                value={capturing ? shortcutDisplay(normalizeShortcut(modifiers)) : shortcutDisplay(value)}
                placeholder="请按快捷键"
                aria-describedby="shortcut-help"
                onFocus={() => setCapturing(true)}
                onBlur={end}
                onKeyDown={(e) => {
                    if (e.key === "Tab") {
                        end();
                        return;
                    }
                    e.preventDefault();
                    e.stopPropagation();
                    if (e.key === "Escape") {
                        end();
                        e.currentTarget.blur();
                        return;
                    }
                    const held = [
                        e.ctrlKey && "Control",
                        e.altKey && "Alt",
                        e.shiftKey && "Shift",
                        e.metaKey && "Meta",
                    ].filter(Boolean) as string[];
                    if (isModifierKey(e.key)) {
                        setModifiers(held);
                        return;
                    }
                    onChange(normalizeShortcut([...held, e.key]));
                    end();
                    e.currentTarget.blur();
                }}
                onKeyUp={(e) => {
                    if (capturing && modifiers.length) {
                        e.preventDefault();
                        onChange(normalizeShortcut(modifiers));
                        end();
                        e.currentTarget.blur();
                    }
                }}
            />
            <p className="cdm-help" id="shortcut-help">
                {capturing ? "请按组合键，按 Esc 取消。" : "点击后按键设置；下载时按住该键或组合键。"}
            </p>
            {isMac() && parseShortcut(value).includes("Control") && (
                <p className="cdm-help" style={{ color: "var(--cdm-warning)" }}>
                    macOS 的 Control + 单击会打开右键菜单，建议使用其他组合键。
                </p>
            )}
            <button
                className="cdm-link-button"
                type="button"
                disabled={value === defaultValue}
                onClick={() => {
                    end();
                    onChange(defaultValue);
                }}
            >
                恢复默认快捷键
            </button>
        </div>
    );
}
function BehaviorSettings({ config, save }: { config: Config; save: Save }) {
    return (
        <>
            <ToggleRow
                title="静默添加"
                description="跳过客户端确认窗口，直接添加到下载列表"
                checked={config.silentAddDownload}
                onChange={(v) => {
                    void save("silentAddDownload", v);
                }}
            />
            <ToggleRow
                title="自动开始下载"
                description="仅在开启静默添加后生效"
                checked={config.silentStartDownload}
                disabled={!config.silentAddDownload}
                onChange={(v) => {
                    void save("silentStartDownload", v);
                }}
            />
            <div className="cdm-behavior-summary">
                <Icon name="download" />
                <div>
                    <strong>
                        {!config.silentAddDownload
                            ? "在客户端确认后添加"
                            : config.silentStartDownload
                              ? "添加后自动开始"
                              : "先添加，稍后开始"}
                    </strong>
                    <p>
                        {!config.silentAddDownload
                            ? "捕获后会在客户端显示确认窗口，你可以检查链接和保存位置。"
                            : config.silentStartDownload
                              ? "下载会直接添加到列表，并按客户端设置开始。"
                              : "下载会直接添加到列表，等待你在客户端开始下载。"}
                    </p>
                </div>
            </div>
            <section>
                <h2>客户端未接收时</h2>
                <p className="cdm-help">
                    {config.allowPassDownloadIfAppNotRespond
                        ? "确认客户端未接收后，下载会交还给浏览器继续。"
                        : "确认客户端未接收后，浏览器下载仍保持暂停，由你决定后续操作。"}
                </p>
                <p className="cdm-note cdm-section">
                    <Icon name="info" />
                    <span>
                        接收结果尚未确认时，会暂时保持浏览器下载暂停。确认前请勿手动恢复，以免重复下载。
                    </span>
                </p>
            </section>
        </>
    );
}
function ConnectionSettings({ config, save }: { config: Config; save: Save }) {
    const [native, setNative] = useState<boolean | null>(null);
    const [port, setPort] = useState(String(config.port));
    const [test, setTest] = useState<"idle" | "testing" | "success" | "error">("idle");
    const [testMessage, setTestMessage] = useState("");
    const [key, setKey] = useState(config.apiKey);
    const keyEditing = useRef(false);
    const testing = useRef(false);
    const [isTesting, setIsTesting] = useState(false);
    const revision = useRef(0);
    const mounted = useRef(true);
    const invalid = !/^\d+$/.test(port) || Number(port) < MIN_ALLOWED_PORT || Number(port) > MAX_ALLOWED_PORT;
    useEffect(() => {
        setPort(String(config.port));
    }, [config.port]);
    useEffect(() => {
        if (!keyEditing.current) setKey(config.apiKey);
    }, [config.apiKey]);
    useEffect(() => {
        mounted.current = true;
        withConnectionTimeout(sendMessage(DefinedCommands.TEST_NATIVE_MESSAGING, undefined, "background"))
            .then((result) => {
                if (mounted.current) setNative(result === true);
            })
            .catch(() => {
                if (mounted.current) setNative(false);
            });
        return () => {
            mounted.current = false;
        };
    }, []);
    async function testConnection() {
        if (testing.current) return;
        if (invalid) {
            setTest("error");
            setTestMessage(`端口应为 ${MIN_ALLOWED_PORT}–${MAX_ALLOWED_PORT} 之间的整数。`);
            document.getElementById("http-port")?.focus();
            return;
        }
        testing.current = true;
        setIsTesting(true);
        const requestRevision = revision.current;
        const requestedPort = Number(port);
        setTest("testing");
        setTestMessage("");
        try {
            if (!(await save("port", requestedPort))) throw new Error("save");
            const result = await withConnectionTimeout(
                sendMessage(DefinedCommands.TEST_HTTP_PORT, requestedPort, "background"),
            );
            if (!mounted.current || requestRevision !== revision.current) return;
            setTest(result === true ? "success" : "error");
            setTestMessage(
                result === true
                    ? `端口 ${requestedPort} 连接测试通过`
                    : "未检测到客户端。请确认客户端已启动，且 HTTP 端口和授权密钥一致。",
            );
        } catch {
            if (mounted.current && requestRevision === revision.current) {
                setTest("error");
                setTestMessage("连接测试未完成，请检查客户端和拓展连接后重试。");
            }
        } finally {
            testing.current = false;
            if (mounted.current) setIsTesting(false);
        }
    }
    return (
        <>
            <div
                className="cdm-native"
                data-state={native === null ? "checking" : native ? "connected" : "offline"}
                role="status"
            >
                <span className="cdm-native-icon">
                    <Icon name="connection" />
                </span>
                <div className="cdm-native-text">
                    <strong>原生通信</strong>
                    <p>由浏览器直接连接本机客户端</p>
                </div>
                <span className="cdm-native-state">
                    {native === null ? "正在检查" : native ? "已连接" : "未连接"}
                </span>
            </div>
            <section className="cdm-http">
                <h2>本地 HTTP 连接</h2>
                <p className="cdm-help" style={{ marginBottom: 19 }}>
                    端口与授权密钥需与客户端设置一致。
                </p>
                <div className="cdm-port-controls">
                    <div className="cdm-port-field">
                        <label className="cdm-label" htmlFor="http-port">
                            端口
                        </label>
                        <input
                            className="cdm-field"
                            type="number"
                            id="http-port"
                            min={MIN_ALLOWED_PORT}
                            max={MAX_ALLOWED_PORT}
                            step="1"
                            value={port}
                            aria-invalid={invalid}
                            aria-describedby="port-status"
                            onChange={(e) => {
                                setPort(e.target.value);
                                revision.current++;
                                setTest("idle");
                                setTestMessage("");
                            }}
                            onBlur={() => {
                                if (!invalid) void save("port", Number(port));
                            }}
                        />
                    </div>
                    <button
                        type="button"
                        className="cdm-button"
                        disabled={isTesting}
                        onClick={() => {
                            void testConnection();
                        }}
                    >
                        {isTesting ? "正在测试…" : "测试连接"}
                    </button>
                </div>
                <p
                    className="cdm-status cdm-port-status"
                    id="port-status"
                    role="status"
                    data-state={invalid ? "error" : test}
                >
                    {invalid ? `端口应为 ${MIN_ALLOWED_PORT}–${MAX_ALLOWED_PORT} 之间的整数。` : testMessage}
                </p>
                <label className="cdm-label" htmlFor="api-key">
                    授权密钥
                </label>
                <input
                    className="cdm-field"
                    type="password"
                    id="api-key"
                    value={key}
                    placeholder="未设置"
                    autoComplete="off"
                    spellCheck={false}
                    onFocus={() => {
                        keyEditing.current = true;
                    }}
                    onBlur={() => {
                        keyEditing.current = false;
                    }}
                    onChange={(e) => {
                        setKey(e.target.value);
                        revision.current++;
                        setTest("idle");
                        setTestMessage("");
                        void save("apiKey", e.target.value);
                    }}
                />
                <p className="cdm-help">客户端未启用密钥时可留空。</p>
            </section>
            <section className="cdm-section">
                <h2>
                    <Icon name="shield" /> 网站请求信息
                </h2>
                <ToggleRow
                    title="转交 Cookie 和请求头"
                    description="需要登录的网站可能依赖这些信息才能下载"
                    checked={config.sendHeaders}
                    onChange={(v) => {
                        void save("sendHeaders", v);
                    }}
                />
                <p className="cdm-help">与下载链接一同转交给本机客户端，请按需要开启。</p>
            </section>
        </>
    );
}

export default defineExtensionEntry()
    .withType(OptionUiEntryType)
    .withInit(async () => {
        createRoot(document.getElementById("app")!).render(<OptionUi />);
    });
