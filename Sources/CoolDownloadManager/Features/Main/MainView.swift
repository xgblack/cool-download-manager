import SwiftUI
import CoolDownloadCore

struct MainView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var downloadList: DownloadListStore
    @ObservedObject var coordinator: AppCoordinator

    @StateObject private var submission = DownloadSubmissionState()
    @State private var tableHorizontalOffset: CGFloat = 0
    @ObservedObject var viewState: MainViewState

    init(store: AppStore, coordinator: AppCoordinator, viewState: MainViewState) {
        self.store = store
        self._downloadList = ObservedObject(wrappedValue: store.downloadList)
        self.coordinator = coordinator
        self.viewState = viewState
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $viewState.columnVisibility) {
            SidebarView(store: store, downloadList: downloadList, coordinator: coordinator)
                .navigationSplitViewColumnWidth(
                    min: 220,
                    ideal: viewState.sidebarWidth,
                    max: 280
                )
        } detail: {
            NavigationStack(path: Binding(
                get: { coordinator.mainPath },
                set: { coordinator.navigate(to: $0) }
            )) {
                rootContent
                    .navigationTitle(listTitle)
                    .toolbar { workspaceToolbar }
                    .searchable(
                        text: $downloadList.searchText,
                        placement: .toolbar,
                        prompt: "搜索名称或地址"
                    )
                    .navigationDestination(for: MainDestination.self) { destination in
                        destinationView(destination)
                    }
            }
            .frame(minWidth: 760, minHeight: 520)
            .background(DownloadVisualStyle.contentBackground)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar(removing: showsToolbarTitle ? nil : .title)
        .sheet(item: $coordinator.mainSheet) { sheet in
            sheetView(sheet)
        }
        .alert("操作失败", isPresented: Binding(
            get: { store.errorMessage != nil || store.downloadList.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil; store.downloadList.errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(store.errorMessage ?? store.downloadList.errorMessage ?? "未知错误")
        }
        .alert("提示", isPresented: Binding(
            get: { coordinator.noticeMessage != nil },
            set: { if !$0 { coordinator.noticeMessage = nil } }
        )) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(coordinator.noticeMessage ?? "")
        }
        .alert("提示", isPresented: Binding(
            get: { store.noticeMessage != nil },
            set: { if !$0 { store.noticeMessage = nil } }
        )) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(store.noticeMessage ?? "")
        }
        .confirmationDialog(
            "删除选中的下载？",
            isPresented: $viewState.isShowingRemoveConfirmation,
            titleVisibility: .visible
        ) {
            Button("仅删除记录", role: .destructive) {
                store.downloadList.removeSelected()
            }
            Button("删除记录和临时文件", role: .destructive) {
                store.downloadList.removeSelected(removeFiles: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已选中 \(store.downloadList.selectedIDs.count) 个任务")
        }
        .onAppear {
            if viewState.folderURL.path == FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads", isDirectory: true).path {
                viewState.folderURL = URL(fileURLWithPath: store.settings.defaultDownloadFolder, isDirectory: true)
            }
        }
        .onChange(of: store.settings.mergeTopBarWithTitleBar) {
            coordinator.applyWindowSettings()
        }
        .onChange(of: store.settings.theme) { _, theme in
            coordinator.applyThemeToMainWindow(theme)
        }
        .onChange(of: store.downloadList.downloads) { _, downloads in
            guard case .downloadDetail(let id) = coordinator.mainPath.last,
                  !downloads.contains(where: { $0.id == id }) else { return }
            coordinator.closeDetail()
            coordinator.showNotice("下载记录已删除。")
        }
        .onChange(of: store.downloadList.failedID) { _, id in
            guard id != nil else { return }
            store.downloadList.acknowledgeFailure()
        }
        .fileImporter(
            isPresented: $viewState.isShowingFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                viewState.folderURL = url
                submission.folderWasChosen = true
            }
        }
        .appTheme(store.settings.theme)
        .environment(\.dynamicTypeSize, dynamicTypeSize)
    }

    private var showsToolbarTitle: Bool {
        coordinator.mainPath.isEmpty && viewState.columnVisibility == .detailOnly
    }

    private var listTitle: String {
        switch downloadList.filter {
        case .queue(let id):
            return store.queues.first { $0.id == id }?.name ?? "队列"
        case .category(let id):
            return store.categories.first { $0.id == id }?.name ?? "分类"
        default:
            return downloadList.filter.title
        }
    }

    private var rootContent: some View {
        Group {
            if !store.isReady {
                startupState
            } else {
                downloadTable
            }
        }
    }

    @ViewBuilder
    private var startupState: some View {
        if let error = store.errorMessage {
            NativeEmptyState(
                systemImage: "exclamationmark.triangle",
                title: "无法加载下载列表",
                message: error
            )
        } else {
            NativeEmptyState(
                systemImage: "arrow.triangle.2.circlepath",
                title: "正在加载下载列表",
                message: "正在准备下载服务。"
            ) {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private func destinationView(_ destination: MainDestination) -> some View {
        switch destination {
        case .downloadDetail(let id):
            Group {
                if let record = store.downloadList.record(id: id) {
                    DownloadDetailSheet(record: record, store: store.downloadList, coordinator: coordinator)
                } else {
                    ContentUnavailableFallback(title: "任务不存在", message: "该下载记录已被删除或无法读取。")
                }
            }
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    NativeBackButton("返回下载列表", action: coordinator.closeDetail)
                }
            }
        case .queues:
            QueueView(store: store)
        case .categories:
            CategoryView(store: store)
        case .settings:
            if let state = coordinator.settingsState {
                SettingsView(store: store, coordinator: coordinator, state: state)
            }
        }
    }

    @ViewBuilder
    private func sheetView(_ sheet: MainSheet) -> some View {
        switch sheet {
        case .addDownload:
            NavigationStack {
                AddDownloadSheet(
                    urlText: $viewState.urlText,
                    nameText: $viewState.nameText,
                    folderURL: $viewState.folderURL,
                    queueID: $viewState.queueID,
                    categoryID: $viewState.categoryID,
                    startImmediately: $viewState.startImmediately,
                    submission: submission,
                    defaultFolder: URL(fileURLWithPath: store.settings.defaultDownloadFolder),
                    title: "新建下载",
                    queues: store.queues,
                    categories: store.categories,
                    service: store.service,
                    blockAddWhenLoading: store.settings.blockAddWhenLoading,
                    onChooseFolder: { viewState.isShowingFolderPicker = true },
                    onCancel: {
                        resetAddForm()
                        coordinator.closeMainSheet()
                    },
                    onAdd: { queueID, categoryID, startImmediately in
                        Task { @MainActor in
                            guard case .addDownload = coordinator.mainSheet else { return }
                            let succeeded = await store.addDownload(
                                link: viewState.urlText,
                                name: viewState.nameText,
                                folder: viewState.folderURL,
                                queueID: queueID,
                                categoryID: categoryID,
                                startImmediately: startImmediately,
                                submission: submission
                            )
                            if succeeded {
                                resetAddForm()
                                coordinator.closeMainSheet()
                            }
                        }
                    }
                )
                .onAppear {
                    viewState.folderURL = URL(fileURLWithPath: store.settings.defaultDownloadFolder, isDirectory: true)
                    if !coordinator.pendingURLText.isEmpty {
                        viewState.urlText = coordinator.pendingURLText
                        coordinator.pendingURLText = ""
                    }
                }
                .onDisappear {
                    if coordinator.mainSheet == nil {
                        resetAddForm()
                    }
                }
            }
        case .batchDownload:
            NavigationStack {
                BatchDownloadView(
                    defaultFolder: URL(fileURLWithPath: store.settings.defaultDownloadFolder, isDirectory: true),
                    onClose: coordinator.closeMainSheet,
                    onAdd: { pattern, start, end, wildcardLength, folder, startImmediately in
                        store.downloadList.addBatch(
                            pattern: pattern,
                            start: start,
                            end: end,
                            wildcardLength: wildcardLength,
                            folder: folder,
                            startImmediately: startImmediately
                        )
                    }
                )
            }
        case .checksum(let ids):
            NavigationStack {
                let records = ids.compactMap { store.downloadList.record(id: $0) }
                ChecksumView(records: records, service: store.service, onClose: coordinator.closeMainSheet)
            }
        }
    }

    private var dynamicTypeSize: DynamicTypeSize {
        switch store.settings.uiScale ?? 1 {
        case ..<0.85: return .xSmall
        case ..<0.95: return .small
        case ..<1.05: return .medium
        case ..<1.2: return .large
        case ..<1.4: return .xLarge
        default: return .xxLarge
        }
    }

    @ToolbarContentBuilder
    private var workspaceToolbar: some ToolbarContent {
        // Navigation belongs to the leading edge. List tools live on the
        // root page so they disappear while a secondary page is open.
        ToolbarSpacer(.flexible, placement: .primaryAction)

        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Picker("排序", selection: $downloadList.sort) {
                    ForEach(DownloadSort.allCases, id: \.self) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("排序", systemImage: "arrow.up.arrow.down")
                    .modifier(IconLabelStyleModifier(showLabels: store.settings.showIconLabels))
            }
            .help("选择列表排序")

            Menu {
                Button("扫描或导入二维码", systemImage: "qrcode.viewfinder") {
                    coordinator.presentQRCodeImport()
                }
                Toggle("显示保存位置列", isOn: Binding(
                    get: { store.settings.showDownloadLocation },
                    set: { visible in
                        Task {
                            do { try await store.saveShowDownloadLocation(visible) }
                            catch { store.errorMessage = error.localizedDescription }
                        }
                    }
                ))
                Button("批量下载", systemImage: "square.stack.3d.up") {
                    coordinator.presentBatchDownload()
                }
                Divider()
                Button("全选当前列表", systemImage: "checkmark.circle") {
                    downloadList.selectAllVisible()
                }
                .disabled(downloadList.visibleDownloads.isEmpty)
                Button("分享所选二维码…", systemImage: "qrcode") {
                    coordinator.presentQRCodeShare(for: downloadList.selectedDownloads)
                }
                .disabled(!downloadList.hasSelection)
                Button("清除选择", systemImage: "xmark.circle") {
                    downloadList.clearSelection()
                }
                .disabled(!downloadList.hasSelection)
                Divider()
                Button("队列", systemImage: "list.bullet.rectangle") {
                    coordinator.presentQueues()
                }
                Button("分类", systemImage: "folder") {
                    coordinator.presentCategories()
                }
                Button("设置", systemImage: "gearshape") {
                    coordinator.presentSettings()
                }
            } label: {
                Label("更多", systemImage: "ellipsis")
                    .modifier(IconLabelStyleModifier(showLabels: store.settings.showIconLabels))
            }
            .help("更多下载操作")
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            Button {
                coordinator.presentAddDownload()
            } label: {
                Label("新建下载", systemImage: "plus")
                    .modifier(IconLabelStyleModifier(showLabels: store.settings.showIconLabels))
            }
            .help("新建下载（⌘N）")
        }
    }

    private var downloadTable: some View {
        GeometryReader { geometry in
            let tableWidth = max(
                geometry.size.width,
                store.settings.showDownloadLocation ? MainTableLayout.minimumLocationTableWidth : geometry.size.width
            )

            VStack(spacing: 0) {
                // The header owns its own space above the scrolling rows.
                // Only horizontal movement is shared, so columns stay aligned.
                tableHeader
                    .frame(width: tableWidth)
                    .offset(x: -tableHorizontalOffset)
                    .frame(width: geometry.size.width, alignment: .leading)
                    .clipped()

                if store.downloadList.visibleDownloads.isEmpty {
                    emptyState
                        .safeAreaBar(edge: .bottom, spacing: 0) { footer }
                } else {
                    ScrollView(store.settings.showDownloadLocation ? [.horizontal, .vertical] : [.vertical]) {
                        LazyVStack(spacing: 0) {
                            ForEach(store.downloadList.visibleDownloads) { record in
                                DownloadTableRow(
                                    record: record,
                                    isSelected: store.downloadList.selectedIDs.contains(record.id),
                                    onSelect: { store.downloadList.toggleSelection(record.id) },
                                    onOpen: { open(record) },
                                    onOpenDetail: { coordinator.openDetail(for: record.id) },
                                    onShowProgress: {
                                        coordinator.showProgressPanel(for: record, focus: true)
                                    },
                                    onStart: { selectAndStart(record) },
                                    onPause: { selectAndPause(record) },
                                    onRetry: { selectAndRetry(record) },
                                    onRedownload: {
                                        store.downloadList.selectedIDs = [record.id]
                                        store.downloadList.redownloadSelected()
                                    },
                                    onDelete: { selectAndDelete(record) },
                                    onCopyLink: { coordinator.copy(record.source.link) },
                                    onChecksum: { coordinator.presentChecksum(for: [record.id]) },
                                    coordinator: coordinator,
                                    categories: store.categories,
                                    speed: store.downloadList.speed(
                                        for: record.id,
                                        average: store.settings.useAverageSpeed
                                    ),
                                    showLocation: store.settings.showDownloadLocation,
                                    relativeDate: store.settings.useRelativeDateTime,
                                    sizeUnit: store.settings.sizeUnit,
                                    speedUnit: store.settings.speedUnit,
                                    onMoveToCategory: { categoryID in
                                        store.downloadList.selectedIDs = [record.id]
                                        store.assignSelectedToCategory(categoryID, ids: [record.id])
                                    }
                                )
                                Rectangle()
                                    .fill(Color(nsColor: .separatorColor).opacity(0.4))
                                    .frame(height: DownloadVisualStyle.hairline)
                                    .padding(.leading, MainTableLayout.leadingInset)
                            }
                        }
                        .frame(width: tableWidth)
                    }
                    // Changing axes in place can retain AppKit's old content
                    // origin instead of accounting for the sidebar inset.
                    .id(store.settings.showDownloadLocation)
                    .onScrollGeometryChange(for: CGFloat.self) { scroll in
                        scroll.contentOffset.x + scroll.contentInsets.leading
                    } action: { _, offset in
                        tableHorizontalOffset = offset
                    }
                    // Clip the combined area so rows pass under the footer
                    // but never extend up through the fixed header.
                    .safeAreaBar(edge: .bottom, spacing: 0) { footer }
                    .scrollEdgeEffectStyle(.soft, for: .bottom)
                    .clipped()
                }
            }
            .clipped()
        }
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: store.downloadList.visibleDownloads.isEmpty) {
            tableHorizontalOffset = 0
        }
        .onChange(of: store.settings.showDownloadLocation) {
            tableHorizontalOffset = 0
        }
        .transaction { transaction in
            // Progress events arrive frequently; avoid implicit
            // layout animation making rows lag behind the source.
            transaction.animation = nil
        }
    }

    private var tableHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.square")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(width: MainTableLayout.selectionWidth)
            Text("名称")
                .padding(.leading, 41)
                .frame(maxWidth: .infinity, alignment: .leading)
            if store.settings.showDownloadLocation {
                Text("保存位置").frame(width: MainTableLayout.locationWidth, alignment: .leading)
            }
            Text("状态 / 进度")
                .frame(width: MainTableLayout.statusWidth, alignment: .leading)
            Text("大小")
                .frame(width: MainTableLayout.sizeWidth, alignment: .trailing)
            Text("添加时间")
                .frame(width: MainTableLayout.dateWidth, alignment: .trailing)
        }
        .font(DownloadVisualStyle.metadata.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, MainTableLayout.horizontalInset)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .background(DownloadVisualStyle.surface)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if store.downloadList.downloads.isEmpty {
            NativeEmptyState(
                systemImage: "arrow.down.circle",
                title: "暂无下载",
                message: "添加后会显示在这里。"
            )
        } else if !store.downloadList.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            NativeEmptyState(
                systemImage: "magnifyingglass",
                title: "没有匹配的下载任务",
                message: "当前搜索没有匹配结果。"
            ) {
                Button("清除搜索") {
                    store.downloadList.searchText = ""
                }
            }
        } else {
            NativeEmptyState(
                systemImage: store.downloadList.filter.systemImage,
                title: "当前筛选为空",
                message: "当前筛选没有匹配结果。"
            ) {
                Button("显示全部") {
                    store.downloadList.filter = .all
                }
            }
        }
    }

    private var footer: some View {
        let active = downloadList.downloads.count {
            $0.status == .preparing || $0.status == .downloading || $0.status == .retrying
        }
        let hasActions = downloadList.hasSelection || active > 0
        let summary = footerSummary(active: active)
        return HStack(spacing: 12) {
            Label(summary, systemImage: "arrow.down.circle")
                .font(.callout.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .layoutPriority(-1)
                .help(summary)
            if hasActions {
                Divider().frame(height: 16)
            }
            if downloadList.canStartSelection {
                Button {
                    downloadList.startSelected()
                } label: {
                    Label("继续", systemImage: "play.fill")
                }
            }
            if downloadList.canPauseSelection {
                Button {
                    downloadList.pauseSelected()
                } label: {
                    Label("暂停", systemImage: "pause.fill")
                }
            }
            if active > 0 {
                Button {
                    downloadList.stopAll()
                } label: {
                    Label("停止全部", systemImage: "stop.fill")
                }
            }
            if downloadList.hasSelection {
                Button(role: .destructive) {
                    viewState.isShowingRemoveConfirmation = true
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.regular)
        .padding(.horizontal, 16)
        .frame(minHeight: 36)
        .accessibilityElement(children: .contain)
        .modifier(LiquidGlassActionSurface(shape: Capsule(), isInteractive: hasActions))
        .padding(.horizontal, MainTableLayout.horizontalInset)
        .padding(.vertical, 10)
    }

    private func footerSummary(active: Int) -> String {
        let totals = "\(downloadList.downloads.count) 个任务 · \(active) 个进行中"
        guard downloadList.hasSelection else { return totals }
        let selection = DownloadSelectionSummary(records: downloadList.selectedDownloads)
        return "\(totals) · \(selection.text(unit: store.settings.sizeUnit))"
    }

    private func resetAddForm() {
        guard !submission.isSubmitting else { return }
        submission.rememberFolder = false
        submission.folderWasChosen = false
        submission.errorMessage = nil
        submission.addedIDs = []
        submission.tasksAdded = false
        submission.resolvedFolder = nil
        submission.resolvedCategoryID = nil
        viewState.folderURL = URL(fileURLWithPath: store.settings.defaultDownloadFolder, isDirectory: true)
        viewState.urlText = ""
        viewState.nameText = ""
        viewState.queueID = nil
        viewState.categoryID = nil
        viewState.startImmediately = true
    }

    private func open(_ record: DownloadRecord) {
        if record.status == .completed {
            coordinator.openFile(record)
        } else {
            coordinator.openDetail(for: record.id)
        }
    }

    private func selectAndStart(_ record: DownloadRecord) {
        store.downloadList.selectedIDs = [record.id]
        store.downloadList.startSelected()
    }

    private func selectAndPause(_ record: DownloadRecord) {
        store.downloadList.selectedIDs = [record.id]
        store.downloadList.pauseSelected()
    }

    private func selectAndRetry(_ record: DownloadRecord) {
        store.downloadList.selectedIDs = [record.id]
        store.downloadList.retrySelected()
    }

    private func selectAndDelete(_ record: DownloadRecord) {
        store.downloadList.selectedIDs = [record.id]
        viewState.isShowingRemoveConfirmation = true
    }
}

private struct DownloadDateLabel: View {
    let date: Date
    let relative: Bool

    var body: some View {
        // Refresh periodically so "刚刚" naturally becomes minutes or hours
        // even when no download event causes the row to redraw.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(displayText(at: context.date))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func displayText(at now: Date) -> String {
        guard relative else {
            return absoluteDateText
        }

        let elapsed = now.timeIntervalSince(date)
        guard elapsed >= 0 else { return "刚刚" }
        if elapsed < 60 { return "刚刚" }
        if elapsed < 60 * 60 {
            return "\(max(1, Int(elapsed / 60))) 分钟前"
        }
        if elapsed < 60 * 60 * 24 {
            return "\(max(1, Int(elapsed / (60 * 60)))) 小时前"
        }
        if elapsed < 60 * 60 * 24 * 7 {
            return "\(max(1, Int(elapsed / (60 * 60 * 24)))) 天前"
        }
        return absoluteDateText
    }

    private var absoluteDateText: String {
        date.formatted(
            .dateTime
                .locale(Locale(identifier: "zh_CN"))
                .year()
                .month()
                .day()
        )
    }
}

@MainActor
final class MainViewState: ObservableObject {
    @Published var urlText = ""
    @Published var nameText = ""
    @Published var folderURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads", isDirectory: true)
    @Published var queueID: DownloadID?
    @Published var categoryID: DownloadID?
    @Published var startImmediately = true
    @Published var isShowingFolderPicker = false
    @Published var isShowingRemoveConfirmation = false
    @Published var sidebarWidth: CGFloat = 240
    @Published var columnVisibility: NavigationSplitViewVisibility = .all
}

private struct IconLabelStyleModifier: ViewModifier {
    let showLabels: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if showLabels {
            content.labelStyle(.titleAndIcon)
        } else {
            content.labelStyle(.iconOnly)
        }
    }
}

private enum MainTableLayout {
    static let selectionWidth: CGFloat = 24
    static let locationWidth: CGFloat = 220
    static let minimumLocationTableWidth: CGFloat = 1_120
    static let statusWidth: CGFloat = 190
    static let sizeWidth: CGFloat = 150
    static let dateWidth: CGFloat = 174
    static let horizontalInset: CGFloat = 20
    static let leadingInset: CGFloat = horizontalInset + selectionWidth + 12
}

private struct SidebarView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var downloadList: DownloadListStore
    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        VStack(spacing: 0) {
            List(selection: filterSelection) {
                Section("下载") {
                    sidebarItem(.all)
                    sidebarItem(.active)
                    sidebarItem(.paused)
                    sidebarItem(.completed)
                    sidebarItem(.failed)
                }

                if !store.queues.isEmpty {
                    Section("队列") {
                        ForEach(store.queues, id: \.id) { queue in
                            sidebarItem(.queue(queue.id), title: queue.name, image: "list.bullet.rectangle")
                        }
                    }
                }

                if !store.categories.isEmpty {
                    Section {
                        ForEach(store.categories, id: \.id) { category in
                            sidebarItem(
                                .category(category.id),
                                title: category.name,
                                image: category.icon.isEmpty ? "folder" : category.icon
                            )
                        }
                    } header: {
                        HStack {
                            Text("分类")
                            Spacer()
                            Button {
                                coordinator.presentCategories()
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .buttonStyle(.plain)
                            .help("管理分类")
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)

            SidebarFooter(
                updates: coordinator.updates,
                isSettingsSelected: coordinator.isShowingSettings,
                openSettings: coordinator.presentSettings
            )
        }
        .background(DownloadVisualStyle.sidebarBackground)
    }

    // Clearing a live list selection also pops the detail stack in NavigationSplitView.
    // Disconnect it while editing settings so a filter can wait for discard confirmation.
    private var filterSelection: Binding<DownloadFilter?>? {
        guard !coordinator.isShowingSettings else { return nil }
        return Binding(
            get: { downloadList.filter },
            set: { if let filter = $0 { coordinator.selectFilter(filter) } }
        )
    }

    @ViewBuilder
    private func sidebarItem(_ filter: DownloadFilter, title: String? = nil, image: String? = nil) -> some View {
        let label = HStack(spacing: 9) {
            Image(systemName: image ?? filter.systemImage)
                .frame(width: 20, alignment: .center)
                .accessibilityHidden(true)
            Text(title ?? filter.title)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("\(count(for: filter))")
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 22)
                .padding(.horizontal, 3)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.04), in: Capsule())
        }
        .help(title ?? filter.title)
        if coordinator.isShowingSettings {
            Button { coordinator.selectFilter(filter) } label: {
                label.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            label.tag(filter)
        }
    }

    private func count(for filter: DownloadFilter) -> Int {
        switch filter {
        case .all:
            return downloadList.downloads.count
        case .active:
            return downloadList.downloads.filter { isActive($0) }.count
        case .completed:
            return downloadList.downloads.filter { $0.status == .completed }.count
        case .failed:
            return downloadList.downloads.filter {
                $0.status == .failed || $0.status == .waitingForSourceRefresh
            }.count
        case .paused:
            return downloadList.downloads.filter { $0.status == .paused }.count
        case .queue(let id):
            return downloadList.downloads.filter { $0.queueID == id }.count
        case .category(let id):
            return downloadList.downloads.filter { $0.categoryID == id }.count
        }
    }

    private func isActive(_ record: DownloadRecord) -> Bool {
        record.status == .preparing || record.status == .downloading || record.status == .retrying
    }
}

struct SidebarFooter: View {
    let updates: AppUpdateController
    let isSettingsSelected: Bool
    let openSettings: () -> Void
    @State private var isHovered = false
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        HStack(spacing: 6) {
            Button(action: openSettings) {
                HStack(spacing: 9) {
                    Image(systemName: "gearshape")
                        .frame(width: 20)
                    Text("设置").lineLimit(1)
                }
                .foregroundStyle(isSettingsSelected && appearsActive ? Color.white : .primary)
                .padding(.leading, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(settingsBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .accessibilityLabel("设置")
            .accessibilityAddTraits(isSettingsSelected ? .isSelected : [])
            .help("设置")

            SidebarUpdateButton(controller: updates)
        }
        .frame(height: 36)
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    private var settingsBackground: Color {
        if isSettingsSelected {
            return appearsActive ? .accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
        }
        return isHovered ? Color.primary.opacity(0.07) : .clear
    }
}

private struct DownloadTableRow: View {
    let record: DownloadRecord
    let isSelected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onOpenDetail: () -> Void
    let onShowProgress: () -> Void
    let onStart: () -> Void
    let onPause: () -> Void
    let onRetry: () -> Void
    let onRedownload: () -> Void
    let onDelete: () -> Void
    let onCopyLink: () -> Void
    let onChecksum: () -> Void
    @ObservedObject var coordinator: AppCoordinator
    let categories: [DownloadCategory]
    let speed: Double?
    let showLocation: Bool
    let relativeDate: Bool
    let sizeUnit: String
    let speedUnit: String
    let onMoveToCategory: (DownloadID?) -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            Toggle(
                "",
                isOn: Binding(
                    get: { isSelected },
                    set: { newValue in
                        guard newValue != isSelected else { return }
                        onSelect()
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.checkbox)
            .frame(width: MainTableLayout.selectionWidth)
            .help(isSelected ? "取消选择" : "选择任务")
            .accessibilityLabel("选择 \(record.name)")

            HStack(spacing: 9) {
                DownloadIconTile(systemImage: iconName, tint: iconColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.name)
                        .lineLimit(1)
                        .font(.body.weight(.medium))
                        .truncationMode(.middle)
                        .help(record.name)
                    if DownloadFailureView.isVisible(for: record.status),
                       let summary = DownloadFailureText.summary(record.error) {
                        Text(summary)
                            .lineLimit(1)
                            .font(DownloadVisualStyle.metadata)
                            .foregroundStyle(DownloadVisualStyle.tint(for: record.status))
                            .help(summary)
                    } else {
                        Text(record.source.link)
                            .lineLimit(1)
                            .font(DownloadVisualStyle.metadata)
                            .foregroundStyle(.secondary)
                            .truncationMode(.middle)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showLocation {
                Text(record.folder)
                    .font(DownloadVisualStyle.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: MainTableLayout.locationWidth, alignment: .leading)
                    .help(record.folder)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Label {
                        Text(statusText)
                            .foregroundStyle(DownloadVisualStyle.tint(for: record.status))
                    } icon: {
                        Image(systemName: statusIcon)
                            .foregroundStyle(iconColor)
                    }
                        .font(.caption.weight(.medium))
                        .symbolRenderingMode(.monochrome)
                    Spacer(minLength: 4)
                    if let percent {
                        Text("\(percent)%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                if let total = record.totalBytes, total > 0 {
                    DownloadProgressTrack(
                        value: Double(record.downloadedBytes) / Double(total),
                        tint: iconColor
                    )
                }
            }
            .font(.caption)
            .frame(width: MainTableLayout.statusWidth, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text(sizeText)
                    .font(DownloadVisualStyle.numeric)
                    .foregroundStyle(.primary)
                if let speedText {
                    Text(speedText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: MainTableLayout.sizeWidth, alignment: .trailing)

            DownloadDateLabel(date: record.createdAt, relative: relativeDate)
                .font(DownloadVisualStyle.metadata)
                .foregroundStyle(.secondary)
                .frame(width: MainTableLayout.dateWidth, alignment: .trailing)
                .help("添加时间：\(DownloadTimePresentation.full(record.createdAt))")
                .accessibilityLabel("添加时间")
                .accessibilityValue(DownloadTimePresentation.full(record.createdAt))
        }
        .contentShape(Rectangle())
        .padding(.horizontal, MainTableLayout.horizontalInset)
        .padding(.vertical, 12)
        .background(
            isSelected
                ? Color.accentColor.opacity(0.08)
                : isHovered ? Color.primary.opacity(0.035) : Color.clear
        )
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor)
                    .frame(width: 3)
                    .padding(.vertical, 12)
                    .accessibilityHidden(true)
            }
        }
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2, perform: onOpen)
        .contextMenu {
            FileQuickActionButton(record: record, coordinator: coordinator)
            Button("打开文件", systemImage: "arrow.up.right.square") { onOpen() }
                .disabled(record.status != .completed)
            OpenWithMenu(record: record, coordinator: coordinator)
            Button("查看详情", systemImage: "info.circle") { onOpenDetail() }
            Button("分享二维码", systemImage: "qrcode") {
                let selection = coordinator.store.downloadList
                coordinator.presentQRCodeShare(for: selection.selectedIDs.contains(record.id) ? selection.selectedDownloads : [record])
            }
            if canShowProgress {
                Button("显示下载进度", systemImage: "chart.bar.xaxis", action: onShowProgress)
            }
            Divider()
            if requiresSourceRefresh {
                Button("更新来源", systemImage: "link.badge.plus", action: onOpenDetail)
            } else {
                switch record.status {
                case .preparing, .downloading, .retrying:
                    Button("暂停", systemImage: "pause.fill", action: onPause)
                case .failed:
                    Button("重试", systemImage: "arrow.clockwise", action: onRetry)
                    Button("更新来源", systemImage: "link.badge.plus", action: onOpenDetail)
                case .cancelled:
                    Button("重试", systemImage: "arrow.clockwise", action: onRetry)
                case .completed:
                    Button("重新下载", systemImage: "arrow.clockwise", action: onRedownload)
                default:
                    Button("继续", systemImage: "play.fill", action: onStart)
                }
            }
            Button("复制链接", systemImage: "link", action: onCopyLink)
            if !categories.isEmpty {
                Menu("移动到分类", systemImage: "folder") {
                    Button("未分类") { onMoveToCategory(nil) }
                    Divider()
                    ForEach(categories, id: \.id) { category in
                        Button {
                            onMoveToCategory(category.id)
                        } label: {
                            Label(category.name, systemImage: category.icon.isEmpty ? "folder" : category.icon)
                        }
                    }
                }
            }
            Button("验证文件完整性", systemImage: "checkmark.shield", action: onChecksum)
                .disabled(record.status != .completed)
            Divider()
            Button("删除", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }

    private var statusText: String {
        switch record.status {
        case .added: return "已添加"
        case .preparing: return "准备中"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .retrying: return "等待重试"
        case .waitingForSourceRefresh: return "等待更新来源"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    private var percent: Int? {
        guard let total = record.totalBytes, total > 0 else { return nil }
        return Int((Double(record.downloadedBytes) / Double(total) * 100).rounded())
    }

    private var canShowProgress: Bool {
        switch record.status {
        case .preparing, .downloading, .paused, .retrying, .waitingForSourceRefresh:
            return true
        case .added, .completed, .failed, .cancelled:
            return false
        }
    }

    private var requiresSourceRefresh: Bool {
        record.status == .waitingForSourceRefresh || record.sourceRefreshReason != nil
    }

    private var statusIcon: String {
        switch record.status {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .waitingForSourceRefresh: return "link.badge.plus"
        case .paused: return "pause.fill"
        case .downloading, .preparing, .retrying: return "arrow.down"
        case .cancelled: return "xmark.circle.fill"
        case .added: return "clock"
        }
    }

    private var sizeText: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = sizeUnit == "DecimalBytes" ? .decimal : .binary
        if let total = record.totalBytes, total > 0 {
            let downloaded = ByteCountText.string(
                fromByteCount: record.downloadedBytes,
                formatter: formatter
            )
            let totalText = ByteCountText.string(fromByteCount: total, formatter: formatter)
            return "\(downloaded) / \(totalText)"
        }
        return ByteCountText.string(fromByteCount: record.downloadedBytes, formatter: formatter)
    }

    private var speedText: String? {
        guard let speed, speed > 0 else { return nil }
        let formatter = ByteCountFormatter()
        formatter.countStyle = speedUnit == "DecimalBytes" ? .decimal : .binary
        formatter.allowsNonnumericFormatting = false
        return "\(formatter.string(fromByteCount: Int64(speed))) / 秒"
    }

    private var iconName: String {
        switch record.status {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .waitingForSourceRefresh: return "link.badge.plus"
        case .paused: return "pause.circle.fill"
        case .downloading, .preparing, .retrying: return "arrow.down.circle.fill"
        case .cancelled: return "xmark.circle.fill"
        case .added: return "clock.arrow.circlepath"
        }
    }

    private var iconColor: Color {
        DownloadVisualStyle.indicatorTint(for: record.status)
    }
}
