// Modified for CoolDownloadManager: register capture listeners before asynchronous initialization.
import {initializeOptions} from "~/contextmenus/ContextMenus";
import * as backend from "~/backend/Backend"
import * as Backend from "~/backend/Backend"
import {redirectDownloadLinksToMe} from "~/linkgrabber/LinkGrabber";
import {onMessage} from "webext-bridge/background";
import {addDownload, getHeadersForUrls} from "~/background/actions";
import {setHoldingKey} from "~/background/BackgroundSharedState";
import {DefinedCommands} from "~/message/Commands";
import platformInfoProvider from "~/utils/platform/InitPlatformFromBackground";
import * as Platform from "~/utils/platform/Platform";
import * as Configs from "~/configs/Config";

const ready = (async () => {
    await Platform.boot(platformInfoProvider);
    await Configs.boot();
})();

function receiveMessageFromContentScripts() {
    onMessage(DefinedCommands.ADD_DOWNLOAD, async (msg) => {
        await ready;
        return await addDownload(msg.data)
    })
    onMessage(DefinedCommands.TEST_HTTP_PORT, async (msg) => {
        await ready;
        return await backend.httpPing(msg.data)
    })
    onMessage(DefinedCommands.TEST_NATIVE_MESSAGING, async (msg) => {
        await ready;
        return await backend.nativeMessagingPing()
    })
    onMessage(DefinedCommands.IS_APP_REACHABLE, async (msg) => {
        await ready;
        return await backend.isAppReachable()
    })
    onMessage(DefinedCommands.SHOW_LOG, (msg) => {
        console.log(...msg.data)
    })
    onMessage(DefinedCommands.GET_HEADERS, async (msg) => {
        await ready;
        return await getHeadersForUrls(msg.data)
    })
    onMessage(DefinedCommands.SET_HOLDING_KEY, async (msg) => {
        setHoldingKey(msg.data)
    })
    onMessage(DefinedCommands.GET_PLATFORM, async () => {
        await ready;
        return await platformInfoProvider.getPlatformInfo()
    })
}

// MV3 can wake specifically for a download event. Register synchronously;
// configuration and native-host startup must never delay registration.
redirectDownloadLinksToMe(ready);
receiveMessageFromContentScripts();
void ready.then(async () => {
    initializeOptions();
    await Backend.boot();
    console.log("ab dm extension loaded successfully");
}).catch(() => { console.error("Browser integration initialization failed"); });
