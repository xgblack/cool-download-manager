// Modified for CoolDownloadManager: use the shared Apple-style, isolated selection toolbar.
import { PositionInPage } from "~/utils/MouseUtil";
import {
    createFloatingRoot,
    createIcon,
    floatingViewport,
    restorePageFocus,
} from "~/popup/shared/FloatingUi";

let popupEl: HTMLDivElement | null = null;
let onClickListener = () => {};

export function setOnPopupClicked(listener: () => void) {
    onClickListener = listener;
}

export function showAddDownloadPopupUi(position: PositionInPage) {
    closeAddDownloadPopupUi();
    const { host, root } = createFloatingRoot("cooldm-selection-popup");
    const bar = document.createElement("div");
    bar.className = "selection-toolbar floating-material";
    bar.setAttribute("role", "group");
    bar.setAttribute("aria-label", "所选链接下载");

    const download = document.createElement("button");
    download.type = "button";
    download.className = "selection-download";
    download.append(createIcon("download"));
    const label = document.createElement("span");
    label.textContent = "用酷的下载器下载所选链接";
    download.append(label);
    download.addEventListener("click", () => {
        try {
            onClickListener();
        } finally {
            closeAddDownloadPopupUi();
        }
    });

    const close = document.createElement("button");
    close.type = "button";
    close.className = "selection-close";
    close.setAttribute("aria-label", "关闭所选链接浮层");
    close.append(createIcon("close"));
    close.addEventListener("click", closeAddDownloadPopupUi);
    bar.append(download, close);

    // Clicking the toolbar must not collapse the text selection that the download action reads.
    bar.addEventListener("mousedown", (event) => {
        event.preventDefault();
        event.stopPropagation();
    });
    root.append(bar);
    document.documentElement.append(host);
    popupEl = host;
    const viewport = floatingViewport();
    const bounds = host.getBoundingClientRect();
    const left = Math.max(
        viewport.left + 8,
        Math.min(position.x - window.scrollX, viewport.right - bounds.width - 8),
    );
    const top = Math.max(
        viewport.top + 8,
        Math.min(position.y - window.scrollY, viewport.bottom - bounds.height - 8),
    );
    host.style.setProperty("left", `${left}px`, "important");
    host.style.setProperty("top", `${top}px`, "important");

    document.addEventListener("mousedown", onOutsideMouseDown);
    document.addEventListener("keydown", onEscape, true);
}

export function closeAddDownloadPopupUi() {
    document.removeEventListener("mousedown", onOutsideMouseDown);
    document.removeEventListener("keydown", onEscape, true);
    if (popupEl) restorePageFocus(popupEl);
    popupEl?.remove();
    popupEl = null;
}

function onOutsideMouseDown(event: MouseEvent) {
    if (popupEl && !event.composedPath().includes(popupEl)) closeAddDownloadPopupUi();
}

function onEscape(event: KeyboardEvent) {
    if (event.key !== "Escape" || !popupEl) return;
    event.preventDefault();
    event.stopPropagation();
    closeAddDownloadPopupUi();
}
