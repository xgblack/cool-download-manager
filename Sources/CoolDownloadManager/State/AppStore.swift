import Foundation
import AppKit
import SwiftUI
import ServiceManagement
import CoolDownloadCore
import CoolDownloadIntegration

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var isReady = false
    @Published var errorMessage: String?
    @Published var noticeMessage: String?
    @Published private(set) var queues: [IntegrationQueue] = []
    @Published private(set) var queueModels: [DownloadQueueModel] = []
    @Published private(set) var categories: [DownloadCategory] = []
    @Published private(set) var perHostSettings: [PerHostSettingsItem] = []
    @Published private(set) var settings: AppSettingsModel
    @Published private(set) var appliedGlobalSpeedLimit: Int64 = 0
    @Published private(set) var speedLimitMonitoringWarning: String?
    private let activityMonitor = ApplicationActivityMonitor()
    private var desiredGlobalSpeedLimit: Int64 = 0
    private var speedLimitUpdateTask: Task<Void, Never>?

    @Published private(set) var autoStartStatus = SMAppService.mainApp.status

    let service: DownloadService?
    var downloadList: DownloadListStore
    var onBrowserDownloadRequest: ((AddDownloadsRequest) -> Void)?
    var onStartupFinished: ((String?) -> Void)?
    private var browserIntegrationHandler: CoreDownloadIntegrationHandler?
    private let store: DownloadStore?
    private let settingsStore: SettingsStore?
    private let settingsStoreInitializationError: SettingsStoreError?
    private let settingsURL: URL
    private let queueStore: QueueStore?
    private let categoryStore: CategoryStore?
    private let perHostSettingsStore: PerHostSettingsStore?
    private let hostPerformanceStore: HostPerformanceStore?
    private var integrationServer: LoopbackHTTPServer?
    private var integrationGeneration = UUID()
    private var queueScheduleTask: Task<Void, Never>?
    private var queueEventTask: Task<Void, Never>?
    private var downloadEventTask: Task<Void, Never>?
    private var missingFileTask: Task<Void, Never>?
    private var scheduledQueueStates: [DownloadID: Bool] = [:]
    private var notificationStatuses: [DownloadID: DownloadStatus] = [:]
    private var isShuttingDown = false

    init(
        dataRoot: URL = AppPaths.applicationSupportDirectory(),
        cacheRoot: URL = AppPaths.cachesDirectory(),
        settingsStoreFactory: (URL) throws -> SettingsStore = { try SettingsStore(dataRoot: $0) }
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let initialSettings = AppSettingsModel.defaults(home: home)
        let defaultFolder = URL(fileURLWithPath: initialSettings.defaultDownloadFolder, isDirectory: true)
        var loadedSettingsStore: SettingsStore?
        var loadedSettingsStoreError: SettingsStoreError?
        do {
            loadedSettingsStore = try settingsStoreFactory(dataRoot)
        } catch let error as SettingsStoreError {
            loadedSettingsStore = nil
            loadedSettingsStoreError = error
        } catch {
            loadedSettingsStore = nil
            loadedSettingsStoreError = .writeFailed(
                dataRoot.appendingPathComponent("appSettings.json"),
                error.localizedDescription
            )
        }
        self.settingsStore = loadedSettingsStore
        self.settingsStoreInitializationError = loadedSettingsStoreError
        self.settingsURL = dataRoot.standardizedFileURL.appendingPathComponent("appSettings.json")
        self.settings = initialSettings
        let metadataDatabase: MetadataDatabase?
        let metadataDatabaseError: Error?
        do {
            metadataDatabase = try MetadataDatabase.shared(rootURL: dataRoot)
            metadataDatabaseError = nil
        } catch {
            metadataDatabase = nil
            metadataDatabaseError = error
        }
        self.perHostSettingsStore = metadataDatabase.flatMap {
            try? PerHostSettingsStore(dataRoot: dataRoot, database: $0)
        }
        self.hostPerformanceStore = try? HostPerformanceStore(dataRoot: cacheRoot)

        do {
            guard let metadataDatabase else {
                if let metadataDatabaseError {
                    throw metadataDatabaseError
                }
                throw MetadataDatabaseError.loadFailed(
                    dataRoot.appendingPathComponent("metadata.sqlite"),
                    "无法创建共享元数据数据库"
                )
            }
            let store = try DownloadStore(rootURL: dataRoot, database: metadataDatabase)
            self.store = store
            let environment = ProcessInfo.processInfo.environment
            let maxConcurrent = environment["CDM_MAX_CONCURRENT_DOWNLOADS"].flatMap(Int.init) ?? 3
            let rangeConnections = environment["CDM_RANGE_CONNECTIONS"].flatMap(Int.init)
                ?? initialSettings.threadCount
            self.service = DownloadService(
                store: store,
                defaultFolder: defaultFolder,
                schedulerConfiguration: DownloadSchedulerConfiguration(
                    maxConcurrentDownloads: maxConcurrent,
                    maxConnectionsPerDownload: rangeConnections,
                    dynamicPartCreation: initialSettings.dynamicPartCreation,
                    minimumPartSize: initialSettings.minimumPartSize,
                    appendExtensionToIncompleteDownloads: initialSettings.appendExtensionToIncompleteDownloads,
                    useSparseFileAllocation: initialSettings.useSparseFileAllocation,
                    deletePartialFileOnDownloadCancellation: initialSettings.deletePartialFileOnDownloadCancellation,
                    speedLimit: initialSettings.speedLimiterEnabled ? initialSettings.speedLimit : 0,
                    userAgent: initialSettings.userAgent,
                    useServerLastModifiedTime: initialSettings.useServerLastModifiedTime
                ),
                hostPerformanceStore: hostPerformanceStore
            )
        } catch {
            self.store = nil
            self.service = nil
            self.errorMessage = error.localizedDescription
        }

        self.downloadList = DownloadListStore(service: service)
        self.queueStore = metadataDatabase.flatMap {
            try? QueueStore(dataRoot: dataRoot, database: $0)
        }
        self.categoryStore = metadataDatabase.flatMap {
            try? CategoryStore(dataRoot: dataRoot, defaultFolder: defaultFolder, database: $0)
        }
        self.downloadList.onRemovedIDs = { [weak self] ids in
            self?.removeMetadataReferences(for: ids)
        }

        activityMonitor.onChange = { [weak self] _ in self?.refreshSpeedLimiter() }
        Task { [weak self] in
            await self?.boot()
        }
    }

    deinit {
        queueScheduleTask?.cancel()
        queueEventTask?.cancel()
        downloadEventTask?.cancel()
        missingFileTask?.cancel()
        speedLimitUpdateTask?.cancel()
        integrationServer?.stop()
    }

    func boot() async {
        guard !isShuttingDown else { return }
        guard let service else {
            if errorMessage == nil {
                errorMessage = "无法创建下载核心"
            }
            onStartupFinished?(errorMessage)
            return
        }

        do {
            try await service.boot()
            guard !isShuttingDown else {
                await service.shutdown()
                return
            }

            await downloadList.reload()
            let initialSnapshot = await service.snapshot()
            notificationStatuses = Dictionary(
                uniqueKeysWithValues: initialSnapshot.downloads.map { ($0.id, $0.status) }
            )
            downloadList.beginObserving()
            await reloadPerHostSettings()
            await service.updatePerHostSettings(perHostSettings)
            do {
                if let settingsStore {
                    do {
                        let loadedSettings = try await settingsStore.load()
                        settings = loadedSettings
                        await service.updateConfiguration(
                            schedulerConfiguration: schedulerConfiguration(for: loadedSettings),
                            retryPolicy: DownloadRetryPolicy(
                                maxAttempts: max(1, loadedSettings.maxDownloadRetryCount),
                                delay: .seconds(1)
                            ),
                            defaultFolder: URL(fileURLWithPath: loadedSettings.defaultDownloadFolder, isDirectory: true),
                            networkConfiguration: networkConfiguration(for: loadedSettings)
                        )
                        do {
                            try applyAutoStartOnBoot(loadedSettings.autoStartOnBoot)
                        } catch {
                            refreshAutoStartStatus()
                            errorMessage = "无法更新开机启动：\(error.localizedDescription)"
                        }
                        if loadedSettings.trackDeletedFilesOnDisk {
                            await reconcileMissingFiles()
                            startMissingFileMonitor()
                        }
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                await categoryStore?.updateDefaultFolder(
                    URL(fileURLWithPath: settings.defaultDownloadFolder, isDirectory: true)
                )
                await reloadQueues()
                await reloadCategories()
                await pruneMetadataReferences()
                await reloadQueues()
                await reloadCategories()
                startQueueScheduleMonitor()
                startQueueEventMonitor()
                startDownloadEventMonitor()
                try await startIntegration(service: service, settings: settings)
            } catch {
                errorMessage = error.localizedDescription
            }
            refreshSpeedLimiter()
            if let defaults = settingsStore?.defaults.defaults {
                do {
                    let recovery = UpdateRestartRecovery(defaults: defaults)
                    let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
                    let ids = try recovery.consume(currentBuild: build)
                    let recoverySnapshot = await service.snapshot()
                    let paused = Set(recoverySnapshot.downloads.filter { $0.status == .paused }.map(\.id))
                    for id in ids where paused.contains(id) {
                        do { try await service.start(id: id) }
                        catch { errorMessage = "更新已完成，但部分下载任务未能恢复：\(error.localizedDescription)" }
                    }
                } catch {
                    errorMessage = "更新恢复记录不可用，未自动启动下载任务。"
                }
            }
            isReady = true
            onStartupFinished?(nil)
        } catch {
            errorMessage = error.localizedDescription
            onStartupFinished?(errorMessage)
        }
    }

    func addFromBrowser(_ request: AddDownloadsRequest) async throws {
        guard !isShuttingDown else { throw AppInstanceError.stopping }
        guard isReady, let browserIntegrationHandler else {
            throw AppInstanceError.unavailable("下载核心尚未就绪")
        }
        try await browserIntegrationHandler.addFromBrowser(request)
    }

    func captureFromBrowser(_ request: AddDownloadsRequest) async throws -> BrowserCaptureReceipt {
        guard !isShuttingDown, isReady, let browserIntegrationHandler else { throw AppInstanceError.stopping }
        return try await browserIntegrationHandler.captureFromBrowser(request)
    }

    func browserCaptureStatus(_ request: BrowserCaptureStatusRequest) async throws -> BrowserCaptureReceipt? {
        guard !isShuttingDown, isReady, let browserIntegrationHandler else { throw AppInstanceError.stopping }
        return try await browserIntegrationHandler.browserCaptureStatus(request)
    }

    func finishBrowserCapture(_ id: String) async -> Bool {
        do {
            guard let browserIntegrationHandler else { throw AppInstanceError.stopping }
            try await browserIntegrationHandler.finishBrowserCapture(id: id)
            return true
        } catch {
            errorMessage = "浏览器下载受理状态未能保存，请重试。"
            return false
        }
    }

    func prepareForUpdateRestart(targetBuild: String) async throws {
        guard let service else { return }
        guard let defaults = settingsStore?.defaults.defaults else {
            throw SettingsStoreError.writeFailed(settingsURL, "无法保存更新后的下载恢复信息")
        }
        let snapshot = await service.snapshot()
        try Task.checkCancellation()
        try UpdateRestartRecovery(defaults: defaults).save(targetBuild: targetBuild, downloads: snapshot.downloads)
    }

    func discardUpdateRestartRecovery() {
        settingsStore?.defaults.defaults.removeObject(forKey: UpdateRestartRecovery.key)
    }

    func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        activityMonitor.setMonitoring(false)
        speedLimitUpdateTask?.cancel()
        queueScheduleTask?.cancel()
        queueScheduleTask = nil
        queueEventTask?.cancel()
        queueEventTask = nil
        downloadEventTask?.cancel()
        downloadEventTask = nil
        missingFileTask?.cancel()
        missingFileTask = nil

        // The application controller has stopped accepting private requests;
        // stop HTTP before persisting the core as well.
        let browserHandler = browserIntegrationHandler
        browserIntegrationHandler = nil
        integrationServer?.stop()
        integrationServer = nil
        await browserHandler?.stopBrowserDownloads()
        if let service {
            await service.shutdown()
        }
    }

    func addAndStart(link: String, name: String?, folder: URL) {
        Task {
            let submission = DownloadSubmissionState()
            if !(await addDownload(link: link, name: name, folder: folder, submission: submission)) {
                errorMessage = submission.errorMessage
            }
        }
    }

    /// Explicit folder choices take precedence over automatic category paths.
    func addDownload(
        link: String,
        name: String?,
        folder: URL,
        queueID: DownloadID? = nil,
        categoryID: DownloadID? = nil,
        startImmediately: Bool = true,
        integrationItems: [IntegrationDownloadCredential]? = nil,
        browserCaptureID: String? = nil,
        submission: DownloadSubmissionState
    ) async -> Bool {
        guard !submission.isSubmitting else { return false }
        submission.cancelPreviews()
        submission.isSubmitting = true
        submission.errorMessage = nil
        defer { submission.isSubmitting = false }
        guard let service else {
            submission.errorMessage = "下载核心尚未准备好"
            return false
        }
        // Retrying a preference failure must never create downloads again.
        if submission.tasksAdded {
            do {
                if submission.rememberFolder { try await saveDefaultDownloadFolder(folder) }
                return true
            } catch {
                submission.errorMessage = "任务已添加，默认目录未保存。" + error.localizedDescription
                return false
            }
        }
        let categoryStore = self.categoryStore
        let queueStore = self.queueStore
        let shouldUseCategories = settings.useCategoryByDefault && categoryID == nil
        var resolvedCategoryID = submission.resolvedCategoryID ?? categoryID
        var resolvedFolder = submission.resolvedFolder ?? folder
        if submission.resolvedFolder == nil, shouldUseCategories, let categoryStore {
            let firstLink = link
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .first ?? link
            let candidateName: String
            if let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedName.isEmpty {
                candidateName = trimmedName
            } else {
                let firstSource = try? DownloadSourceDraft.source(
                    link: firstLink.trimmingCharacters(in: .whitespacesAndNewlines), name: nil,
                    original: integrationItems?.first
                )
                candidateName = firstSource?.suggestedName
                    ?? firstSource.flatMap { submission.matchingPreview(for: $0)?.fileName }
                    ?? URL(string: firstLink)?.lastPathComponent ?? ""
            }
            if let category = try? await categoryStore.matchingCategory(
                fileName: candidateName,
                url: firstLink
            ) {
                resolvedCategoryID = category.id
                if !submission.folderWasChosen, !submission.rememberFolder, let path = category.downloadPath {
                    resolvedFolder = URL(fileURLWithPath: path, isDirectory: true)
                }
            }
        }
        let trimmedLink = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let links = trimmedLink
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !links.isEmpty else {
            submission.errorMessage = "请输入下载地址"
            return false
        }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitName = trimmedName?.isEmpty == false ? trimmedName : nil
        do {
            submission.resolvedFolder = resolvedFolder
            submission.resolvedCategoryID = resolvedCategoryID
            for (index, item) in links.enumerated().dropFirst(submission.addedIDs.count) {
                let source = try DownloadSourceDraft.source(
                    link: item,
                    name: links.count == 1 ? explicitName : nil,
                    original: integrationItems.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                )
                let id = try await service.add(AddDownloadRequest(
                    source: source,
                    folder: resolvedFolder.path,
                    name: links.count == 1 ? explicitName : nil,
                    queueID: queueID,
                    categoryID: resolvedCategoryID,
                    start: startImmediately,
                    browserCaptureID: index == 0 ? browserCaptureID : nil
                ), preview: submission.matchingPreview(for: source))
                submission.addedIDs.append(id)
            }
            if let queueID, let queueStore {
                try await queueStore.assignItems(submission.addedIDs, to: queueID)
            }
            if let resolvedCategoryID, let categoryStore {
                try await categoryStore.assignItems(submission.addedIDs, to: resolvedCategoryID)
            }
            submission.tasksAdded = true
            await self.downloadList.reload()
            if submission.rememberFolder {
                try await self.saveDefaultDownloadFolder(folder)
            }
            return true
        } catch {
            if submission.addedIDs.isEmpty {
                submission.resolvedFolder = nil
                submission.resolvedCategoryID = nil
            }
            await self.downloadList.reload()
            let prefix = submission.tasksAdded
                ? "任务已添加，默认目录未保存。"
                : (submission.addedIDs.isEmpty ? "" : "已添加 \(submission.addedIDs.count) 个任务，重试将继续处理剩余任务。")
            submission.errorMessage = prefix + error.localizedDescription
            return false
        }
    }

    func saveDefaultDownloadFolder(_ folder: URL) async throws {
        guard let settingsStore else {
            throw settingsStoreInitializationError
                ?? SettingsStoreError.writeFailed(settingsURL, "设置存储尚未初始化")
        }
        let saved = try await settingsStore.saveDefaultDownloadFolder(folder)
        settings.defaultDownloadFolder = saved.defaultDownloadFolder
        let normalized = URL(fileURLWithPath: saved.defaultDownloadFolder, isDirectory: true)
        await service?.updateConfiguration(defaultFolder: normalized)
        await categoryStore?.updateDefaultFolder(normalized)
    }

    func saveShowDownloadLocation(_ visible: Bool) async throws {
        guard let settingsStore else {
            throw settingsStoreInitializationError
                ?? SettingsStoreError.writeFailed(settingsURL, "设置存储尚未初始化")
        }
        let saved = try await settingsStore.saveShowDownloadLocation(visible)
        settings.showDownloadLocation = saved.showDownloadLocation
    }

    func saveSettings(_ updated: AppSettingsModel) async throws {
        guard let settingsStore else {
            throw settingsStoreInitializationError
                ?? SettingsStoreError.writeFailed(settingsURL, "设置存储尚未初始化")
        }

        let saved = try await settingsStore.save(updated)
        settings = saved

        // UserDefaults preferences remain durable even when Core Data could
        // not initialize. The next healthy launch applies them to the core.
        guard let service else { refreshSpeedLimiter(); return }

        await service.updateConfiguration(
            schedulerConfiguration: schedulerConfiguration(for: saved),
            retryPolicy: DownloadRetryPolicy(
                maxAttempts: max(1, saved.maxDownloadRetryCount),
                delay: .seconds(1)
            ),
            defaultFolder: URL(fileURLWithPath: saved.defaultDownloadFolder, isDirectory: true),
            networkConfiguration: networkConfiguration(for: saved)
        )
        refreshSpeedLimiter()
        do {
            try applyAutoStartOnBoot(saved.autoStartOnBoot)
            if saved.trackDeletedFilesOnDisk {
                await reconcileMissingFiles()
                startMissingFileMonitor()
            } else {
                missingFileTask?.cancel()
                missingFileTask = nil
            }
            stopIntegration()
            try await startIntegration(service: service, settings: saved)
        } catch {
            refreshAutoStartStatus()
            throw error
        }
    }

    func refreshAutoStartStatus() {
        autoStartStatus = SMAppService.mainApp.status
    }

    var autoStartStatusTitle: String {
        switch autoStartStatus {
        case .enabled:
            return "已启用"
        case .notRegistered:
            return "未注册"
        case .requiresApproval:
            return "需要系统批准"
        case .notFound:
            return "当前应用不支持"
        @unknown default:
            return "未知状态"
        }
    }

    func reloadQueues() async {
        guard let queueStore else {
            queues = []
            queueModels = []
            return
        }
        do {
            let models = try await queueStore.load()
            queueModels = models
            queues = models.map { IntegrationQueue(id: $0.id, name: $0.name) }
            if let service {
                await service.updateQueuePolicies(
                    Dictionary(uniqueKeysWithValues: models.map { model in
                        (
                            model.id,
                            DownloadQueuePolicy(
                                maxConcurrent: model.maxConcurrent,
                                stopQueueOnEmpty: model.stopQueueOnEmpty,
                                completionAction: model.completionAction
                            )
                        )
                    })
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func reloadPerHostSettings() async {
        guard let perHostSettingsStore else {
            perHostSettings = []
            return
        }
        do {
            perHostSettings = try await perHostSettingsStore.load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func reloadCategories() async {
        guard let categoryStore else {
            categories = []
            return
        }
        do {
            categories = try await categoryStore.load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Download records can be removed through the main list, a browser
    /// request, or a future core workflow. Keep secondary metadata indexes in
    /// sync from one event path instead of relying on each delete button.
    private func removeMetadataReferences(for ids: Set<DownloadID>) {
        guard !ids.isEmpty else { return }
        let queueStore = self.queueStore
        let categoryStore = self.categoryStore
        Task { @MainActor [weak self] in
            do {
                try await queueStore?.assignItems(Array(ids), to: nil)
                try await categoryStore?.assignItems(Array(ids), to: nil)
                await self?.reloadQueues()
                await self?.reloadCategories()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    private func pruneMetadataReferences() async {
        let validIDs = Set(downloadList.downloads.map(\.id))
        do {
            if let queueStore {
                let stale = try await queueStore.load()
                    .flatMap { $0.queueItems.filter { !validIDs.contains($0) } }
                if !stale.isEmpty {
                    try await queueStore.assignItems(stale, to: nil)
                }
            }
            if let categoryStore {
                let stale = try await categoryStore.load()
                    .flatMap { $0.items.filter { !validIDs.contains($0) } }
                if !stale.isEmpty {
                    try await categoryStore.assignItems(stale, to: nil)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func savePerHostSettings(_ items: [PerHostSettingsItem]) async -> Bool {
        guard let perHostSettingsStore else {
            errorMessage = "主机设置存储尚未准备好"
            return false
        }
        do {
            let saved = try await perHostSettingsStore.save(items)
            perHostSettings = saved
            await service?.updatePerHostSettings(saved)
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func createQueue(name: String) {
        guard let queueStore else {
            errorMessage = "队列存储尚未准备好"
            return
        }
        Task { @MainActor [weak self] in
            do {
                _ = try await queueStore.create(name: name)
                await self?.reloadQueues()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func saveQueue(_ model: DownloadQueueModel) {
        guard let queueStore else {
            errorMessage = "队列存储尚未准备好"
            return
        }
        Task { @MainActor [weak self] in
            do {
                _ = try await queueStore.save(model)
                await self?.reloadQueues()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func deleteQueue(id: DownloadID) {
        guard let queueStore else {
            errorMessage = "队列存储尚未准备好"
            return
        }
        let service = self.service
        Task { @MainActor [weak self] in
            do {
                if let model = try? await queueStore.model(id: id), let service {
                    try await service.assignQueue(ids: model.queueItems, queueID: nil)
                }
                try await queueStore.remove(id: id)
                await self?.reloadQueues()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func addSelectedToQueue(_ queueID: DownloadID, ids: Set<DownloadID>) {
        guard let queueStore, let service, !ids.isEmpty else { return }
        Task { @MainActor [weak self] in
            do {
                try await service.assignQueue(ids: Array(ids), queueID: queueID)
                try await queueStore.assignItems(Array(ids), to: queueID)
                await self?.reloadQueues()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func removeSelectedFromQueue(_ queueID: DownloadID, ids: Set<DownloadID>) {
        guard let queueStore, let service, !ids.isEmpty else { return }
        Task { @MainActor [weak self] in
            do {
                try await service.assignQueue(ids: Array(ids), queueID: nil)
                try await queueStore.assignItems(Array(ids), to: nil)
                await self?.reloadQueues()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func createCategory(
        name: String,
        icon: String = "folder",
        path: String = "",
        usePath: Bool = true,
        acceptedFileTypes: [String] = [],
        acceptedURLPatterns: [String] = []
    ) {
        guard let categoryStore else {
            errorMessage = "分类存储尚未准备好"
            return
        }
        Task { @MainActor [weak self] in
            do {
                _ = try await categoryStore.create(
                    name: name,
                    icon: icon,
                    path: path,
                    usePath: usePath,
                    acceptedFileTypes: acceptedFileTypes,
                    acceptedURLPatterns: acceptedURLPatterns
                )
                await self?.reloadCategories()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func saveCategory(_ category: DownloadCategory) {
        guard let categoryStore else {
            errorMessage = "分类存储尚未准备好"
            return
        }
        Task { @MainActor [weak self] in
            do {
                _ = try await categoryStore.save(category)
                await self?.reloadCategories()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func deleteCategory(id: DownloadID) {
        guard let categoryStore else {
            errorMessage = "分类存储尚未准备好"
            return
        }
        let service = self.service
        Task { @MainActor [weak self] in
            do {
                let model = try await categoryStore.model(id: id)
                if let service {
                    try await service.assignCategory(ids: model.items, categoryID: nil)
                }
                try await categoryStore.remove(id: id)
                await self?.reloadCategories()
                await self?.downloadList.reload()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func assignSelectedToCategory(_ categoryID: DownloadID?, ids: Set<DownloadID>) {
        guard let categoryStore, let service, !ids.isEmpty else { return }
        let values = Array(ids)
        Task { @MainActor [weak self] in
            do {
                try await service.assignCategory(ids: values, categoryID: categoryID)
                try await categoryStore.assignItems(values, to: categoryID)
                await self?.reloadCategories()
                await self?.downloadList.reload()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func startQueue(_ queueID: DownloadID) {
        downloadList.startQueue(
            queueID,
            orderedIDs: queueModels.first(where: { $0.id == queueID })?.queueItems
        )
    }

    func stopQueue(_ queueID: DownloadID) {
        downloadList.stopQueue(queueID)
    }

    private func startQueueScheduleMonitor() {
        guard queueScheduleTask == nil else { return }
        queueScheduleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.applyQueueSchedules()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func startQueueEventMonitor() {
        guard queueEventTask == nil, let service else { return }
        queueEventTask = Task { @MainActor [weak self] in
            let events = await service.queueEvents()
            for await event in events {
                guard !Task.isCancelled else { break }
                self?.handleQueueEvent(event)
            }
        }
    }

    /// Keeps completion/failure notifications alive even when the main window
    /// has been closed. Completion-panel presentation is handled by the
    /// download-list lifecycle callback; notification delivery remains owned
    /// by the application lifecycle.
    private func startDownloadEventMonitor() {
        guard downloadEventTask == nil, let service else { return }
        downloadEventTask = Task { @MainActor [weak self] in
            let events = await service.events()
            for await event in events {
                guard !Task.isCancelled, let self else { break }
                self.handleDownloadEvent(event)
            }
        }
    }

    private func handleDownloadEvent(_ event: DownloadEvent) {
        var lifecycleChanged = false
        switch event {
        case .created(let record):
            lifecycleChanged = true
            notificationStatuses[record.id] = record.status
        case .updated(let record):
            let previous = notificationStatuses[record.id]
            lifecycleChanged = previous != record.status
            if record.status == .completed, previous != .completed {
                NotificationController.shared.notifyCompletion(
                    record: record,
                    soundEnabled: settings.notificationSound,
                    soundPath: settings.successNotificationSound.isEmpty
                        ? settings.generalNotificationSound
                        : settings.successNotificationSound
                )
            } else if record.status == .failed, previous != .failed {
                NotificationController.shared.notifyFailure(
                    record: record,
                    soundEnabled: settings.notificationSound,
                    soundPath: settings.errorNotificationSound.isEmpty
                        ? settings.generalNotificationSound
                        : settings.errorNotificationSound
                )
            }
            notificationStatuses[record.id] = record.status
        case .removed(let id):
            lifecycleChanged = true
            notificationStatuses[id] = nil
        case .activeConnectionCountChanged:
            break
        }
        if lifecycleChanged { refreshSpeedLimiter() }
    }

    var speedLimiterStatus: String {
        guard settings.speedLimiterEnabled else { return "全局限速已关闭" }
        if speedLimitMonitoringWarning != nil { return "检测不可用，使用固定限速" }
        if settings.limitWhileUsingOtherApps {
            let active = notificationStatuses.values.contains { $0 == .preparing || $0 == .downloading || $0 == .retrying }
            return active && appliedGlobalSpeedLimit > 0 ? "自动限速中" : "自动限速待命"
        }
        return "固定限速"
    }

    func toggleSpeedLimiter() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard let settingsStore else {
                    throw settingsStoreInitializationError ?? SettingsStoreError.invalid("设置存储尚未初始化")
                }
                let saved = try await settingsStore.toggleSpeedLimiter()
                settings.speedLimiterEnabled = saved.speedLimiterEnabled
                refreshSpeedLimiter()
            } catch { noticeMessage = error.localizedDescription }
        }
    }

    private func refreshSpeedLimiter() {
        guard !isShuttingDown else { return }
        let hasActiveDownloads = notificationStatuses.values.contains {
            $0 == .preparing || $0 == .downloading || $0 == .retrying
        }
        activityMonitor.setMonitoring(
            settings.speedLimiterEnabled && settings.limitWhileUsingOtherApps && hasActiveDownloads
        )
        let sample = activityMonitor.sample
        speedLimitMonitoringWarning = settings.speedLimiterEnabled && settings.limitWhileUsingOtherApps
            && hasActiveDownloads && sample.isUserInteracting == nil
            ? "无法检测系统空闲状态，已使用固定全局上限。" : nil
        desiredGlobalSpeedLimit = settings.effectiveGlobalSpeedLimit(
            isAppActive: sample.isAppActive, isUserInteracting: sample.isUserInteracting
        )
        guard speedLimitUpdateTask == nil, let service else { return }
        // A single drain loop serializes updates. Activity changes during an
        // actor hop are applied next, so an older cap cannot overwrite a new one.
        speedLimitUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { speedLimitUpdateTask = nil }
            while !Task.isCancelled {
                let limit = desiredGlobalSpeedLimit
                await service.updateGlobalSpeedLimit(bytesPerSecond: limit)
                appliedGlobalSpeedLimit = limit
                if desiredGlobalSpeedLimit == limit { break }
            }
        }
    }

    private func handleQueueEvent(_ event: DownloadQueueEvent) {
        guard case let .becameEmpty(queueID, completionAction) = event else { return }
        guard completionAction != .none else { return }
        let name = queueModels.first(where: { $0.id == queueID })?.name ?? "队列"
        let action: String
        switch completionAction {
        case .none: return
        case .shutdown: action = "关机"
        case .sleep: action = "睡眠"
        case .hibernate: action = "休眠"
        case .lock: action = "锁定屏幕"
        }
        // Power commands are intentionally not issued from the core. A
        // visible notice makes the configured action observable until the
        // macOS confirmation controller is available.
        noticeMessage = "\(name) 已完成，配置的完成动作是“\(action)”。请在 macOS 中确认后执行。"
    }

    private func applyQueueSchedules() async {
        let now = Date()
        let ids = Set(queueModels.map(\.id))
        scheduledQueueStates = scheduledQueueStates.filter { ids.contains($0.key) }
        for model in queueModels {
            guard model.scheduledTimes.isEnabled else {
                scheduledQueueStates[model.id] = nil
                continue
            }
            let active = model.scheduledTimes.isActive(at: now)
            let wasActive = scheduledQueueStates[model.id] ?? false
            if active && !wasActive {
                downloadList.startQueue(model.id, orderedIDs: model.queueItems)
            } else if !active && wasActive {
                downloadList.stopQueue(model.id)
            }
            scheduledQueueStates[model.id] = active
        }
    }

    private func startIntegration(service: DownloadService, settings: AppSettingsModel) async throws {
        let queueStore = self.queueStore
        let categoryStore = self.categoryStore
        let needsRecovery = browserIntegrationHandler == nil
        let coreHandler = browserIntegrationHandler ?? CoreDownloadIntegrationHandler(
            service: service,
            queuesProvider: {
                guard let queueStore else { return [] }
                return try await queueStore.load().map {
                    IntegrationQueue(id: $0.id, name: $0.name)
                }
            },
            queueItemAdder: { [queueStore] queueID, downloadID in
                guard let queueStore else { return }
                try await queueStore.assignItems([downloadID], to: queueID)
            },
            categoryItemAdder: { [categoryStore] categoryID, downloadID in
                guard let categoryStore else { return }
                try await categoryStore.assignItems([downloadID], to: categoryID)
            },
            interactiveAddHandler: { [weak self] request in
                guard let self else {
                    throw DownloadIntegrationError.confirmationUnavailable
                }
                try await self.requestBrowserDownloadConfirmation(request)
            },
            browserErrorHandler: { [weak self] message in
                await self?.reportBrowserDownloadError(message)
            }
        )
        if needsRecovery {
            do { try await coreHandler.restoreBrowserDownloads() }
            catch { reportBrowserDownloadError("未能恢复待处理的浏览器下载。") }
        }
        let generation = UUID()
        integrationGeneration = generation
        var server: LoopbackHTTPServer?
        if let configurationError = settings.httpIntegrationConfigurationError {
            errorMessage = configurationError
        } else if settings.apiEnabled {
            do {
                let router = IntegrationRouter(
                    handler: coreHandler,
                    apiKey: settings.apiAuthKey,
                    allowAnonymous: !settings.apiAuthEnabled && settings.apiAnonymousAccessConfirmed,
                    requireAuthentication: settings.apiAuthEnabled
                )
                let loopback = try LoopbackHTTPServer(port: UInt16(settings.apiPort), router: router) { [weak self] message in
                    Task { @MainActor [weak self] in
                        guard let self, self.integrationGeneration == generation else { return }
                        self.integrationServer = nil
                        self.errorMessage = message
                    }
                }
                loopback.start()
                server = loopback
            } catch {
                errorMessage = "HTTP 连接无法启动：\(error.localizedDescription)"
            }
        }

        browserIntegrationHandler = coreHandler
        integrationServer = server
        installNativeMessagingManifestIfAvailable()
    }

    private func requestBrowserDownloadConfirmation(_ request: AddDownloadsRequest) throws {
        guard let onBrowserDownloadRequest else {
            throw DownloadIntegrationError.confirmationUnavailable
        }
        onBrowserDownloadRequest(request)
    }

    private func reportBrowserDownloadError(_ message: String) {
        errorMessage = message
    }

    private func stopIntegration() {
        integrationGeneration = UUID()
        integrationServer?.stop()
        integrationServer = nil
    }

    private func installNativeMessagingManifestIfAvailable() {
        guard Bundle.main.bundleIdentifier == AppPaths.bundleIdentifier else { return }
        let environment = ProcessInfo.processInfo.environment["CDM_NATIVE_HOST_PATH"]
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/CoolDownloadManagerNativeMessagingHost")
        let hostURL = environment.map(URL.init(fileURLWithPath:)) ?? bundled
        guard FileManager.default.isExecutableFile(atPath: hostURL.path) else { return }
        do {
            _ = try NativeMessagingManifestInstaller.install(hostExecutableURL: hostURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func networkConfiguration(for settings: AppSettingsModel) -> HTTPNetworkConfiguration {
        HTTPNetworkConfiguration(
            proxyMode: HTTPProxyMode(rawValue: settings.proxyMode) ?? .system,
            proxyHost: settings.proxyHost,
            proxyPort: settings.proxyPort,
            proxyUsername: settings.proxyUsername,
            proxyPassword: settings.proxyPassword,
            proxyPACURL: settings.proxyPACURL,
            ignoreSSLCertificates: settings.ignoreSSLCertificates
        )
    }

    private func schedulerConfiguration(for settings: AppSettingsModel) -> DownloadSchedulerConfiguration {
        DownloadSchedulerConfiguration(
            maxConcurrentDownloads: settings.maxConcurrentDownloads,
            maxConnectionsPerDownload: settings.threadCount,
            dynamicPartCreation: settings.dynamicPartCreation,
            minimumPartSize: settings.minimumPartSize,
            appendExtensionToIncompleteDownloads: settings.appendExtensionToIncompleteDownloads,
            useSparseFileAllocation: settings.useSparseFileAllocation,
            deletePartialFileOnDownloadCancellation: settings.deletePartialFileOnDownloadCancellation,
            speedLimit: settings.effectiveGlobalSpeedLimit(
                isAppActive: activityMonitor.sample.isAppActive,
                isUserInteracting: activityMonitor.sample.isUserInteracting
            ),
            userAgent: settings.userAgent,
            useServerLastModifiedTime: settings.useServerLastModifiedTime
        )
    }

    private func applyAutoStartOnBoot(_ enabled: Bool) throws {
        guard Bundle.main.bundleIdentifier == AppPaths.bundleIdentifier else { return }
        if enabled {
            guard SMAppService.mainApp.status != .enabled else { return }
            try SMAppService.mainApp.register()
        } else {
            switch SMAppService.mainApp.status {
            case .enabled, .requiresApproval:
                try SMAppService.mainApp.unregister()
            case .notRegistered, .notFound:
                break
            @unknown default:
                break
            }
        }
        refreshAutoStartStatus()
    }

    private func reconcileMissingFiles() async {
        do {
            _ = try await service?.removeCompletedDownloadsMissingFiles()
            await downloadList.reload()
        } catch {
            errorMessage = "无法同步已删除文件：\(error.localizedDescription)"
        }
    }

    private func startMissingFileMonitor() {
        missingFileTask?.cancel()
        missingFileTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, self.settings.trackDeletedFilesOnDisk else { break }
                await self.reconcileMissingFiles()
            }
        }
    }
}
