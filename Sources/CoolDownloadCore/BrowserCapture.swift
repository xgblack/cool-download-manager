import Foundation

public enum BrowserCaptureState: String, Codable, Sendable {
    case accepted, processed, released
}

public struct BrowserCaptureReceipt: Codable, Equatable, Sendable {
    public let captureId: String
    public let state: BrowserCaptureState

    public init(captureId: String, state: BrowserCaptureState) {
        self.captureId = captureId
        self.state = state
    }
}

public struct BrowserCapture: Sendable {
    public let receipt: BrowserCaptureReceipt
    public let source: DownloadSource?
    public let silent: Bool
    public let start: Bool
    public let taskID: DownloadID?
}

struct BrowserCapturePayload: Codable, Equatable {
    let source: DownloadSource
    let silent: Bool
    let start: Bool
}

public enum BrowserCaptureError: Error, LocalizedError, Sendable, Equatable {
    case invalidID, invalidRequest, conflict

    public var errorDescription: String? {
        switch self {
        case .invalidID: "浏览器接管标识无效"
        case .invalidRequest: "浏览器接管请求必须只包含一个下载"
        case .conflict: "同一浏览器接管标识不能用于不同的下载请求"
        }
    }

    static func normalizedID(_ value: String) throws -> String {
        guard value.utf8.count == 36, let id = UUID(uuidString: value) else { throw Self.invalidID }
        return id.uuidString.lowercased()
    }
}
