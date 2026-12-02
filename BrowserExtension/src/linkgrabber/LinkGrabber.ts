// Modified for CoolDownloadManager: defer handlers until configuration is ready.
import {BrowserTarget, getExtensionBrowserTarget, isFirefox} from "~/utils/ExtensionInfo";
import {DownloadLinkInterceptor} from "~/linkgrabber/DownloadLinkInterceptor";
import {Manifest2DownloadLinkInterceptor} from "~/linkgrabber/Manifest2DownloadLinkInterceptor";
import {run} from "~/utils/ScopeFunctions";
import {Manifest3DownloadLinkInterceptor} from "~/linkgrabber/Manifest3DownloadLinkInterceptor";
import {MediaRegistry} from "~/media/MediaRegistry";

export function redirectDownloadLinksToMe(ready: Promise<unknown> = Promise.resolve()) {
    const downloadMediaRegistry = new MediaRegistry()
    downloadMediaRegistry.boot()
    const downloadLinkInterceptor: DownloadLinkInterceptor = run(() => {
        switch (getExtensionBrowserTarget()) {
            case BrowserTarget.chrome:
                return new Manifest3DownloadLinkInterceptor()
            case BrowserTarget.firefox:
                return new Manifest2DownloadLinkInterceptor()
        }
    })
    downloadLinkInterceptor.redirectDownloadsToExtension(ready)
    downloadLinkInterceptor.setOnMediaDetectedListener(downloadMediaRegistry)
}
