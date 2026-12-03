// Modified for CoolDownloadManager: common isolated materials for in-page controls.
import tokens from "~/assets/css/tokens.css?inline";

const returnFocusTargets = new WeakMap<HTMLElement, HTMLElement>();

export function createFloatingRoot(className: string) {
    const host = document.createElement("div");
    host.className = className;
    host.lang = "zh-CN";
    // A page's resets and layout styles must not change this browser control's positioning.
    host.style.cssText =
        "all:initial!important;position:fixed!important;z-index:2147483647!important;display:block!important;width:max-content!important;max-width:calc(100vw - 16px)!important;top:8px!important;left:8px!important";
    const root = host.attachShadow({ mode: "open" });
    if (document.activeElement instanceof HTMLElement) returnFocusTargets.set(host, document.activeElement);
    root.addEventListener("focusin", (event) => {
        const previous = (event as FocusEvent).relatedTarget;
        if (previous instanceof HTMLElement && previous !== host && !root.contains(previous)) {
            returnFocusTargets.set(host, previous);
        }
    });
    const style = document.createElement("style");
    style.textContent = `${tokens}\n${floatingStyles}`;
    root.append(style);
    return { host, root };
}

type Icon = "download" | "close" | "media" | "chevron";
const iconPaths: Record<Icon, string> = {
    download: "M12 3v12m-5-5 5 5 5-5M4 16v4a1 1 0 0 0 1 1h14a1 1 0 0 0 1-1v-4",
    close: "m6 6 12 12M18 6 6 18",
    media: "M4 4h16v16H4Zm5 4 7 4-7 4Z",
    chevron: "m6 9 6 6 6-6",
};

export function createIcon(name: Icon) {
    const icon = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    icon.setAttribute("viewBox", "0 0 24 24");
    icon.setAttribute("fill", "none");
    icon.setAttribute("stroke", "currentColor");
    icon.setAttribute("stroke-width", "1.65");
    icon.setAttribute("stroke-linecap", "round");
    icon.setAttribute("stroke-linejoin", "round");
    icon.setAttribute("aria-hidden", "true");
    icon.classList.add("icon");
    const path = document.createElementNS("http://www.w3.org/2000/svg", "path");
    path.setAttribute("d", iconPaths[name]);
    icon.append(path);
    return icon;
}

export function floatingViewport() {
    const viewport = window.visualViewport;
    const left = viewport?.offsetLeft || 0;
    const top = viewport?.offsetTop || 0;
    return {
        left,
        top,
        right: left + (viewport?.width || document.documentElement.clientWidth),
        bottom: top + (viewport?.height || document.documentElement.clientHeight),
    };
}

export function restorePageFocus(host: HTMLElement) {
    if (document.activeElement !== host) return;
    // Do not steal focus on appearance; when dismissed from the keyboard, return to the document.
    const target = window.getSelection()?.anchorNode?.parentElement;
    const previous = returnFocusTargets.get(host);
    const focusTarget =
        previous?.isConnected && previous !== document.body
            ? previous
            : target?.closest<HTMLElement>("a[href],button,input,textarea,select,[tabindex]");
    if (focusTarget) focusTarget.focus({ preventScroll: true });
    else (host.shadowRoot?.activeElement as HTMLElement | null)?.blur();
}

const floatingStyles = `
:host { color-scheme: light dark; font-family:var(--cdm-font,-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC",sans-serif); color:var(--cdm-ink,#1c1c1e); }
*,*::before,*::after { box-sizing:border-box; }
button { font:inherit; color:inherit; cursor:pointer; border:0; margin:0; appearance:none; -webkit-tap-highlight-color:transparent; }
button:focus-visible { outline:3px solid var(--cdm-focus,#6aa9f1); outline-offset:-3px; }
button:active { background:var(--cdm-soft-blue,#edf4ff); }
[hidden] { display:none!important; }
.icon { display:block; flex-shrink:0; width:18px; height:18px; }
.floating-material { font-family:var(--cdm-font,-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC",sans-serif); color:var(--cdm-ink,#1c1c1e); color-scheme:light dark; direction:ltr; -webkit-font-smoothing:antialiased; background:var(--cdm-material,rgba(238,238,242,.94)); border:var(--cdm-hairline,.5px) solid var(--cdm-border,#bfc0c7); box-shadow:var(--cdm-shadow,0 4px 14px #00000012); backdrop-filter:blur(20px) saturate(160%); -webkit-backdrop-filter:blur(20px) saturate(160%); overflow:hidden; }
.selection-toolbar { display:inline-flex; align-items:stretch; max-width:calc(100vw - 16px); border-radius:var(--cdm-action-radius,12px); }
.selection-download { display:flex; align-items:center; gap:10px; min-height:48px; min-width:0; padding:10px 13px; background:transparent; font-size:13px; font-weight:500; line-height:20px; text-align:left; }
.selection-download>.icon { color:var(--cdm-blue,#0066d8); width:19px; height:19px; }
.selection-download>span { min-width:0; }
.selection-close { display:flex; align-items:center; justify-content:center; flex-shrink:0; width:44px; min-height:48px; background:transparent; border-left:var(--cdm-hairline,.5px) solid var(--cdm-line,#dcdce1); color:var(--cdm-muted,#62626a); }
.selection-close>.icon { width:14px; height:14px; }
.selection-download:hover,.media-item:hover { background:var(--cdm-soft-blue,#edf4ff); }
.selection-close:hover,.media-close:hover,.media-toggle:hover { background:var(--cdm-canvas,#f5f5f7); }
.media-panel { width:352px; max-width:calc(100vw - 16px); border-radius:var(--cdm-panel-radius,20px); }
.media-header { display:flex; align-items:center; gap:8px; padding:9px 12px; }
.media-header:has(+.media-list:not([hidden])) { border-bottom:var(--cdm-hairline,.5px) solid var(--cdm-line,#dcdce1); }
.media-toggle { display:flex; align-items:center; gap:8px; flex:1; min-height:44px; min-width:0; padding:0; border-radius:var(--cdm-radius,8px); background:transparent; font-size:13px; font-weight:600; line-height:20px; text-align:left; }
.media-count { color:var(--cdm-muted,#62626a); font-size:11px; font-weight:500; white-space:nowrap; }
.media-chevron { margin-left:auto; width:12px; height:12px; color:var(--cdm-muted,#62626a); transition:transform var(--cdm-motion,160ms) var(--cdm-ease,ease); }
.media-toggle[aria-expanded=false]>.media-chevron { transform:rotate(-90deg); }
.media-close { display:flex; align-items:center; justify-content:center; flex-shrink:0; width:44px; height:44px; border-radius:var(--cdm-radius,8px); background:transparent; color:var(--cdm-muted,#62626a); }
.media-close>.icon { width:15px; height:15px; }
.media-list { max-height:min(50vh,440px); overflow:auto; overscroll-behavior:contain; }
.media-item { display:flex; align-items:center; gap:12px; width:100%; min-height:73px; padding:15px 16px; background:transparent; text-align:left; border-bottom:var(--cdm-hairline,.5px) solid var(--cdm-line,#dcdce1); }
.media-item:last-child { border-bottom:0; }
.media-item-text { min-width:0; flex:1; }
.media-item-title { display:block; font-size:13px; line-height:22px; font-weight:500; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
.media-item-details { display:block; color:var(--cdm-muted,#62626a); font-size:11px; line-height:18px; overflow-wrap:anywhere; }
.media-item>.icon { color:var(--cdm-blue,#0066d8); width:17px; height:17px; }
@media(prefers-reduced-motion:reduce) { *,*::before,*::after { transition:none!important; animation:none!important; } }
@media(prefers-reduced-transparency:reduce) { .floating-material { font-family:var(--cdm-font,-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC",sans-serif); color:var(--cdm-ink,#1c1c1e); color-scheme:light dark; direction:ltr; -webkit-font-smoothing:antialiased; background:var(--cdm-surface,#fff); backdrop-filter:none; -webkit-backdrop-filter:none; } }
@media(prefers-contrast:more) { .floating-material { font-family:var(--cdm-font,-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC",sans-serif); color:var(--cdm-ink,#1c1c1e); color-scheme:light dark; direction:ltr; -webkit-font-smoothing:antialiased; background:var(--cdm-surface,#fff); border:1px solid var(--cdm-ink,#1c1c1e); backdrop-filter:none; -webkit-backdrop-filter:none; } }
@media(forced-colors:active) { .floating-material { font-family:var(--cdm-font,-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC",sans-serif); color:var(--cdm-ink,#1c1c1e); color-scheme:light dark; direction:ltr; -webkit-font-smoothing:antialiased; background:Canvas; border:1px solid CanvasText; } button { color:ButtonText; } button:focus-visible { outline-color:Highlight; } .icon { color:ButtonText!important; } }
`;
