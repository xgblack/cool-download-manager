import AppKit
import SwiftUI
import UniformTypeIdentifiers
import CoolDownloadCore
import CoolDownloadIntegration

enum MainDestination: Hashable {
    case downloadDetail(DownloadID)
    case queues
    case categories
}

enum MainSheet: Identifiable, Equatable {
    case addDownload
    case batchDownload
    case checksum([DownloadID])

    var id: String {
        switch self {
        case .addDownload: return "add-download"
        case .batchDownload: return "batch-download"
        case .checksum(let ids): return "checksum-\(ids.map(String.init).joined(separator: ","))"
        }
    }
}

enum SettingsDestination: Equatable {
    case section(SettingsSection)
    case perHost
}

enum SettingsRoute: Hashable {
    case perHost
}

private final class BrowserConfirmationSession {
    let request: AddDownloadsRequest
    var isFinishing = false

    init(request: AddDownloadsRequest) {
        self.request = request
    }
}

/// Keep the native traffic lights optically consistent across every window
/// that uses the shared Liquid Glass chrome.
@MainActor
private func normalizeWindowControls(in window: NSWindow) {
    let controlSize = CGSize(width: 14, height: 14)
    for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        guard let button = window.standardWindowButton(type) else { continue }
        let frame = button.frame
        let origin = NSPoint(
            x: frame.midX - controlSize.width / 2,
            y: frame.midY - controlSize.height / 2
        )
        button.frame = NSRect(origin: origin, size: controlSize)
    }
}

@MainActor
final class AppCoordinator: NSObject, ObservableObject {
    @Published var mainPath: [MainDestination] = []
    @Published var mainSheet: MainSheet?
    @Published var settingsDestination: SettingsDestination = .section(.general)
    @Published var pendingURLText = ""
    @Published var noticeMessage: String?
    @Published private(set) var activeBrowserRequest: AddDownloadsRequest?

    let store: AppStore
    let mainViewState = MainViewState()
    private var menuBarController: MenuBarController?
    private let utilityPanels = UtilityPanelController()
    private weak var mainWindow: NSWindow?
    private weak var settingsWindow: NSWindow?
    private weak var aboutWindow: NSWindow?
    private var openMainWindowAction: (() -> Void)?
    private var openSettingsWindowAction: (() -> Void)?
    private var openAboutWindowAction: (() -> Void)?
    private var mainWindowCreationInFlight = false
    private var settingsWindowCreationInFlight = false
    private var aboutWindowCreationInFlight = false
    private var focusMainWindowWhenRegistered = false
    private var focusSettingsWindowWhenRegistered = false
    private var browserRequests = BrowserDownloadRequestQueue()
    private var browserConfirmationSession: BrowserConfirmationSession?
    let updates = AppUpdateController()
    let fileActions = FileQuickActionController()

    init(store: AppStore) {
        self.store = store
        super.init()
        fileActions.onPresent = { [weak self] session in
            guard let self else { return }
            utilityPanels.showFileAction(session, coordinator: self)
        }
        updates.onNotice = { [weak self] message in self?.showNotice(message) }
        updates.prepareForRelaunch = { [weak store] build in
            guard let store else { throw UpdateRoutingError.invalidResponse }
            try await store.prepareForUpdateRestart(targetBuild: build)
        }
        updates.discardRelaunchRecovery = { [weak store] in store?.discardUpdateRestartRecovery() }
        store.onBrowserDownloadRequest = { [weak self] request in
            self?.presentBrowserDownload(request)
        }
        store.downloadList.onDownloadStarted = { [weak self] record in
            self?.handleDownloadStarted(record)
        }
        store.downloadList.onDownloadCompleted = { [weak self] record in
            self?.handleDownloadCompleted(record)
        }
    }

    private func handleDownloadStarted(_ record: DownloadRecord) {
        store.downloadList.acknowledgeProgress()
        guard store.settings.showDownloadProgressDialog else { return }
        guard record.status == .preparing || record.status == .downloading || record.status == .retrying else {
            return
        }
        showProgressPanel(
            for: record,
            focus: store.settings.focusDownloadProgressDialogOnStart
        )
    }

    private func handleDownloadCompleted(_ record: DownloadRecord) {
        closeProgressPanel(for: record.id)
        let shouldShow = record.taskSettings?.showCompletionDialog
            ?? store.settings.showDownloadCompletionDialog
        guard shouldShow else {
            store.downloadList.acknowledgeCompletion()
            return
        }
        showCompletionPanel(
            for: record,
            focus: store.settings.focusDownloadCompletionDialogOnFinish
        )
    }

    func attachMenuBar() {
        guard menuBarController == nil else { return }
        menuBarController = MenuBarController(
            actions: .init(
                showMain: { [weak self] in self?.showMainWindow() },
                newDownload: { [weak self] in self?.presentAddDownload(fromClipboard: true) },
                toggleSpeedLimiter: { [weak self] in self?.store.toggleSpeedLimiter() },
                startQueue: { [weak self] id in self?.store.startQueue(id) },
                stopQueue: { [weak self] id in self?.store.stopQueue(id) },
                stopAll: { [weak self] in self?.store.downloadList.stopAll() },
                settings: { [weak self] in self?.presentSettings() },
                quit: { NSApp.terminate(nil) }
            ),
            speedLimiterState: { [weak self] in
                guard let self else { return .init(enabled: false, summary: "全局限速已关闭") }
                let cap = ByteQuantityText.format(bytes: store.settings.speedLimit, unit: store.settings.speedUnit, isSpeed: true)
                return .init(enabled: store.settings.speedLimiterEnabled, summary: "\(store.speedLimiterStatus) · \(cap)")
            },
            queueStates: { [weak self] in
                guard let self else { return [] }
                let downloads = store.downloadList.downloads
                return store.queues.map { queue in
                    let records = downloads.filter { $0.queueID == queue.id }
                    return .init(id: queue.id, name: queue.name,
                        canStart: records.contains { $0.sourceRefreshReason == nil && [.added, .paused, .failed, .cancelled].contains($0.status) },
                        canStop: records.contains { [.preparing, .downloading, .retrying].contains($0.status) })
                }
            },
            canStopAll: { [weak self] in
                self?.store.downloadList.downloads.contains { [.preparing, .downloading, .retrying].contains($0.status) } ?? false
            }
        )
    }

    func applyWindowSettings() {
        guard let window = mainWindow else { return }
        window.titlebarSeparatorStyle = .automatic
        if store.settings.mergeTopBarWithTitleBar {
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
        } else {
            window.styleMask.remove(.fullSizeContentView)
            window.titleVisibility = .visible
            window.titlebarAppearsTransparent = false
        }
        // Keep navigation and list controls at the standard size in both title bar modes.
        window.toolbarStyle = .unified
        normalizeWindowControls(in: window)
    }

    func applyTheme(_ rawValue: String, to window: NSWindow?) {
        window?.appearance = AppTheme(rawValue).windowAppearance
    }

    func applyThemeToMainWindow(_ rawValue: String) {
        applyTheme(rawValue, to: resolvedMainWindow())
    }

    func applyThemeToSettingsWindow(_ rawValue: String) {
        applyTheme(rawValue, to: resolvedSettingsWindow())
    }

    func registerAboutWindow(_ window: NSWindow?) {
        guard let window else { return }
        aboutWindowCreationInFlight = false
        aboutWindow = window
        window.identifier = NSUserInterfaceItemIdentifier("com.cooldownloadmanager.about-window")
        applyTheme(store.settings.theme, to: window)
    }

    func applyThemeToAboutWindow(_ rawValue: String) {
        applyTheme(rawValue, to: aboutWindow)
    }

    func configureMainWindowOpener(_ action: @escaping () -> Void) {
        openMainWindowAction = action
    }

    func configureSettingsWindowOpener(_ action: @escaping () -> Void) {
        openSettingsWindowAction = action
    }

    func configureAboutWindowOpener(_ action: @escaping () -> Void) {
        openAboutWindowAction = action
    }

    func showAboutWindow() {
        if let aboutWindow, aboutWindow.windowNumber != 0 {
            NSApp.activate(ignoringOtherApps: true)
            if aboutWindow.isMiniaturized { aboutWindow.deminiaturize(nil) }
            aboutWindow.makeKeyAndOrderFront(nil)
        } else {
            guard !aboutWindowCreationInFlight, let openAboutWindowAction else { return }
            aboutWindowCreationInFlight = true
            openAboutWindowAction()
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.aboutWindowCreationInFlight = false
            }
        }
    }

    func registerMainWindow(_ window: NSWindow?) {
        guard let window else { return }
        mainWindowCreationInFlight = false
        let mainWindowIdentifier = "com.cooldownloadmanager.main-window"
        NSApp.windows
            .filter {
                $0 !== window
                    && $0.windowNumber != 0
                    && $0.identifier?.rawValue == mainWindowIdentifier
            }
            .forEach { $0.close() }
        mainWindow = window
        window.identifier = NSUserInterfaceItemIdentifier(mainWindowIdentifier)
        window.title = "下载"
        window.minSize = NSSize(width: 1_200, height: 640)
        applyWindowSettings()
        applyTheme(store.settings.theme, to: window)
        if focusMainWindowWhenRegistered {
            focusMainWindowWhenRegistered = false
            focusMainWindow(window)
        }
    }

    func showMainWindow() {
        _ = handleApplicationReopen()
    }

    /// Uses the scene opener registered at application launch, including when
    /// the main window has never appeared. Repeated requests share one creation.
    func handleApplicationReopen() -> Bool {
        if let window = resolvedMainWindow() {
            focusMainWindow(window)
            return true
        }

        guard let openMainWindowAction else { return false }
        guard !mainWindowCreationInFlight else { return true }
        // WindowGroup can release its NSWindow after the user closes it.
        // Ask SwiftUI to create a new one, then focus it after attachment.
        mainWindowCreationInFlight = true
        focusMainWindowWhenRegistered = true
        openMainWindowAction()
        DispatchQueue.main.async { [weak self] in
            self?.focusMainWindow()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.resolvedMainWindow() == nil else { return }
            self.mainWindowCreationInFlight = false
        }
        return true
    }

    func registerSettingsWindow(_ window: NSWindow?) {
        guard let window else { return }
        settingsWindowCreationInFlight = false
        settingsWindow = window
        window.identifier = NSUserInterfaceItemIdentifier("com.cooldownloadmanager.settings-window")
        window.title = "设置"
        // Keep the settings editor below the native title bar. Its custom
        // section header contains navigation controls and must not overlap the
        // traffic-light region when the window is resized.
        window.styleMask.remove(.fullSizeContentView)
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = false
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .automatic
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 920, height: 640)
        normalizeWindowControls(in: window)
        applyTheme(store.settings.theme, to: window)
        if focusSettingsWindowWhenRegistered {
            focusSettingsWindowWhenRegistered = false
            focusSettingsWindow(window)
        }
    }

    private func resolvedSettingsWindow() -> NSWindow? {
        if let settingsWindow, settingsWindow.windowNumber != 0 {
            return settingsWindow
        }
        settingsWindow = nil
        return NSApp.windows.first { window in
            window.windowNumber != 0
                && window.identifier?.rawValue == "com.cooldownloadmanager.settings-window"
        }
    }

    private func focusSettingsWindow(_ window: NSWindow? = nil) {
        guard let window = window ?? resolvedSettingsWindow() else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func showSettingsWindow() {
        guard let window = resolvedSettingsWindow() else {
            guard !settingsWindowCreationInFlight, let openSettingsWindowAction else { return }
            settingsWindowCreationInFlight = true
            focusSettingsWindowWhenRegistered = true
            openSettingsWindowAction()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.settingsWindowCreationInFlight = false
            }
            DispatchQueue.main.async { [weak self] in
                self?.focusSettingsWindow()
            }
            return
        }
        focusSettingsWindow(window)
    }

    private func resolvedMainWindow() -> NSWindow? {
        if let mainWindow, mainWindow.windowNumber != 0 {
            return mainWindow
        }
        mainWindow = nil
        return NSApp.windows.first { window in
            window.windowNumber != 0
                && window.identifier?.rawValue == "com.cooldownloadmanager.main-window"
        }
    }

    private func focusMainWindow(_ window: NSWindow? = nil) {
        guard let window = window ?? resolvedMainWindow() else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func presentAddDownload(fromClipboard: Bool = false) {
        if fromClipboard {
            let clipboardText = NSPasteboard.general.string(forType: .string) ?? ""
            if mainSheet == .addDownload {
                mainViewState.urlText = clipboardText
            } else {
                pendingURLText = clipboardText
            }
        }
        showMainWindow()
        mainSheet = .addDownload
    }

    func presentQRCodeShare(for record: DownloadRecord) {
        presentQRCodeShare(for: [record])
    }

    func presentQRCodeShare(for records: [DownloadRecord]) {
        guard !records.isEmpty else { return }
        utilityPanels.showQRCodeShare(records: records)
    }

    func presentQRCodeImport() {
        utilityPanels.showQRCodeImport { [weak self] sources in
            let items = sources.map { source in
                IntegrationDownloadCredential(link: source.link, headers: source.headers,
                    downloadPage: source.downloadPage, suggestedName: source.suggestedName, type: source.kind)
            }
            self?.presentBrowserDownload(AddDownloadsRequest(items: items))
        }
    }

    private func presentBrowserDownload(_ request: AddDownloadsRequest) {
        guard !request.items.isEmpty else { return }
        guard let next = browserRequests.enqueue(request) else { return }
        beginBrowserConfirmation(for: next)
    }

    private func beginBrowserConfirmation(for request: AddDownloadsRequest) {
        let session = BrowserConfirmationSession(request: request)
        browserConfirmationSession = session
        activeBrowserRequest = request
        showBrowserConfirmation(session)
    }

    private func showBrowserConfirmation(_ session: BrowserConfirmationSession) {
        let request = session.request
        utilityPanels.showBrowserConfirmation(
            request: request,
            defaultFolder: URL(
                fileURLWithPath: store.settings.defaultDownloadFolder,
                isDirectory: true
            ),
            queues: store.queues,
            categories: store.categories,
            service: store.service,
            blockAddWhenLoading: store.settings.blockAddWhenLoading,
            onChooseFolder: { [weak self] in
                self?.utilityPanels.chooseBrowserFolder()
            },
            onCancel: { [weak self] in
                self?.finishBrowserConfirmation(session, outcome: .cancelled)
            },
            onAdd: { [weak self] state, queueID, categoryID, startImmediately in
                self?.addBrowserDownload(
                    session: session,
                    state: state,
                    queueID: queueID,
                    categoryID: categoryID,
                    startImmediately: startImmediately
                )
            }
        )
    }

    private func addBrowserDownload(
        session: BrowserConfirmationSession,
        state: BrowserDownloadConfirmationState,
        queueID: DownloadID?,
        categoryID: DownloadID?,
        startImmediately: Bool
    ) {
        guard browserConfirmationSession === session,
              browserRequests.active == session.request,
              state.request == session.request, !session.isFinishing else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  browserConfirmationSession === session,
                  browserRequests.active == session.request else { return }
            let succeeded = await store.addDownload(
                link: state.urlText,
                name: state.nameText,
                folder: state.folderURL,
                queueID: queueID,
                categoryID: categoryID,
                startImmediately: startImmediately,
                integrationItems: session.request.items,
                browserCaptureID: session.request.captureId,
                submission: state.submission
            )
            if succeeded {
                finishBrowserConfirmation(session, outcome: .completed)
            }
        }
    }

    private enum BrowserConfirmationOutcome {
        case cancelled
        case completed
    }

    private func finishBrowserConfirmation(
        _ session: BrowserConfirmationSession,
        outcome: BrowserConfirmationOutcome
    ) {
        guard browserConfirmationSession === session,
              browserRequests.active == session.request, !session.isFinishing else { return }
        if let captureId = session.request.captureId {
            session.isFinishing = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard await store.finishBrowserCapture(captureId) else {
                    session.isFinishing = false
                    return
                }
                guard browserConfirmationSession === session else { return }
                closeBrowserConfirmation(session, outcome: outcome)
            }
        } else {
            closeBrowserConfirmation(session, outcome: outcome)
        }
    }

    private func closeBrowserConfirmation(_ session: BrowserConfirmationSession, outcome: BrowserConfirmationOutcome) {
        let next: AddDownloadsRequest?
        switch outcome {
        case .cancelled:
            next = browserRequests.cancel(session.request)
        case .completed:
            next = browserRequests.complete(session.request)
        }
        // Invalidate callbacks from this view before tearing down the panel.
        // A late SwiftUI/AppKit event must never finish a newer session.
        browserConfirmationSession = nil
        utilityPanels.closeBrowserConfirmation()
        activeBrowserRequest = next
        guard let next else { return }
        // Let the current button/window-close event finish before presenting
        // the next request.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.browserConfirmationSession == nil,
                  self.browserRequests.active == next else { return }
            self.beginBrowserConfirmation(for: next)
        }
    }

    func presentSettings() {
        settingsDestination = .section(.general)
        showSettingsWindow()
    }

    func presentQueues() {
        showMainWindow()
        mainPath = [.queues]
    }

    func presentBatchDownload() {
        showMainWindow()
        mainSheet = .batchDownload
    }

    func presentPerHostSettings() {
        settingsDestination = .perHost
        showSettingsWindow()
    }

    func presentCategories() {
        showMainWindow()
        mainPath = [.categories]
    }

    func openDetail(for id: DownloadID) {
        showMainWindow()
        mainPath = [.downloadDetail(id)]
    }

    func closeDetail() {
        if case .downloadDetail = mainPath.last {
            mainPath.removeLast()
        }
    }

    func presentChecksum(for ids: [DownloadID]) {
        guard !ids.isEmpty else { return }
        showMainWindow()
        mainSheet = .checksum(ids)
    }

    func closeChecksum() {
        if case .checksum = mainSheet {
            mainSheet = nil
        }
    }

    func closeMainSheet() {
        mainSheet = nil
    }

    func showProgressPanel(for record: DownloadRecord, focus: Bool) {
        utilityPanels.showProgress(record: record, store: store.downloadList, coordinator: self, focus: focus)
    }

    func closeProgressPanel(for id: DownloadID) {
        utilityPanels.closeProgress(for: id)
    }

    func showCompletionPanel(for record: DownloadRecord, focus: Bool) {
        utilityPanels.showCompletion(record: record, store: store.downloadList, coordinator: self, focus: focus)
    }

    func showNotice(_ message: String) {
        showMainWindow()
        noticeMessage = message
    }

    func startUpdaterIfConfigured() {
        updates.startIfConfigured()
    }

    func checkForUpdates() {
        showMainWindow()
        updates.checkForUpdates()
    }

    func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    func openFile(_ record: DownloadRecord) {
        guard record.status == .completed else { return }
        DownloadFileOpener.open(record) { [weak self] message in
            if let message { self?.showNotice(message) }
        }
    }

    func startFileQuickAction(_ record: DownloadRecord) {
        guard let current = store.downloadList.record(id: record.id),
              current.status == .completed else {
            showNotice("下载记录已变更，请重新选择已完成的任务。")
            return
        }
        guard fileActions.start(current) != nil else {
            showNotice("文件已被移动、删除，或不支持快速安装。")
            return
        }
    }

    func openQuickArchive(_ record: DownloadRecord, onOpened: (() -> Void)? = nil, onFailure: ((String) -> Void)? = nil) {
        guard let current = store.downloadList.record(id: record.id), current.status == .completed else {
            let message = "下载记录已变更，请重新选择已完成的任务。"
            if let onFailure { onFailure(message) } else { showNotice(message) }
            return
        }
        if NSWorkspace.shared.urlForApplication(toOpen: current.destinationURL) == nil {
            DownloadFileOpener.chooseApplication(for: current, message: "未找到此格式的默认应用，请选择用于解压的应用。") { [weak self] error in
                if let error {
                    if let onFailure { onFailure(error) } else { self?.showNotice(error) }
                } else { onOpened?() }
            }
            return
        }
        DownloadFileOpener.open(current) { [weak self] message in
            guard let message else { onOpened?(); return }
            // Cancellation leaves the completion window and source untouched;
            // choosing an app does not change the system file association.
            DownloadFileOpener.chooseApplication(for: current, message: message) { [weak self] selectionError in
                guard let selectionError else { onOpened?(); return }
                let text = "\(message)\n\(selectionError)"
                if let onFailure { onFailure(text) } else { self?.showNotice(text) }
            }
        }
    }

    func revealFile(_ record: DownloadRecord) {
        NSWorkspace.shared.activateFileViewerSelecting([record.destinationURL])
    }
}

/// Owns browser requests independently from MainSheet. Cancellation leaves a
/// short-lived tombstone so HTTP/native fallback duplicates cannot reopen a
/// confirmation immediately after the user dismisses it.
struct BrowserDownloadRequestQueue: Equatable {
    static let cancellationSuppressionDuration: TimeInterval = 10

    /// The browser and native-messaging paths can describe one download with
    /// different presentation metadata. Compare only the source identity so a
    /// fallback request cannot become a second confirmation session.
    private struct BrowserDownloadRequestKey: Equatable {
        private let items: [BrowserDownloadIdentity]
        private let captureId: String?

        init(_ request: AddDownloadsRequest) {
            items = request.items.map(BrowserDownloadIdentity.init)
            captureId = request.captureId
        }

        func isCompatible(with other: Self) -> Bool {
            if captureId != nil || other.captureId != nil {
                return captureId != nil && captureId == other.captureId
            }
            return items.count == other.items.count && zip(items, other.items).allSatisfy {
                $0.isCompatible(with: $1)
            }
        }
    }

    private struct CancellationTombstone: Equatable {
        let key: BrowserDownloadRequestKey
        let expiresAt: Date
    }

    private(set) var active: AddDownloadsRequest?
    private(set) var pending: [AddDownloadsRequest] = []
    private var cancellationTombstones: [CancellationTombstone] = []

    mutating func enqueue(
        _ request: AddDownloadsRequest,
        now: Date = Date()
    ) -> AddDownloadsRequest? {
        pruneTombstones(at: now)
        guard !request.items.isEmpty else { return nil }
        let key = BrowserDownloadRequestKey(request)
        guard !isCancellationSuppressed(key, at: now) else { return nil }
        guard active.map({ !BrowserDownloadRequestKey($0).isCompatible(with: key) }) ?? true,
              !pending.contains(where: {
                  BrowserDownloadRequestKey($0).isCompatible(with: key)
              }) else {
            return nil
        }
        guard active == nil else {
            pending.append(request)
            return nil
        }
        active = request
        return request
    }

    mutating func cancel(
        _ request: AddDownloadsRequest,
        now: Date = Date()
    ) -> AddDownloadsRequest? {
        finish(request, suppressLateDuplicate: true, now: now)
    }

    mutating func complete(
        _ request: AddDownloadsRequest,
        now: Date = Date()
    ) -> AddDownloadsRequest? {
        finish(request, suppressLateDuplicate: false, now: now)
    }

    mutating func finish(
        _ request: AddDownloadsRequest,
        suppressLateDuplicate: Bool = false,
        now: Date = Date()
    ) -> AddDownloadsRequest? {
        pruneTombstones(at: now)
        guard let activeRequest = active, activeRequest == request else {
            return nil
        }
        let activeKey = BrowserDownloadRequestKey(activeRequest)
        if suppressLateDuplicate {
            cancellationTombstones.removeAll {
                $0.key.isCompatible(with: activeKey)
            }
            cancellationTombstones.append(CancellationTombstone(
                key: activeKey,
                expiresAt: now.addingTimeInterval(Self.cancellationSuppressionDuration)
            ))
        }
        // A duplicate may already be queued from another integration path.
        // It must not be promoted after this session is dismissed or completed.
        pending.removeAll {
            BrowserDownloadRequestKey($0).isCompatible(with: activeKey)
        }
        active = pending.isEmpty ? nil : pending.removeFirst()
        return active
    }

    private mutating func pruneTombstones(at now: Date) {
        cancellationTombstones.removeAll { $0.expiresAt <= now }
    }

    private func isCancellationSuppressed(
        _ key: BrowserDownloadRequestKey,
        at now: Date
    ) -> Bool {
        cancellationTombstones.contains {
            $0.key.isCompatible(with: key) && $0.expiresAt > now
        }
    }
}

@MainActor
private final class UtilityPanelController: NSObject, NSWindowDelegate {
    private var progressPanels: [DownloadID: NSPanel] = [:]
    private var completionPanels: [DownloadID: NSPanel] = [:]
    private var fileActionPanels: [UUID: NSPanel] = [:]
    private var completionCloses: [DownloadID: () -> Void] = [:]
    private var browserConfirmationPanel: NSPanel?
    private var browserConfirmationState: BrowserDownloadConfirmationState?
    private var browserConfirmationClose: (() -> Void)?
    private var browserFolderPanel: NSOpenPanel?
    private var qrSharePanel: NSPanel?
    private var qrImportPanel: NSPanel?

    func showProgress(record: DownloadRecord, store: DownloadListStore, coordinator: AppCoordinator, focus: Bool) {
        let id = record.id
        hideProgressPanel(for: id)
        let content = DownloadProgressView(
            record: record,
            store: store,
            coordinator: coordinator,
            onClose: { [weak self] in self?.hideProgressPanel(for: id) }
        )
        let panel = panel(
            existing: nil,
            title: "下载进度",
            size: NSSize(width: 820, height: 540),
            floatsAboveNormalWindows: false,
            content: content
        )
        panel.identifier = NSUserInterfaceItemIdentifier(
            "com.cooldownloadmanager.progress.\(id)"
        )
        progressPanels[id] = panel
        positionProgressPanel(panel, index: progressPanels.count - 1)
        // Browser-triggered downloads may arrive while another app is active;
        // order the panel in front without forcing activation when focus is off.
        present(panel, focus: focus, orderFrontRegardless: true, centerIfNeeded: false)
    }

    func closeProgress(for id: DownloadID) {
        hideProgressPanel(for: id)
    }

    private func positionProgressPanel(_ panel: NSPanel, index: Int) {
        panel.center()
        let offset = CGFloat(index % 5) * 28
        panel.setFrameOrigin(
            NSPoint(
                x: panel.frame.origin.x + offset,
                y: panel.frame.origin.y - offset
            )
        )
    }

    func showCompletion(record: DownloadRecord, store: DownloadListStore, coordinator: AppCoordinator, focus: Bool) {
        let id = record.id
        hideCompletionPanel(for: id, store: nil)
        let close: () -> Void = { [weak self, weak store] in
            self?.hideCompletionPanel(for: id, store: store)
        }
        let content = CompletionView(
            record: record,
            store: store,
            coordinator: coordinator,
            onClose: close
        )
        let panel = panel(
            existing: nil,
            title: "下载完成",
            size: NSSize(width: 640, height: 360),
            floatsAboveNormalWindows: false,
            content: content
        )
        panel.identifier = NSUserInterfaceItemIdentifier(
            "com.cooldownloadmanager.completion.\(id)"
        )
        completionPanels[id] = panel
        completionCloses[id] = close
        // Each completed task owns its own panel. Stagger newly created panels
        // so two simultaneous completions remain visibly independent instead
        // of appearing as one panel whose content was replaced.
        positionCompletionPanel(panel, index: completionPanels.count - 1)
        present(panel, focus: focus, orderFrontRegardless: true, centerIfNeeded: false)
    }

    private func positionCompletionPanel(_ panel: NSPanel, index: Int) {
        panel.center()
        let offset = CGFloat(index % 5) * 28
        panel.setFrameOrigin(
            NSPoint(
                x: panel.frame.origin.x + offset,
                y: panel.frame.origin.y - offset
            )
        )
    }

    func showFileAction(_ session: FileQuickActionSession, coordinator: AppCoordinator) {
        if let existing = fileActionPanels[session.id] {
            present(existing, focus: true)
            return
        }
        let close = { [weak self] in self?.hideFileAction(session.id) }
        let content = FileQuickActionView(session: session, coordinator: coordinator, onClose: { close() })
        let window = panel(existing: nil, title: "文件安装", size: NSSize(width: 640, height: 420),
            floatsAboveNormalWindows: false, content: content)
        window.identifier = NSUserInterfaceItemIdentifier("com.cooldownloadmanager.file-action.\(session.id)")
        fileActionPanels[session.id] = window
        present(window, focus: true)
    }

    private func hideFileAction(_ id: UUID) {
        guard let window = fileActionPanels.removeValue(forKey: id) else { return }
        window.orderOut(nil)
        window.contentViewController = nil
    }

    func showQRCodeShare(records: [DownloadRecord]) {
        hideQRCodeShare()
        let content = QRCodeShareView(records: records, onClose: { [weak self] in self?.hideQRCodeShare() })
        let window = panel(existing: nil, title: "分享二维码", size: NSSize(width: 640, height: 740),
            floatsAboveNormalWindows: false, content: content)
        window.identifier = NSUserInterfaceItemIdentifier("com.cooldownloadmanager.qr-share")
        qrSharePanel = window
        present(window, focus: true)
    }

    func showQRCodeImport(onImport: @escaping ([DownloadSource]) -> Void) {
        if let window = qrImportPanel { present(window, focus: true); return }
        let content = QRCodeImportView(onImport: { [weak self] sources in
            self?.hideQRCodeImport()
            onImport(sources)
        }, onClose: { [weak self] in self?.hideQRCodeImport() })
        let window = panel(existing: nil, title: "扫描下载二维码", size: NSSize(width: 700, height: 620),
            floatsAboveNormalWindows: false, content: content)
        window.identifier = NSUserInterfaceItemIdentifier("com.cooldownloadmanager.qr-import")
        qrImportPanel = window
        present(window, focus: true)
    }

    private func hideQRCodeShare() {
        qrSharePanel?.orderOut(nil)
        qrSharePanel?.contentViewController = nil
        qrSharePanel = nil
    }

    private func hideQRCodeImport() {
        qrImportPanel?.orderOut(nil)
        qrImportPanel?.contentViewController = nil
        qrImportPanel = nil
    }

    func showBrowserConfirmation(
        request: AddDownloadsRequest,
        defaultFolder: URL,
        queues: [IntegrationQueue],
        categories: [DownloadCategory],
        service: DownloadService?,
        blockAddWhenLoading: Bool,
        onChooseFolder: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onAdd: @escaping (BrowserDownloadConfirmationState, DownloadID?, DownloadID?, Bool) -> Void
    ) {
        // Each confirmation owns its panel. Reusing an NSWindow lets a stale
        // close event from the previous request target the next request.
        dismissBrowserConfirmationPanel()
        let state = BrowserDownloadConfirmationState(
            request: request,
            defaultFolder: defaultFolder
        )
        browserConfirmationState = state
        browserConfirmationClose = {
            guard !state.submission.isSubmitting else { return }
            onCancel()
        }
        let content = BrowserDownloadConfirmationView(
            state: state,
            queues: queues,
            categories: categories,
            service: service,
            blockAddWhenLoading: blockAddWhenLoading,
            onChooseFolder: onChooseFolder,
            onCancel: onCancel,
            onAdd: { queueID, categoryID, startImmediately in
                onAdd(state, queueID, categoryID, startImmediately)
            }
        )
        let panel = panel(
            existing: nil,
            title: "确认下载",
            size: NSSize(width: 700, height: 620),
            floatsAboveNormalWindows: false,
            content: content
        )
        panel.identifier = NSUserInterfaceItemIdentifier(
            "com.cooldownloadmanager.browser-confirmation"
        )
        browserConfirmationPanel = panel
        present(panel, focus: true, orderFrontRegardless: true)
    }

    func chooseBrowserFolder() {
        guard let panel = browserConfirmationPanel,
              let state = browserConfirmationState else { return }
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.allowedContentTypes = [.folder]
        openPanel.directoryURL = state.folderURL
        browserFolderPanel = openPanel
        openPanel.beginSheetModal(for: panel) { [weak self] response in
            defer {
                if self?.browserFolderPanel === openPanel {
                    self?.browserFolderPanel = nil
                }
            }
            guard response == .OK, let url = openPanel.url else { return }
            guard self?.browserConfirmationState === state else { return }
            state.folderURL = url
            state.submission.folderWasChosen = true
        }
    }

    private func panel<Content: View>(
        existing: NSPanel?,
        title: String,
        size: NSSize,
        floatsAboveNormalWindows: Bool,
        content: Content
    ) -> NSPanel {
        let panel = existing ?? UtilityPanel(
            contentRect: NSRect(origin: .zero, size: size),
            // Keep the transparent title bar inside the glass surface so the
            // traffic-light controls do not float above the panel boundary.
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.isFloatingPanel = floatsAboveNormalWindows
        panel.level = floatsAboveNormalWindows ? .floating : .normal
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.isMovableByWindowBackground = true
        panel.minSize = size
        panel.setContentSize(size)
        normalizeWindowControls(in: panel)
        panel.contentViewController = LiquidGlassPanelViewController(rootView: content)
        return panel
    }

    private func present(
        _ panel: NSPanel,
        focus: Bool,
        orderFrontRegardless: Bool = false,
        centerIfNeeded: Bool = true
    ) {
        if centerIfNeeded, !panel.isVisible {
            panel.center()
        }
        if focus {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else if orderFrontRegardless {
            panel.orderFrontRegardless()
        } else {
            panel.orderFront(nil)
        }
    }

    private func hideProgressPanel(for id: DownloadID) {
        guard let panel = progressPanels.removeValue(forKey: id) else { return }
        panel.orderOut(nil)
        panel.contentViewController = nil
    }

    private func hideCompletionPanel(for id: DownloadID, store: DownloadListStore?) {
        store?.acknowledgeCompletion()
        completionCloses[id] = nil
        guard let panel = completionPanels.removeValue(forKey: id) else { return }
        panel.orderOut(nil)
        panel.contentViewController = nil
    }

    func closeBrowserConfirmation() {
        dismissBrowserConfirmationPanel()
    }

    private func dismissBrowserConfirmationPanel() {
        let folderPanel = browserFolderPanel
        browserFolderPanel = nil
        browserConfirmationState?.submission.cancelPreviews()
        browserConfirmationState = nil
        browserConfirmationClose = nil
        folderPanel?.cancel(nil)
        guard let panel = browserConfirmationPanel else { return }
        browserConfirmationPanel = nil
        panel.delegate = nil
        panel.contentViewController = nil
        panel.orderOut(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === qrSharePanel { hideQRCodeShare(); return false }
        if sender === qrImportPanel { hideQRCodeImport(); return false }
        if let id = fileActionPanels.first(where: { $0.value === sender })?.key {
            hideFileAction(id)
            return false
        }
        if sender.identifier?.rawValue == "com.cooldownloadmanager.browser-confirmation" {
            guard sender === browserConfirmationPanel else {
                // This is a retired panel. It must not invoke the callback
                // belonging to the currently visible confirmation.
                sender.orderOut(nil)
                return false
            }
            let close = browserConfirmationClose
            if let close {
                close()
            } else {
                dismissBrowserConfirmationPanel()
            }
            return false
        }
        if let progressID = progressPanels.first(where: { $0.value === sender })?.key {
            progressPanels.removeValue(forKey: progressID)
            sender.contentViewController = nil
        }
        if let completionID = completionPanels.first(where: { $0.value === sender })?.key {
            completionCloses[completionID]?()
            // The close callback removes the panel from the dictionary. Keep
            // this fallback for a callback that was already cleared.
            completionPanels.removeValue(forKey: completionID)
            completionCloses.removeValue(forKey: completionID)
        }
        sender.orderOut(nil)
        return false
    }
}

enum UtilityPanelMouseTarget: Equatable {
    case systemWindowButton
    case interactiveContent
    case emptyHeader
    case nonHeaderContent
}

enum UtilityPanelEventRouting {
    static func shouldBeginDrag(for target: UtilityPanelMouseTarget) -> Bool {
        target == .emptyHeader
    }
}

/// Captures only the empty header area before SwiftUI content receives the
/// mouse event and applies the pointer delta directly to the panel frame.
private final class UtilityPanel: NSPanel {
    private let fallbackHeaderHeight: CGFloat = 64
    private let minimumHeaderHeight: CGFloat = 44
    private let maximumHeaderHeight: CGFloat = 96

    private struct DragState {
        let startMouseLocation: NSPoint
        let startOrigin: NSPoint
    }

    private var dragState: DragState?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            guard UtilityPanelEventRouting.shouldBeginDrag(for: mouseTarget(for: event)) else {
                super.sendEvent(event)
                return
            }
            dragState = DragState(
                startMouseLocation: NSEvent.mouseLocation,
                startOrigin: frame.origin
            )
        case .leftMouseDragged:
            guard let dragState else {
                super.sendEvent(event)
                return
            }
            let current = NSEvent.mouseLocation
            setFrameOrigin(NSPoint(
                x: dragState.startOrigin.x + current.x - dragState.startMouseLocation.x,
                y: dragState.startOrigin.y + current.y - dragState.startMouseLocation.y
            ))
        case .leftMouseUp:
            guard dragState != nil else {
                super.sendEvent(event)
                return
            }
            self.dragState = nil
        default:
            super.sendEvent(event)
        }
    }

    override func resignMain() {
        dragState = nil
        super.resignMain()
    }

    override func orderOut(_ sender: Any?) {
        dragState = nil
        super.orderOut(sender)
    }

    private func mouseTarget(for event: NSEvent) -> UtilityPanelMouseTarget {
        guard let contentView else { return .nonHeaderContent }
        let point = contentView.convert(event.locationInWindow, from: nil)

        if standardWindowButtonFrames.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(event.locationInWindow) }) {
            return .systemWindowButton
        }

        guard movableHeaderRect(for: contentView).contains(point) else {
            return .nonHeaderContent
        }

        guard let hitView = contentView.hitTest(point) else {
            return .emptyHeader
        }
        return containsInteractiveView(hitView, contentView: contentView)
            ? .interactiveContent
            : .emptyHeader
    }

    private var standardWindowButtonFrames: [NSRect] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
            guard let button = standardWindowButton(type) else { return nil }
            return button.convert(button.bounds, to: nil)
        }
    }

    private func movableHeaderRect(for contentView: NSView) -> NSRect {
        let bounds = contentView.bounds
        guard bounds.height > minimumHeaderHeight else { return .zero }

        // `contentLayoutRect` tracks the actual title-bar geometry across
        // full-size content layouts. Fall back only when AppKit has not laid
        // out the window yet (for example during the first event).
        let inferredHeight = frame.height - contentLayoutRect.height
        let resolvedHeaderHeight = (minimumHeaderHeight...maximumHeaderHeight).contains(inferredHeight)
            ? inferredHeight
            : fallbackHeaderHeight
        let headerHeight = min(
            bounds.height,
            max(
                minimumHeaderHeight,
                resolvedHeaderHeight
            )
        )
        return NSRect(
            x: bounds.minX,
            y: bounds.maxY - headerHeight,
            width: bounds.width,
            height: headerHeight
        )
    }

    private func containsInteractiveView(_ view: NSView, contentView: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current, candidate !== contentView {
            if !candidate.mouseDownCanMoveWindow
                || candidate is NSControl
                || candidate is NSTextView
                || candidate is NSScrollView
                || candidate is NSClipView {
                return true
            }
            current = candidate.superview
        }
        return false
    }
}
