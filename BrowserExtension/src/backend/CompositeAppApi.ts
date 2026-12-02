// Modified for CoolDownloadManager: preserve capture IDs across transport fallback.
import {IAppApi} from "~/backend/IAppApi";
import {AddDownloadRequest} from "~/interfaces/AddDownloadRequest";
import _ from "lodash";
import {CaptureCapabilities, CaptureReceipt, CaptureRequest} from "~/backend/BrowserCapture";

export class CompositeAppApi implements IAppApi {
    constructor(
        private readonly allApis: IAppApi[],
        private exposeLogFrom: IAppApi,
    ) {
        if (allApis.length === 0) {
            throw new Error("at least one API is required")
        }
    }

    private shouldUseThisForLog(appApi: IAppApi) {
        return _.isEqual(appApi, this.exposeLogFrom)
    }

    private async action<R>(
        block: (api: IAppApi) => Promise<R>
    ): Promise<R> {
        let error: unknown = null

        for (const api of this.allApis) {
            try {
                return await block(api)
            } catch (e) {
                if (this.shouldUseThisForLog(api)) {
                    error = e
                }
            }
        }

        throw error
    }

    addDownload(request: AddDownloadRequest): Promise<boolean> {
        return this.action(api => api.addDownload(request))
    }

    ping(): Promise<boolean> {
        return this.action(api => api.ping())
    }

    capabilities(): Promise<CaptureCapabilities> {
        return this.action(api => api.capabilities());
    }

    capture(request: CaptureRequest): Promise<CaptureReceipt> {
        // The operation ID remains unchanged across transports and lost replies.
        return this.action(api => api.capture(request));
    }

    resolveCapture(captureId: string): Promise<CaptureReceipt> {
        return this.action(api => api.resolveCapture(captureId));
    }
}
