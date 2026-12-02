// Modified for CoolDownloadManager: pin the Chrome/Edge development extension identity.
import {
    getBackgroundScript,
    getBaseManifest,
    getBrowserActionInfo,
    getCommonPermissions,
    getHostPermissions
} from "./shared";
import ManifestV3 = chrome.runtime.ManifestV3;
// import ManifestV2 = chrome.runtime.ManifestV2;

export function getManifestForChrome(): ManifestV3 {
    return {
        // as far as I know manifest version 3 does not allow request blocking
        manifest_version: 3,
        ...getBaseManifest(),
        // Public development key; the matching ID is authorized by the desktop client.
        key: "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAyw7icC44frYhpmBoMW8AsNSnUdcajthf5gUGDaU4BNtrRQCZY1qO9vzD/CglObJcitnB/+TOh+XqYl46T24JM2r/ruFDrHRls95nu/elsvweij68P8r+gEWgvQwGi3lmwuDRLU+TnWKpYjCPQuNu9nhr8O27P/iomgv8jEAr2RwsMiAiem9QLs8mZiin/iyDK6OPYuSbAoxVo/3UC/ugmDHXc181bf7XPJqpbrQtdPq+ND6bCRnbCcMtof9tIKlK2DDhuuDuq6bKlgFemfsn7fkvICm2c4Nq9LNTVwNUH6BoWN/bimUGuJZ5NJ8f8V8QXySlOVlIExoaUAGfTNnpTQIDAQAB",
        background: {
            service_worker: getBackgroundScript(),
        },
        action: getBrowserActionInfo(),
        host_permissions: getHostPermissions(),
        permissions: getCommonPermissions(),
    }
    /*return {
        manifest_version: 2,
        ...getBaseManifest(),
        background: {
            scripts: [getBackgroundScript()],
        },
        browser_action: getBrowserActionInfo(),
        permissions: [
            ...getHostPermissions(),
            ...getCommonPermissions(),
        ],
    }*/
}
