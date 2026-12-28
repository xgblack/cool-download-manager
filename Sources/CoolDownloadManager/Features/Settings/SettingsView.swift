import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CoolDownloadCore

struct SettingsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject private var updates: AppUpdateController
    @ObservedObject private var viewState: SettingsViewState
    @ObservedObject private var hosts: PerHostSettingsViewState
    @Environment(\.colorScheme) private var windowColorScheme

    init(store: AppStore, coordinator: AppCoordinator, state: SettingsViewState) {
        self.store = store
        self.coordinator = coordinator
        self.updates = coordinator.updates
        self.viewState = state
        self.hosts = state.perHostState
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewState.isShowingPerHost {
                NativePageHeader(title: "每主机设置", systemImage: "server.rack", tint: .teal)
                Divider()
                PerHostSettingsView(store: store, state: hosts, isSaving: $viewState.isSaving)
            } else {
                NativePageHeader(title: "设置", systemImage: "gearshape", tint: .secondary) {
                    Picker("设置分区", selection: $viewState.section) {
                        ForEach(SettingsSection.allCases, id: \.self) { section in
                            Text(section.title).tag(section)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.large)
                    .fixedSize()
                }
                Divider()
                settingsPage
                    .floatingPageActions {
                        Button("恢复默认", systemImage: "arrow.counterclockwise", action: viewState.resetToDefaults)
                        Spacer()
                        Button(action: save) {
                            Text(viewState.isSaving ? "保存中…" : "保存")
                                .frame(minWidth: 58)
                        }
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DownloadVisualStyle.contentBackground)
        .disabled(viewState.isSaving)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                NativeBackButton(backTitle, action: coordinator.backFromSettings)
                    .disabled(viewState.isSaving)
            }
        }
        .windowDismissBehavior(viewState.isSaving ? .disabled : .automatic)
        .dismissalConfirmationDialog("放弃未保存的设置？", shouldPresent: viewState.isDirty) {
            Button("放弃更改", role: .destructive) {
                coordinator.discardSettings(for: .navigate([], filter: nil))
            }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("关闭窗口后，尚未保存的更改将丢失。")
        }
        .confirmationDialog(
            discardTitle,
            isPresented: Binding(
                get: { coordinator.pendingSettingsExit != nil },
                set: { if !$0 { coordinator.pendingSettingsExit = nil } }
            ),
            titleVisibility: .visible,
            presenting: coordinator.pendingSettingsExit
        ) { exit in
            Button("放弃更改", role: .destructive) { coordinator.discardSettings(for: exit) }
            Button("继续编辑", role: .cancel) {}
        }
        .fileImporter(
            isPresented: $viewState.isFolderPickerPresented,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                viewState.model.defaultDownloadFolder = url.path
            }
        }
        .alert("设置保存失败", isPresented: Binding(
            get: { viewState.errorMessage != nil },
            set: { if !$0 { viewState.errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(viewState.errorMessage ?? "")
        }
        .onChange(of: updates.settings) { _, updated in
            viewState.mergeUpdateSettings(updated)
        }
        .onChange(of: store.settings) { _, updated in
            guard !viewState.isSaving else { return }
            viewState.mergeDefaultFolder(updated.defaultDownloadFolder)
            viewState.mergeSpeedLimiterSettings(updated)
            viewState.mergeListSettings(updated)
            guard !viewState.isDirty else { return }
            viewState.markModelSaved(updated)
        }
        .onChange(of: store.perHostSettings) { _, updated in
            guard !hosts.isDirty else { return }
            viewState.markPerHostSaved(updated)
        }
        .onAppear {
            store.refreshAutoStartStatus()
            if !viewState.isDirty {
                viewState.markAllSaved(
                    model: store.settings,
                    perHostItems: store.perHostSettings,
                    updateSettings: updates.settings
                )
            }
        }
        .environment(\.colorScheme, previewColorScheme)
    }

    // A theme draft belongs to the editor until the user saves it.
    private var previewColorScheme: ColorScheme {
        let theme = AppTheme(viewState.model.theme)
        guard theme != AppTheme(store.settings.theme) else { return windowColorScheme }
        return theme.preferredColorScheme
            ?? (NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light)
    }

    private var backTitle: String {
        if viewState.isShowingPerHost { return "返回网络设置" }
        switch coordinator.mainPath.dropLast().last {
        case .downloadDetail: return "返回下载详情"
        case .queues: return "返回队列"
        case .categories: return "返回分类"
        default: return "返回下载列表"
        }
    }

    private var discardTitle: String {
        switch coordinator.pendingSettingsExit {
        case .returnToNetwork: "放弃未保存的主机设置？"
        case .quit: "放弃未保存的设置并退出？"
        default: "放弃未保存的设置？"
        }
    }

    @ViewBuilder
    private var settingsPage: some View {
        switch viewState.section {
        case .general:
            GeneralSettingsPage(store: store, state: viewState, updatesAvailable: updates.isConfigured)
        case .downloads:
            DownloadSettingsPage(state: viewState, onChooseFolder: {
                viewState.isFolderPickerPresented = true
            }, limiterStatus: store.speedLimiterStatus, monitoringWarning: store.speedLimitMonitoringWarning)
        case .network:
            NetworkSettingsPage(state: viewState, onOpenPerHostSettings: coordinator.presentPerHostSettings)
        case .notifications:
            NotificationSettingsPage(state: viewState)
        case .advanced:
            AdvancedSettingsPage(state: viewState)
        }
    }

    private func save() {
        viewState.mergeDefaultFolder(store.settings.defaultDownloadFolder)
        viewState.mergeSpeedLimiterSettings(store.settings)
        viewState.mergeListSettings(store.settings)
        guard viewState.quantityInputErrors.isEmpty else {
            viewState.errorMessage = "请先修正限速或最小工作块的输入。"
            return
        }
        viewState.isSaving = true
        viewState.errorMessage = nil
        let updateSettings = viewState.updateSettings
        Task { @MainActor in
            do {
                try await store.saveSettings(viewState.model)
                updates.applySettings(updateSettings)
                viewState.markModelSaved(store.settings)
                viewState.markUpdateSettingsSaved(updates.settings)
            } catch {
                viewState.errorMessage = error.localizedDescription
            }
            viewState.isSaving = false
        }
    }
}

enum SettingsSection: String, CaseIterable, Hashable {
    case general
    case downloads
    case network
    case notifications
    case advanced

    var title: String {
        switch self {
        case .general: return "通用"
        case .downloads: return "下载"
        case .network: return "网络"
        case .notifications: return "通知"
        case .advanced: return "高级"
        }
    }
}

@MainActor
final class SettingsViewState: ObservableObject {
    @Published var model: AppSettingsModel
    @Published var updateSettings: AppUpdateSettings
    @Published var section: SettingsSection = .general
    @Published var isShowingPerHost = false
    @Published var isFolderPickerPresented = false
    @Published var isSaving = false
    @Published var errorMessage: String?
    @Published var quantityInputErrors: Set<String> = []
    @Published var quantityInputRevision = 0
    let perHostState: PerHostSettingsViewState
    private var savedModel: AppSettingsModel
    private var savedUpdateSettings: AppUpdateSettings

    init(model: AppSettingsModel, perHostItems: [PerHostSettingsItem], updateSettings: AppUpdateSettings = .defaults) {
        self.model = model
        self.savedModel = model
        self.updateSettings = updateSettings
        self.savedUpdateSettings = updateSettings
        self.perHostState = PerHostSettingsViewState(items: perHostItems)
    }

    var isDirty: Bool {
        model != savedModel || updateSettings != savedUpdateSettings || perHostState.isDirty || !quantityInputErrors.isEmpty
    }

    func resetToDefaults() {
        model = AppSettingsModel.defaults()
        updateSettings = .defaults
        quantityInputErrors.removeAll()
        quantityInputRevision += 1
    }

    func mergeUpdateSettings(_ updated: AppUpdateSettings) {
        func merge<Value: Equatable>(_ key: WritableKeyPath<AppUpdateSettings, Value>) {
            if updateSettings[keyPath: key] == savedUpdateSettings[keyPath: key] {
                updateSettings[keyPath: key] = updated[keyPath: key]
            }
            savedUpdateSettings[keyPath: key] = updated[keyPath: key]
        }
        merge(\.automaticallyChecksForUpdates)
        merge(\.checkInterval)
        merge(\.automaticallyDownloadsUpdates)
    }

    func markUpdateSettingsSaved(_ settings: AppUpdateSettings) {
        updateSettings = settings
        savedUpdateSettings = settings
    }

    func binding<Value>(_ keyPath: WritableKeyPath<AppSettingsModel, Value>) -> Binding<Value> {
        Binding(
            get: { self.model[keyPath: keyPath] },
            set: { self.model[keyPath: keyPath] = $0 }
        )
    }

    func optionalDoubleBinding(
        _ keyPath: WritableKeyPath<AppSettingsModel, Double?>,
        defaultValue: Double
    ) -> Binding<Double> {
        Binding(
            get: { self.model[keyPath: keyPath] ?? defaultValue },
            set: { self.model[keyPath: keyPath] = min(max($0, 0.75), 2) }
        )
    }

    func intBinding(
        _ keyPath: WritableKeyPath<AppSettingsModel, Int>,
        range: ClosedRange<Int>
    ) -> Binding<Int> {
        Binding(
            get: { self.model[keyPath: keyPath] },
            set: { self.model[keyPath: keyPath] = min(max($0, range.lowerBound), range.upperBound) }
        )
    }

    func int64Binding(
        _ keyPath: WritableKeyPath<AppSettingsModel, Int64>,
        range: ClosedRange<Int64>
    ) -> Binding<Int64> {
        Binding(
            get: { self.model[keyPath: keyPath] },
            set: { self.model[keyPath: keyPath] = min(max($0, range.lowerBound), range.upperBound) }
        )
    }

    func regenerateAPIKey() {
        model.apiAuthKey = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func mergeDefaultFolder(_ folder: String) {
        if model.defaultDownloadFolder == savedModel.defaultDownloadFolder {
            model.defaultDownloadFolder = folder
        }
        savedModel.defaultDownloadFolder = folder
    }

    func mergeListSettings(_ updated: AppSettingsModel) {
        if model.showDownloadLocation == savedModel.showDownloadLocation {
            model.showDownloadLocation = updated.showDownloadLocation
        }
        savedModel.showDownloadLocation = updated.showDownloadLocation
    }

    func mergeSpeedLimiterSettings(_ updated: AppSettingsModel) {
        func merge<Value: Equatable>(_ key: WritableKeyPath<AppSettingsModel, Value>) {
            if model[keyPath: key] == savedModel[keyPath: key] { model[keyPath: key] = updated[keyPath: key] }
            savedModel[keyPath: key] = updated[keyPath: key]
        }
        merge(\.speedLimiterEnabled)
        merge(\.speedLimit)
        merge(\.limitWhileUsingOtherApps)
    }

    func markModelSaved(_ model: AppSettingsModel) {
        self.model = model
        savedModel = model
        quantityInputErrors.removeAll()
    }

    func markPerHostSaved(_ items: [PerHostSettingsItem]) {
        perHostState.replaceItems(items)
    }

    func markAllSaved(model: AppSettingsModel, perHostItems: [PerHostSettingsItem], updateSettings: AppUpdateSettings) {
        markModelSaved(model)
        markPerHostSaved(perHostItems)
        markUpdateSettingsSaved(updateSettings)
    }
}
