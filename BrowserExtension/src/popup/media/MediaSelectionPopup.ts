// Modified for CoolDownloadManager: isolate and restyle media controls without changing download callbacks.
import type { DownloadableMedia } from "~/media/MediaOnTab";
import {
    createFloatingRoot,
    createIcon,
    floatingViewport,
    restorePageFocus,
} from "~/popup/shared/FloatingUi";

let popupEl: HTMLDivElement | null = null;
let dismissed = false;
let listVisible = false;
let onItemClick: ((item: DownloadableMedia) => void) | undefined;
let listContainer: HTMLDivElement | null = null;
let toggleButton: HTMLButtonElement | null = null;
let countEl: HTMLSpanElement | null = null;
let anchorMedia: HTMLMediaElement | null = null;
let positionFrame: number | null = null;
const mediaUris = new WeakMap<HTMLButtonElement, string>();

function createPopup() {
    if (popupEl) return popupEl;
    const { host, root } = createFloatingRoot("cooldm-media-popup");
    const panel = document.createElement("section");
    panel.className = "media-panel floating-material";
    panel.setAttribute("aria-label", "网页媒体下载");
    const header = document.createElement("header");
    header.className = "media-header";

    toggleButton = document.createElement("button");
    toggleButton.type = "button";
    toggleButton.className = "media-toggle";
    toggleButton.setAttribute("aria-controls", "cooldm-media-items");
    const title = document.createElement("span");
    title.textContent = "下载媒体";
    countEl = document.createElement("span");
    countEl.className = "media-count";
    const chevron = createIcon("chevron");
    chevron.classList.add("media-chevron");
    toggleButton.append(createIcon("media"), title, countEl, chevron);
    toggleButton.addEventListener("click", () => toggleList());

    const close = document.createElement("button");
    close.type = "button";
    close.className = "media-close";
    close.setAttribute("aria-label", "关闭媒体浮层");
    close.append(createIcon("close"));
    close.addEventListener("click", dismissPopup);
    header.append(toggleButton, close);
    listContainer = document.createElement("div");
    listContainer.id = "cooldm-media-items";
    listContainer.className = "media-list";
    panel.append(header, listContainer);
    root.append(panel);
    host.addEventListener("keydown", (event) => {
        if (event.key !== "Escape") return;
        event.preventDefault();
        event.stopPropagation();
        dismissPopup();
    });
    document.documentElement.append(host);
    popupEl = host;
    syncListVisibility();
    window.addEventListener("scroll", schedulePosition, { passive: true, capture: true });
    window.addEventListener("resize", schedulePosition, { passive: true });
    window.visualViewport?.addEventListener("resize", schedulePosition, { passive: true });
    return host;
}

function removePopup() {
    if (popupEl) restorePageFocus(popupEl);
    popupEl?.remove();
    popupEl = null;
    listContainer = null;
    toggleButton = null;
    countEl = null;
    anchorMedia = null;
    window.removeEventListener("scroll", schedulePosition, true);
    window.removeEventListener("resize", schedulePosition);
    window.visualViewport?.removeEventListener("resize", schedulePosition);
    if (positionFrame !== null) cancelAnimationFrame(positionFrame);
    positionFrame = null;
}

function dismissPopup() {
    dismissed = true;
    removePopup();
}

function getBiggestMediaPlayer() {
    return (
        Array.from(document.querySelectorAll<HTMLMediaElement>("video, audio"))
            .filter((el) => el instanceof HTMLVideoElement || el instanceof HTMLAudioElement)
            .sort((a, b) => b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight)[0] || null
    );
}

export function setItemClickListener(callback: (item: DownloadableMedia) => void) {
    onItemClick = callback;
}

export function updatePopup(items: DownloadableMedia[]) {
    if (dismissed) return;
    if (!items?.length) {
        removePopup();
        return;
    }
    createPopup();
    countEl!.textContent = `${items.length} 项`;
    const focusedButton = popupEl!.shadowRoot?.activeElement as HTMLButtonElement | null;
    const focusedUri = focusedButton ? mediaUris.get(focusedButton) : undefined;
    const entries = items.map((item) => {
        const button = document.createElement("button");
        button.type = "button";
        button.className = "media-item";
        mediaUris.set(button, item.uri);
        const name = item.displayName || "未命名媒体";
        button.title = name;
        button.setAttribute("aria-label", `用酷的下载器下载 ${name}`);
        const text = document.createElement("span");
        text.className = "media-item-text";
        const title = document.createElement("span");
        title.className = "media-item-title";
        // Media names and details originate on the web page; never interpret them as markup.
        title.textContent = name;
        const details = document.createElement("span");
        details.className = "media-item-details";
        details.textContent = [
            item.extension?.toUpperCase(),
            item.duration,
            item.size || "大小未知",
            item.resolution,
            item.bandwidth,
        ]
            .filter(Boolean)
            .join(" · ");
        text.append(title, details);
        button.append(text, createIcon("download"));
        button.addEventListener("click", () => onItemClick?.(item));
        return button;
    });
    listContainer!.replaceChildren(...entries);
    if (focusedUri) {
        (entries.find((button) => mediaUris.get(button) === focusedUri) || toggleButton)?.focus({
            preventScroll: true,
        });
    }
    anchorMedia = getBiggestMediaPlayer();
    positionPopup();
}

export function toggleList(visible?: boolean) {
    if (!popupEl || !listContainer) return;
    listVisible = visible ?? !listVisible;
    if (!listVisible && listContainer.contains(popupEl.shadowRoot?.activeElement || null)) {
        toggleButton?.focus({ preventScroll: true });
    }
    syncListVisibility();
    positionPopup();
}

function syncListVisibility() {
    if (listContainer) listContainer.hidden = !listVisible;
    toggleButton?.setAttribute("aria-expanded", String(listVisible));
}

function schedulePosition() {
    if (positionFrame !== null) return;
    positionFrame = requestAnimationFrame(() => {
        positionFrame = null;
        positionPopup();
    });
}

function positionPopup() {
    if (!popupEl) return;
    const viewport = floatingViewport();
    const bounds = popupEl.getBoundingClientRect();
    const mediaBounds = anchorMedia?.isConnected ? anchorMedia.getBoundingClientRect() : null;
    const idealLeft = mediaBounds?.left ?? viewport.left + 8;
    const idealTop = mediaBounds ? mediaBounds.top - bounds.height - 8 : viewport.top + 8;
    popupEl.style.setProperty(
        "left",
        `${Math.max(viewport.left + 8, Math.min(idealLeft, viewport.right - bounds.width - 8))}px`,
        "important",
    );
    popupEl.style.setProperty(
        "top",
        `${Math.max(viewport.top + 8, Math.min(idealTop, viewport.bottom - bounds.height - 8))}px`,
        "important",
    );
}
