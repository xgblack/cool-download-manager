import Foundation
import Testing
import CoolDownloadCore
@testable import CoolDownloadIntegration

@Suite("Durable browser capture")
struct BrowserCaptureTests {
    @Test("HTTP and native retries share one durable receipt and one download")
    func crossTransportRetries() async throws {
        let fixture = try await Fixture()
        defer { fixture.trash() }
        let handler = CoreDownloadIntegrationHandler(service: fixture.service)
        let instance = try AppInstanceController(socketURL: fixture.root.appendingPathComponent("n.sock"))
        defer { instance.stop() }
        instance.configureBrowserCapture(capture: { try await handler.captureFromBrowser($0) },
                                         status: { try await handler.browserCaptureStatus($0) })
        instance.setReady { try await handler.addFromBrowser($0) }
        let router = IntegrationRouter(handler: handler, apiKey: "fixture-key")
        let request = fixture.request()
        let payload = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let relay = NativeMessagingRelay(socketURL: fixture.root.appendingPathComponent("n.sock"))
        let native = Task.detached {
            try relay.handle(.init(id: "B_fixture", content: .init(action: "capture", payload: payload)), launch: {})
        }
        let response = await router.handle(try fixture.http("capture", request))
        #expect(response.statusCode == 200)
        let nativeReceipt = try JSONDecoder().decode(BrowserCaptureReceipt.self, from: Data(try await native.value.content.payload.utf8))
        #expect(nativeReceipt.captureId == request.captureId)
        #expect(nativeReceipt.state != .released)
        for _ in 0..<3 { _ = try await handler.captureFromBrowser(request) }
        await handler.waitForBrowserDownloads()
        #expect(await fixture.service.snapshot().downloads.count == 1)
        #expect(try await fixture.service.pendingBrowserDownloads().isEmpty)
        let capabilities = try relay.handle(.init(id: "B_capabilities", content: .init(action: "capabilities", payload: "null")), launch: {})
        #expect(try JSONDecoder().decode(BrowserIntegrationCapabilities.self, from: Data(capabilities.content.payload.utf8)).captureProtocolVersion == 1)
        await handler.stopBrowserDownloads()
        await fixture.service.shutdown()
    }

    @Test("release fences a late submission; accepted capture cannot be released")
    func ownershipFence() async throws {
        let fixture = try await Fixture()
        defer { fixture.trash() }
        let handler = CoreDownloadIntegrationHandler(service: fixture.service)
        let request = fixture.request()
        let id = try #require(request.captureId)
        #expect(try await handler.browserCaptureStatus(.init(captureId: id)) == nil)
        #expect(try await handler.browserCaptureStatus(.init(captureId: id, releaseIfMissing: true))?.state == .released)
        #expect(try await handler.captureFromBrowser(request).state == .released)
        #expect(await fixture.service.snapshot().downloads.isEmpty)
        #expect(try await fixture.service.pendingBrowserDownloads().isEmpty)
        let accepted = fixture.request()
        _ = try await handler.captureFromBrowser(accepted)
        #expect(try await handler.browserCaptureStatus(.init(captureId: accepted.captureId!, releaseIfMissing: true))?.state != .released)
        await handler.waitForBrowserDownloads()
        #expect(await fixture.service.snapshot().downloads.count == 1)
        await fixture.service.shutdown()
    }

    @Test("concurrent acceptance and release agree on one owner")
    func concurrentOwnershipFence() async throws {
        let fixture = try await Fixture()
        defer { fixture.trash() }
        var acceptedCount = 0
        for _ in 0..<8 {
            let request = fixture.request()
            let id = try #require(request.captureId)
            async let acceptance = fixture.service.acceptBrowserCapture(
                id: id, source: request.items[0].asCoreSource(), silent: true, start: false)
            async let release = fixture.service.browserCaptureStatus(id: id, releaseIfMissing: true)
            let (capture, receipt) = try await (acceptance, release)
            #expect(capture.receipt == receipt)
            if capture.receipt.state == .accepted { acceptedCount += 1 }
        }
        #expect(try await fixture.service.pendingBrowserDownloads().count == acceptedCount)
        #expect(try await fixture.service.pendingBrowserCaptures().count == acceptedCount)
        await fixture.service.shutdown()
    }

    @Test("receipt and staged job survive reopening and recover only once")
    func reopenAndRecover() async throws {
        let root = Fixture.newRoot()
        defer { Fixture.trash(root) }
        let request = AddDownloadsRequest(items: [.init(link: "https://capture.fixture.invalid/file.zip")],
                                          options: .init(silentAdd: true), captureId: UUID().uuidString.lowercased())
        try await seed(root: root, request: request)
        let fixture = try await Fixture(root: root)
        let handler = CoreDownloadIntegrationHandler(service: fixture.service)
        #expect(try await fixture.service.pendingBrowserDownloads().count == 1)
        try await handler.restoreBrowserDownloads()
        _ = try await handler.captureFromBrowser(request)
        await handler.waitForBrowserDownloads()
        #expect(await fixture.service.snapshot().downloads.count == 1)
        #expect(try await fixture.service.pendingBrowserDownloads().isEmpty)
        #expect(try await handler.browserCaptureStatus(.init(captureId: request.captureId!))?.state == .processed)
        await fixture.service.shutdown()
    }

    private func seed(root: URL, request: AddDownloadsRequest) async throws {
        let fixture = try await Fixture(root: root)
        _ = try await fixture.service.acceptBrowserCapture(id: request.captureId!, source: request.items[0].asCoreSource(),
                                                         silent: true, start: false)
        await fixture.service.shutdown()
    }

    @Test("deleted tasks do not resurrect on retry; another click creates a new task")
    func deletedTaskAndNewIntent() async throws {
        let fixture = try await Fixture()
        defer { fixture.trash() }
        let handler = CoreDownloadIntegrationHandler(service: fixture.service)
        let request = fixture.request()
        _ = try await handler.captureFromBrowser(request)
        await handler.waitForBrowserDownloads()
        let id = try #require(await fixture.service.snapshot().downloads.first?.id)
        try await fixture.service.remove(ids: [id], removeFiles: false, removePartialFiles: false)
        #expect(try await handler.captureFromBrowser(request).state == .processed)
        await handler.waitForBrowserDownloads()
        #expect(await fixture.service.snapshot().downloads.isEmpty)
        _ = try await handler.captureFromBrowser(fixture.request())
        await handler.waitForBrowserDownloads()
        #expect(await fixture.service.snapshot().downloads.count == 1)
        await fixture.service.shutdown()
    }

    @Test("interactive confirmation completion and cancellation survive retries", arguments: [false, true])
    func interactive(confirm: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.trash() }
        let shown = Confirmations()
        let handler = CoreDownloadIntegrationHandler(service: fixture.service, interactiveAddHandler: { await shown.append($0) })
        let request = fixture.request(silent: false)
        _ = try await handler.captureFromBrowser(request)
        _ = try await handler.captureFromBrowser(request)
        await handler.waitForBrowserDownloads()
        #expect(await shown.values.count == 1)
        #expect(await shown.values.first?.captureId == request.captureId)
        if confirm {
            _ = try await fixture.service.add(.init(source: request.items[0].asCoreSource(),
                                                   browserCaptureID: request.captureId))
        } else {
            try await handler.finishBrowserCapture(id: request.captureId!)
        }
        let reopened = CoreDownloadIntegrationHandler(service: fixture.service, interactiveAddHandler: { await shown.append($0) })
        try await reopened.restoreBrowserDownloads()
        #expect(try await reopened.captureFromBrowser(request).state == .processed)
        await reopened.waitForBrowserDownloads()
        #expect(await shown.values.count == 1)
        #expect(await fixture.service.snapshot().downloads.count == (confirm ? 1 : 0))
        _ = try await reopened.captureFromBrowser(fixture.request(silent: false))
        await reopened.waitForBrowserDownloads()
        #expect(await shown.values.count == 2)
        await fixture.service.shutdown()
    }

    @Test("invalid, conflicting and unauthenticated captures fail before creating extra jobs")
    func boundaries() async throws {
        let fixture = try await Fixture()
        defer { fixture.trash() }
        let handler = CoreDownloadIntegrationHandler(service: fixture.service)
        let router = IntegrationRouter(handler: handler, apiKey: "fixture-key")
        let request = fixture.request()
        let noKey = HTTPRequest(method: "POST", path: "/capture", body: try JSONEncoder().encode(request))
        #expect(await router.handle(noKey).statusCode == 401)
        #expect(try await fixture.service.pendingBrowserDownloads().isEmpty)
        _ = try await handler.captureFromBrowser(request)
        var changed = request
        changed.items[0].headers = ["Cookie": "account=other"]
        #expect(await router.handle(try fixture.http("capture", changed)).statusCode == 409)
        changed = request
        changed.captureId = "invalid"
        #expect(await router.handle(try fixture.http("capture", changed)).statusCode == 400)
        changed = request
        changed.items += request.items
        #expect(await router.handle(try fixture.http("capture", changed)).statusCode == 400)
        await handler.waitForBrowserDownloads()
        #expect(await fixture.service.snapshot().downloads.count == 1)
        await fixture.service.shutdown()
    }

    private actor Confirmations {
        var values: [AddDownloadsRequest] = []
        func append(_ request: AddDownloadsRequest) { values.append(request) }
    }

    private struct Fixture {
        let root: URL
        let service: DownloadService
        static func newRoot() -> URL {
            FileManager.default.temporaryDirectory.appendingPathComponent("cc-\(UUID().uuidString.prefix(16))", isDirectory: true)
        }
        init(root: URL = newRoot()) async throws {
            self.root = root
            service = DownloadService(store: try DownloadStore(rootURL: root),
                                      downloader: HTTPDownloader(transport: CaptureTransport()), defaultFolder: root)
            try await service.boot()
        }
        func request(silent: Bool = true) -> AddDownloadsRequest {
            .init(items: [.init(link: "https://capture.fixture.invalid/file.zip")],
                  options: .init(silentAdd: silent), captureId: UUID().uuidString.lowercased())
        }
        func http<T: Encodable>(_ path: String, _ value: T) throws -> HTTPRequest {
            .init(method: "POST", path: "/\(path)", headers: ["X-Api-Key": "fixture-key"], body: try JSONEncoder().encode(value))
        }
        func trash() { Self.trash(root) }
        static func trash(_ root: URL) {
            do { try FileManager.default.trashItem(at: root, resultingItemURL: nil) }
            catch { Issue.record(error, "Temporary browser capture fixture retained") }
        }
    }

    private struct CaptureTransport: HTTPTransport {
        func response(for request: URLRequest) async throws -> HTTPTransportResponse {
            let body = Data("captured fixture bytes".utf8)
            return .init(statusCode: 200, headers: ["Content-Length": "\(body.count)", "Content-Type": "application/zip"],
                         body: AsyncThrowingStream { stream in stream.yield(body); stream.finish() }, effectiveRequest: request)
        }
    }
}
