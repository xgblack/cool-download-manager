// Modified for CoolDownloadManager: one owner per browser download.
import browser, {Downloads} from "webextension-polyfill";
import {getLatestConfig} from "~/configs/Config";
import {DownloadRequestItem} from "~/interfaces/DownloadRequestItem";
import {captureDownload, resolveCapture} from "~/backend/Backend";
import {CaptureReceipt, CaptureRequest, CaptureUnsupportedError} from "~/backend/BrowserCapture";
import {getHeadersForUrl} from "~/background/actions";

type Phase = "preparing" | "submitting" | "unknown" | "accepted" | "released";
interface CaptureJournal {
    downloadId: number
    phase: Phase
    pausedByUs: boolean
    allowBrowserFallback: boolean
    request: CaptureRequest
}

const PREFIX = "cooldm.capture.";
const RETRY_ALARM = "cooldm.capture-retry";

export class DownloadCaptureCoordinator {
    private readonly inFlight = new Map<number, Promise<void>>();

    constructor(
        private readonly ready: Promise<unknown>,
        private readonly candidate: (download: Downloads.DownloadItem) => DownloadRequestItem | null,
        private readonly onAccepted: (download: Downloads.DownloadItem) => Promise<void> = async () => {},
    ) {}

    register() {
        // Register before awaiting configuration or probing the desktop app.
        browser.downloads.onCreated.addListener(download => this.created(download));
        browser.downloads.onChanged.addListener(change => this.changed(change.id));
        browser.alarms.onAlarm.addListener(alarm => {
            if (alarm.name === RETRY_ALARM) return this.recover();
        });
        browser.runtime.onStartup.addListener(() => this.recover());
        void this.ready.then(() => this.recover()).catch(() => {
            console.warn("Download capture initialization failed");
        });
    }

    created(download: Downloads.DownloadItem): Promise<void> {
        return this.run(download.id, async () => {
            await this.ready;
            const config = getLatestConfig();
            if (!config.autoCaptureLinks || download.byExtensionId || download.paused ||
                download.state !== "in_progress" || download.endTime) return;
            const item = this.candidate(download);
            if (!item) return;
            const existing = await this.read(download.id);
            if (existing) return this.process(existing, true);
            const journal: CaptureJournal = {
                downloadId: download.id, phase: "preparing", pausedByUs: false,
                allowBrowserFallback: config.allowPassDownloadIfAppNotRespond,
                request: {
                    captureId: crypto.randomUUID(), items: [item],
                    options: {silentAdd: config.silentAddDownload,
                        silentStart: config.silentAddDownload && config.silentStartDownload},
                },
            };
            // Persist before pause: a worker restart must not orphan a paused item.
            await this.save(journal);
            await this.retry();
            await this.process(journal, false);
        });
    }

    changed(id: number): Promise<void> {
        return this.run(id, async () => {
            await this.ready;
            const journal = await this.read(id);
            if (journal) await this.process(journal, true);
        });
    }

    async recover(): Promise<void> {
        await this.ready;
        const stored = await browser.storage.local.get(null);
        for (const key of Object.keys(stored).filter(key => key.startsWith(PREFIX))) {
            const value = stored[key] as CaptureJournal;
            if (this.valid(value) && key === PREFIX + value.downloadId) {
                // Re-arm before processing; the worker can stop during an API call.
                await this.retry();
                await this.run(value.downloadId, () => this.process(value, true));
            }
        }
    }

    private run(id: number, action: () => Promise<void>): Promise<void> {
        const existing = this.inFlight.get(id);
        if (existing) return existing;
        // Defer the body so even an immediately rejected action is registered.
        const work = Promise.resolve().then(action).catch(async () => {
            console.warn("Browser download handoff needs attention", id);
            await this.notify(id, "下载接管未完成，请检查浏览器下载列表。已有文件不会自动删除。");
            await this.retry();
        }).finally(() => { this.inFlight.delete(id); });
        this.inFlight.set(id, work);
        return work;
    }

    private async process(journal: CaptureJournal, recovering: boolean) {
        if (journal.phase === "accepted") return this.finishDesktopOwnership(journal);
        if (journal.phase === "released") return this.returnToBrowser(journal);
        if (recovering && journal.phase !== "preparing") return this.resolve(journal);

        if (journal.phase === "preparing") {
            const current = await this.download(journal.downloadId);
            if (!current || current.state !== "in_progress") return this.remove(journal);
            try {
                // Also remember a successful pause if the subsequent search fails.
                journal.pausedByUs = true;
                if (!current.paused) await browser.downloads.pause(journal.downloadId);
                const paused = await this.download(journal.downloadId);
                if (!paused || paused.state !== "in_progress" || !paused.paused) {
                    return this.remove(journal);
                }
                // Header/cookie lookup happens only while the browser is paused.
                const item = journal.request.items[0];
                if (!getLatestConfig().sendHeaders) item.headers = null;
                else if (!item.headers || Object.keys(item.headers).length === 0) {
                    item.headers = await getHeadersForUrl(item.link);
                }
                journal.phase = "submitting";
                await this.save(journal);
            } catch {
                // No mutable desktop request has been sent at this point.
                journal.phase = "released";
                journal.allowBrowserFallback = true;
                await this.save(journal);
                return this.returnToBrowser(journal);
            }
        }
        try {
            const receipt = await captureDownload(journal.request);
            await this.applyReceipt(journal, receipt);
        } catch (error) {
            if (error instanceof CaptureUnsupportedError) {
                journal.phase = "released";
                await this.save(journal);
                await this.notify(journal.downloadId, "客户端未能接收下载，请确认已运行支持安全接管的新版客户端。");
                return this.returnToBrowser(journal);
            }
            // A failed response does not prove that the desktop rejected the add.
            await this.resolve(journal);
        }
    }

    private async resolve(journal: CaptureJournal) {
        try {
            await this.applyReceipt(journal, await resolveCapture(journal.request.captureId));
        } catch {
            const firstFailure = journal.phase !== "unknown";
            journal.phase = "unknown";
            await this.save(journal);
            if (firstFailure) await this.notify(journal.downloadId,
                "下载已暂停，正在确认客户端是否接收。确认前请勿手动恢复，以免重复下载。");
            await this.retry();
        }
    }

    private async applyReceipt(journal: CaptureJournal, receipt: CaptureReceipt) {
        if (receipt.captureId !== journal.request.captureId) throw new Error("Mismatched capture receipt");
        journal.phase = receipt.state === "released" ? "released" : "accepted";
        await this.save(journal);
        if (journal.phase === "accepted") await this.finishDesktopOwnership(journal);
        else await this.returnToBrowser(journal);
    }

    private async finishDesktopOwnership(journal: CaptureJournal) {
        try {
            let current = await this.download(journal.downloadId);
            if (!current) return this.remove(journal);
            const capturedDownload = current;
            if (current.state === "complete") {
                await this.notify(journal.downloadId, "浏览器文件已完成，已保留该文件，请检查客户端中的下载任务。");
                return this.remove(journal);
            }
            if (current.state === "in_progress") {
                // Keep the browser paused even if cancel subsequently fails.
                if (!current.paused) await browser.downloads.pause(journal.downloadId);
                await browser.downloads.cancel(journal.downloadId);
            }
            current = await this.download(journal.downloadId);
            if (current && current.state !== "interrupted") throw new Error("Browser download is not cancelled");
            if (current) await browser.downloads.erase({id: journal.downloadId});
            // Never removeFile(): a completed user file is not ours to delete.
            await this.remove(journal);
            try { await this.onAccepted(capturedDownload); }
            catch { console.warn("Captured download tab could not be closed", journal.downloadId); }
        } catch {
            await this.notify(journal.downloadId, "客户端已接收下载，浏览器项目未能取消，将继续保持暂停并重试。");
            await this.retry();
        }
    }

    private async returnToBrowser(journal: CaptureJournal) {
        const current = await this.download(journal.downloadId);
        if (current?.state === "in_progress" && current.paused && journal.pausedByUs) {
            if (journal.allowBrowserFallback) await browser.downloads.resume(journal.downloadId);
            else await this.notify(journal.downloadId, "客户端未接收下载，已按设置保留浏览器暂停状态，可手动恢复。");
        }
        await this.remove(journal);
    }

    private async download(id: number) {
        return (await browser.downloads.search({id}))[0];
    }

    private async read(id: number): Promise<CaptureJournal | null> {
        const value = (await browser.storage.local.get(PREFIX + id))[PREFIX + id] as CaptureJournal | undefined;
        if (!value) return null;
        if (!this.valid(value) || value.downloadId !== id) throw new Error("Invalid capture journal");
        return value;
    }

    private valid(value: CaptureJournal) {
        return value && Number.isInteger(value.downloadId) && value.downloadId >= 0 &&
            ["preparing", "submitting", "unknown", "accepted", "released"].includes(value.phase) &&
            typeof value.pausedByUs === "boolean" && typeof value.allowBrowserFallback === "boolean" &&
            typeof value.request?.captureId === "string" &&
            /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(value.request.captureId) &&
            value.request.items?.length === 1 && /^https?:\/\//.test(value.request.items[0].link) &&
            typeof value.request.options?.silentAdd === "boolean" &&
            typeof value.request.options?.silentStart === "boolean";
    }

    private save(journal: CaptureJournal) {
        return browser.storage.local.set({[PREFIX + journal.downloadId]: journal});
    }

    private remove(journal: CaptureJournal) {
        return browser.storage.local.remove(PREFIX + journal.downloadId);
    }

    private async retry() {
        // Alarms survive worker suspension; setTimeout does not.
        await browser.alarms.create(RETRY_ALARM, {delayInMinutes: 0.5});
    }

    private async notify(id: number, message: string) {
        try {
            await browser.notifications.create("cooldm-capture-" + id, {
                type: "basic", iconUrl: browser.runtime.getURL("icons/icon-128.png"),
                title: "下载接管", message,
            });
        } catch { console.warn("Browser capture notification unavailable", id); }
    }
}
