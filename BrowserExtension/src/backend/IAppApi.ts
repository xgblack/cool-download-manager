// Modified for CoolDownloadManager: add the browser capture protocol contract.
import {AddDownloadRequest} from "~/interfaces/AddDownloadRequest";
import {CaptureCapabilities, CaptureReceipt, CaptureRequest} from "~/backend/BrowserCapture";

export interface IAppApi {
    addDownload(request: AddDownloadRequest): Promise<boolean>

    ping(): Promise<boolean>

    capabilities(): Promise<CaptureCapabilities>

    capture(request: CaptureRequest): Promise<CaptureReceipt>

    resolveCapture(captureId: string): Promise<CaptureReceipt>
}
