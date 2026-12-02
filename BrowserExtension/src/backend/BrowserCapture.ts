// Modified for CoolDownloadManager: durable browser download handoff.
import {AddDownloadRequest} from "~/interfaces/AddDownloadRequest";
import {NetworkError} from "~/backend/BackendError";

export interface CaptureRequest extends AddDownloadRequest {
    captureId: string
}

export interface CaptureReceipt {
    captureId: string
    state: "accepted" | "processed" | "released"
}

export interface CaptureCapabilities {
    captureProtocolVersion: number
}

export class CaptureUnsupportedError extends Error {}

export function parseCaptureReceipt(value: unknown, captureId: string): CaptureReceipt {
    const receipt = value as Partial<CaptureReceipt> | null;
    if (!receipt || receipt.captureId !== captureId ||
        !["accepted", "processed", "released"].includes(receipt.state ?? "")) {
        throw new NetworkError("Invalid browser capture receipt");
    }
    return receipt as CaptureReceipt;
}
