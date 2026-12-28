import SwiftUI
import CoolDownloadCore

struct DownloadDetailSheet: View {
    private let initialRecord: DownloadRecord
    @ObservedObject var store: DownloadListStore
    @ObservedObject var coordinator: AppCoordinator
    @StateObject private var viewState: DownloadDetailViewState

    init(record: DownloadRecord, store: DownloadListStore, coordinator: AppCoordinator) {
        self.initialRecord = record
        self.store = store
        self.coordinator = coordinator
        _viewState = StateObject(wrappedValue: DownloadDetailViewState(record: record))
    }

    private var record: DownloadRecord {
        store.record(id: initialRecord.id) ?? initialRecord
    }

    enum DetailTab: String, CaseIterable {
        case info = "信息"
        case settings = "下载设置"
    }

    var body: some View {
        VStack(spacing: 0) {
            NativePageHeader(
                title: record.name,
                subtitle: statusText,
                systemImage: detailSystemImage,
                tint: detailTint
            ) {
                Picker("详情", selection: $viewState.tab) {
                    ForEach(DetailTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 190)
            }
            Divider()

            NativePageContent {
                Group {
                    switch viewState.tab {
                    case .info:
                        infoPage
                    case .settings:
                        settingsPage
                    }
                }
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                GlassEffectContainer(spacing: 6) {
                    actionBar
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var infoPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            if DownloadFailureView.isVisible(for: record.status) {
                NativePageSurface {
                    DownloadFailureView(record: record)
                }
            }
            if let total = record.totalBytes, total > 0 {
                progressAndConnections(total: total)
            } else if !sortedParts.isEmpty {
                connectionDetails
            }

            NativeSettingsGroup(title: "下载信息") {
                detailRow("状态", statusText)
                detailRow("文件大小", sizeText)
                detailRow("添加时间", DownloadTimePresentation.full(record.createdAt))
                detailRow("开始时间", DownloadTimePresentation.full(record.startedAt))
                detailRow("完成时间", DownloadTimePresentation.full(record.completedAt))
                detailRow(
                    "已下载",
                    ByteCountText.string(fromByteCount: record.downloadedBytes, formatter: byteFormatter)
                )
                detailRow(
                    "断点续传",
                    ResumeSupportPresentation.text(record.supportsResume),
                    valueColor: ResumeSupportPresentation.tint(record.supportsResume)
                )
                detailRow("保存路径", record.destinationURL.path)
                sourceRow
                if let etag = record.etag {
                    detailRow("ETag（实体标签）", etag)
                }
                if let modified = modificationDateText {
                    detailRow("修改时间", modified, showsDivider: false)
                }
            }
            if canEditSource {
                sourceRefreshEditor
            } else if let error = record.error, !DownloadFailureView.isVisible(for: record.status) {
                SettingsSectionView(title: "错误详情", description: "") {
                    Text(error)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private func progressAndConnections(total: Int64) -> some View {
        if sortedParts.isEmpty {
            progressSummary(total: total)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    progressSummary(total: total)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    connectionDetails
                        .frame(width: 360, alignment: .topLeading)
                }
                VStack(spacing: 14) {
                    progressSummary(total: total)
                    connectionDetails
                }
            }
        }
    }

    private func progressSummary(total: Int64) -> some View {
        NativePageSurface {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("下载进度")
                        .font(.headline)
                    Spacer()
                    Text("\(percent)%")
                        .font(DownloadVisualStyle.percentage)
                        .foregroundStyle(detailTint)
                }
                DownloadProgressTrack(
                    value: Double(record.downloadedBytes) / Double(total),
                    tint: detailTint,
                    height: 8
                )
                Text("\(ByteCountText.string(fromByteCount: record.downloadedBytes, formatter: byteFormatter)) / \(ByteCountText.string(fromByteCount: total, formatter: byteFormatter))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                HStack(spacing: 0) {
                    detailMetric("当前速度", value: currentSpeedText)
                    Divider().frame(height: 38)
                    detailMetric("剩余时间", value: remainingTimeText)
                        .padding(.leading, 18)
                    Divider().frame(height: 38)
                    detailMetric("活动连接", value: "\(activeConnectionCount) / \(connectionLimit)")
                        .padding(.leading, 18)
                }
                .padding(.top, 4)
            }
        }
    }

    private var connectionDetails: some View {
        NativePageSurface(padding: 0) {
            if record.status == .downloading {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    connectionDetailsContent(at: context.date)
                }
            } else {
                connectionDetailsContent(at: record.updatedAt)
            }
        }
    }

    private func connectionDetailsContent(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("连接明细")
                        .font(.headline)
                    Text("每个分段实时速度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text("\(activeConnectionCount) / \(connectionLimit) 活动")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.accentColor.opacity(0.10), in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)

            Divider()

            ForEach(sortedParts, id: \.id) { part in
                connectionRow(part, at: date)
                if part.id != sortedParts.last?.id {
                    Divider()
                }
            }
        }
    }

    private func connectionRow(_ part: DownloadPart, at date: Date) -> some View {
        let progress = connectionProgress(part)
        let tint = connectionColor(part)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("连接 \(part.id + 1)")
                    .font(.callout.weight(.medium))
                Text(connectionRangeText(part))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text(connectionStatus(part))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(tint.opacity(0.10), in: Capsule())
            }
            HStack(spacing: 8) {
                Text(connectionSpeedText(part, at: date))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            DownloadProgressTrack(value: progress, tint: tint, height: 5)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func detailMetric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(DownloadVisualStyle.metric)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sourceRefreshEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            NativeSettingsGroup(title: "更新下载来源") {
                NativeSettingsRow(title: "新地址") {
                    SecureField("HTTP 或 HTTPS 地址", text: $viewState.sourceLink)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .accessibilityLabel("新的下载地址")
                }
                ForEach($viewState.sourceHeaders) { $header in
                    NativeSettingsRow(title: "请求头") {
                        HStack(spacing: 8) {
                            TextField("名称", text: $header.name)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 130)
                                .accessibilityLabel("请求头名称")
                            SecureField("值", text: $header.value)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 180)
                                .accessibilityLabel("请求头值")
                            Button {
                                viewState.removeSourceHeader(id: header.id)
                            } label: {
                                Image(systemName: "minus.circle")
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.borderless)
                            .help("删除请求头")
                            .accessibilityLabel("删除请求头")
                        }
                    }
                }
                NativeSettingsRow(title: "", showsDivider: false) {
                    Button("添加请求头", systemImage: "plus") {
                        viewState.addSourceHeader()
                    }
                    .disabled(viewState.sourceHeaders.count >= 64)
                }
            }
            if !requiresSourceRefresh {
                Button(viewState.isPatchingSource ? "更新中…" : "更新来源", systemImage: "link.badge.plus") {
                    updateSource()
                }
                .disabled(viewState.isPatchingSource || viewState.sourceLink
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let message = viewState.sourceUpdateMessage {
                Label(message, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            if let error = viewState.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var settingsPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            NativeSettingsGroup(title: "任务下载设置") {
                NativeSettingsRow(title: "最大连接数") {
                    settingField(
                        placeholder: "空=继承主机/全局上限",
                        text: $viewState.threadCount,
                        effect: threadCountEffectText
                    )
                    .help("空值继承主机或全局连接上限；实际连接数仍由自适应调度决定")
                }
                NativeSettingsRow(title: "速度限制") {
                    settingField(
                        placeholder: "字节/秒（空=继承，0=本地不限）",
                        text: $viewState.speedLimit,
                        effect: speedLimitEffectText
                    )
                    .help("空值继承主机或全局设置；0 只取消任务本地上限，全局上限仍生效")
                }
                NativeSettingsRow(title: "完成窗口", showsDivider: false) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Picker("完成窗口", selection: $viewState.completionDialogMode) {
                            Text("使用全局设置").tag(DownloadDetailViewState.CompletionDialogMode.global)
                            Text("显示").tag(DownloadDetailViewState.CompletionDialogMode.show)
                            Text("不显示").tag(DownloadDetailViewState.CompletionDialogMode.hide)
                        }
                        .labelsHidden()
                        .frame(width: 190)
                        effectLabel(completionDialogEffectText)
                    }
                }
            }
            if let error = viewState.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func saveTaskSettings() {
        let threadText = viewState.threadCount.trimmingCharacters(in: .whitespacesAndNewlines)
        let speedText = viewState.speedLimit.trimmingCharacters(in: .whitespacesAndNewlines)
        let threadCount: Int?
        if threadText.isEmpty {
            threadCount = nil
        } else if let value = Int(threadText), (1...64).contains(value) {
            threadCount = value
        } else {
            viewState.errorMessage = "任务最大连接数必须是 1 到 64 之间的整数，或留空。"
            return
        }
        let speedLimit: Int64?
        if speedText.isEmpty {
            speedLimit = nil
        } else if let value = Int64(speedText), value >= 0 {
            speedLimit = value
        } else {
            viewState.errorMessage = "速度限制必须是非负整数，或留空。"
            return
        }
        let showCompletionDialog: Bool?
        switch viewState.completionDialogMode {
        case .global: showCompletionDialog = nil
        case .show: showCompletionDialog = true
        case .hide: showCompletionDialog = false
        }
        let settings = DownloadTaskSettings(
            threadCount: threadCount,
            speedLimit: speedLimit,
            showCompletionDialog: showCompletionDialog
        )
        viewState.isSaving = true
        viewState.errorMessage = nil
        Task { @MainActor in
            do {
                try await store.updateTaskSettings(id: record.id, settings: settings)
                viewState.isSaving = false
            } catch {
                viewState.isSaving = false
                viewState.errorMessage = error.localizedDescription
            }
        }
    }

    private func updateSource() {
        let link = viewState.sourceLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else {
            viewState.errorMessage = "请输入新的下载地址。"
            return
        }
        var headers: [String: String] = [:]
        var normalizedNames: Set<String> = []
        for header in viewState.sourceHeaders {
            let name = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty, header.value.isEmpty { continue }
            guard !name.isEmpty else {
                viewState.errorMessage = "请求头名称不能为空。"
                return
            }
            guard normalizedNames.insert(name.lowercased()).inserted else {
                viewState.errorMessage = "请求头名称不能重复。"
                return
            }
            headers[name] = header.value
        }

        viewState.showsSourceEditor = true
        viewState.isPatchingSource = true
        viewState.errorMessage = nil
        viewState.sourceUpdateMessage = nil
        Task { @MainActor in
            do {
                let result = try await store.patchSource(
                    id: record.id,
                    link: link,
                    headers: headers.isEmpty ? nil : headers
                )
                viewState.clearSourceDraft()
                viewState.isPatchingSource = false
                viewState.sourceUpdateMessage = result.continued
                    ? "来源已更新，下载已继续。"
                    : "来源已更新，请点击继续。"
            } catch {
                viewState.isPatchingSource = false
                viewState.errorMessage = DownloadFailureText.message(for: error)
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button("分享二维码", systemImage: "qrcode") { coordinator.presentQRCodeShare(for: record) }
            if canShowProgress {
                Button("显示下载进度", systemImage: "chart.bar.xaxis") {
                    coordinator.showProgressPanel(for: record, focus: true)
                }
            }
            if record.status == .completed {
                if FileQuickActionKind.detect(record) != nil {
                    Menu("更多操作", systemImage: "ellipsis.circle") {
                        Button("打开文件", systemImage: "arrow.up.right.square") {
                            coordinator.openFile(record)
                        }
                        Button("打开所在目录", systemImage: "folder") {
                            coordinator.revealFile(record)
                        }
                        OpenWithMenu(record: record, coordinator: coordinator)
                    }
                    .menuStyle(.button)
                } else {
                    Button("打开文件", systemImage: "arrow.up.right.square") {
                        coordinator.openFile(record)
                    }
                    Button("打开所在目录", systemImage: "folder") {
                        coordinator.revealFile(record)
                    }
                }
            }
            Spacer(minLength: 20)
            if requiresSourceRefresh {
                Button(
                    viewState.isPatchingSource ? "更新中…" : "更新来源",
                    systemImage: "link.badge.plus"
                ) {
                    updateSource()
                }
                .buttonStyle(.glassProminent)
                .disabled(viewState.isPatchingSource || viewState.sourceLink
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                switch record.status {
                case .preparing, .downloading, .retrying:
                    Button("暂停", systemImage: "pause.fill") {
                        store.selectedIDs = [record.id]
                        store.pauseSelected()
                    }
                case .failed, .cancelled:
                    Button("重试", systemImage: "arrow.clockwise") {
                        store.selectedIDs = [record.id]
                        store.retrySelected()
                    }
                case .waitingForSourceRefresh:
                    EmptyView()
                case .completed:
                    Button("重新下载", systemImage: "arrow.clockwise") {
                        store.selectedIDs = [record.id]
                        store.redownloadSelected()
                    }
                default:
                    Button("继续", systemImage: "play.fill") {
                        store.selectedIDs = [record.id]
                        store.startSelected()
                    }
                }
            }
            if viewState.tab == .info {
                FileQuickActionButton(record: record, coordinator: coordinator)
                    .buttonStyle(.glassProminent)
            } else {
                FileQuickActionButton(record: record, coordinator: coordinator)
            }
            if viewState.tab == .settings {
                Button(viewState.isSaving ? "保存中…" : "保存下载设置") {
                    saveTaskSettings()
                }
                .buttonStyle(.glassProminent)
                .disabled(viewState.isSaving)
            }
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .buttonStyle(.glass)
        .disabled(viewState.isPatchingSource)
    }

    private func detailRow(
        _ title: String,
        _ value: String,
        showsDivider: Bool = true,
        valueColor: Color = .primary
    ) -> some View {
        NativeSettingsRow(title: title, showsDivider: showsDivider) {
            Text(value)
                .foregroundStyle(valueColor)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 360, alignment: .trailing)
        }
    }

    private var sourceRow: some View {
        NativeSettingsRow(title: "源地址") {
            HStack(spacing: 6) {
                Text(record.source.link)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
                Button {
                    coordinator.copy(record.source.link)
                    viewState.markLinkCopied()
                } label: {
                    Image(systemName: viewState.didCopyLink ? "checkmark" : "doc.on.doc")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .help(viewState.didCopyLink ? "已复制" : "复制下载链接（⇧⌘C）")
                .accessibilityLabel(viewState.didCopyLink ? "下载链接已复制" : "复制下载链接")
            }
            .frame(maxWidth: 360, alignment: .trailing)
        }
    }

    private func settingField(placeholder: String, text: Binding<String>, effect: String) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 220)
            effectLabel(effect)
        }
    }

    private func effectLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var threadCountEffectText: String {
        if !record.parts.isEmpty || record.status == .completed {
            return "重新下载时生效"
        }
        switch record.status {
        case .added, .paused, .failed, .cancelled, .waitingForSourceRefresh:
            return "下次开始时生效"
        case .preparing, .downloading, .retrying:
            return "尚未创建 Range 工作块时本次生效"
        case .completed:
            return "重新下载时生效"
        }
    }

    private var speedLimitEffectText: String {
        switch record.status {
        case .preparing, .downloading, .retrying:
            return "保存后立即生效"
        case .completed:
            return "重新下载时生效"
        case .added, .paused, .failed, .cancelled, .waitingForSourceRefresh:
            return "下次开始时生效"
        }
    }

    private var completionDialogEffectText: String {
        record.status == .completed ? "重新下载完成时生效" : "任务完成时生效"
    }

    private var modificationDateText: String? {
        guard let rawValue = record.lastModified else { return nil }
        guard let date = record.lastModifiedDate else { return rawValue }
        return DownloadDetailDateText.string(from: date)
    }

    private var canShowProgress: Bool {
        switch record.status {
        case .preparing, .downloading, .paused, .retrying, .waitingForSourceRefresh:
            return true
        case .added, .completed, .failed, .cancelled:
            return false
        }
    }

    private var canEditSource: Bool {
        record.status == .failed || requiresSourceRefresh
            || (viewState.showsSourceEditor && record.status == .paused)
    }

    private var requiresSourceRefresh: Bool {
        record.status == .waitingForSourceRefresh || record.sourceRefreshReason != nil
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

    private var detailSystemImage: String {
        switch record.status {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .waitingForSourceRefresh: return "link.badge.plus"
        case .paused, .cancelled: return "pause.circle.fill"
        default: return "arrow.down.circle.fill"
        }
    }

    private var detailTint: Color {
        switch record.status {
        case .completed: return .green
        case .failed: return .red
        case .waitingForSourceRefresh: return .yellow
        case .paused, .cancelled: return .orange
        default: return .accentColor
        }
    }

    private var percent: Int {
        guard let total = record.totalBytes, total > 0 else { return 0 }
        return Int((Double(record.downloadedBytes) / Double(total) * 100).rounded())
    }

    private var currentSpeedText: String {
        guard let speed = store.speed(
            for: record.id,
            average: coordinator.store.settings.useAverageSpeed
        ), speed > 0 else { return "--" }
        return "\(speedFormatter.string(fromByteCount: Int64(speed))) / 秒"
    }

    private var remainingTimeText: String {
        guard let total = record.totalBytes,
              let speed = store.speed(
                for: record.id,
                average: coordinator.store.settings.useAverageSpeed
              ),
              speed > 0,
              total > record.downloadedBytes else { return "--" }
        let seconds = max(0, Int((Double(total - record.downloadedBytes) / speed).rounded(.up)))
        let minutes = seconds / 60
        if minutes >= 60 {
            return "约 \(minutes / 60) 小时"
        }
        if minutes > 0 {
            return "约 \(minutes) 分钟"
        }
        return "不到 1 分钟"
    }

    private var connectionLimit: Int {
        displayedConnectionLimit(
            for: record,
            globalLimit: coordinator.store.settings.threadCount,
            perHostSettings: coordinator.store.perHostSettings
        )
    }

    private var activeConnectionCount: Int {
        store.activeConnectionCount(for: record.id)
    }

    private var sortedParts: [DownloadPart] {
        record.parts.sorted { $0.id < $1.id }
    }

    private func connectionProgress(_ part: DownloadPart) -> Double {
        guard let to = part.to, to >= part.from else {
            return part.completed ? 1 : 0
        }
        return min(1, max(0, Double(part.downloaded) / Double(to - part.from + 1)))
    }

    private func connectionStatus(_ part: DownloadPart) -> String {
        if part.completed || connectionProgress(part) >= 1 { return "已完成" }
        if record.status == .paused { return "已暂停" }
        if record.status == .failed || record.status == .cancelled { return "已停止" }
        if record.status == .retrying { return "等待重试" }
        if record.status == .waitingForSourceRefresh { return "等待来源" }
        if part.downloaded > 0 { return "下载中" }
        return "等待中"
    }

    private func connectionColor(_ part: DownloadPart) -> Color {
        if part.completed || connectionProgress(part) >= 1 {
            return DownloadVisualStyle.indicatorTint(for: .completed)
        }
        if record.status == .failed || record.status == .cancelled {
            return DownloadVisualStyle.failure
        }
        if record.status == .paused || record.status == .retrying
            || record.status == .waitingForSourceRefresh {
            return DownloadVisualStyle.indicatorTint(for: .paused)
        }
        if part.downloaded > 0 { return .accentColor }
        return .secondary.opacity(0.45)
    }

    private func connectionSpeedText(_ part: DownloadPart, at date: Date) -> String {
        guard record.status == .downloading,
              !part.completed,
              let speed = store.speed(for: record.id, partID: part.id, at: date) else {
            return "--"
        }
        return "\(speedFormatter.string(fromByteCount: Int64(speed))) / 秒"
    }

    private func connectionRangeText(_ part: DownloadPart) -> String {
        let start = part.from == 0 ? "0" : formattedByteCount(part.from)
        guard let to = part.to else { return "\(start)+" }
        return "\(start)–\(formattedByteCount(to))"
    }

    private func formattedByteCount(_ bytes: Int64) -> String {
        ByteCountText.string(fromByteCount: bytes, formatter: byteFormatter)
    }

    private var sizeText: String {
        guard let total = record.totalBytes else { return "未知" }
        return ByteCountText.string(fromByteCount: total, formatter: byteFormatter)
    }

    private var byteFormatter: ByteCountFormatter {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }

    private var speedFormatter: ByteCountFormatter {
        let formatter = ByteCountFormatter()
        formatter.countStyle = coordinator.store.settings.speedUnit == "DecimalBytes" ? .decimal : .binary
        formatter.allowsNonnumericFormatting = false
        return formatter
    }

}

enum DownloadDetailDateText {
    static func string(from date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy年M月d日 HH:mm:ss"
        return formatter.string(from: date)
    }
}

@MainActor
private final class DownloadDetailViewState: ObservableObject {
    @Published var tab: DownloadDetailSheet.DetailTab = .info

    enum CompletionDialogMode: String, CaseIterable {
        case global
        case show
        case hide
    }

    @Published var threadCount: String
    @Published var speedLimit: String
    @Published var completionDialogMode: CompletionDialogMode
    @Published var didCopyLink = false
    @Published var isSaving = false
    @Published var showsSourceEditor: Bool
    @Published var sourceLink = ""
    @Published var sourceHeaders = [SourceHeaderDraft()]
    @Published var isPatchingSource = false
    @Published var sourceUpdateMessage: String?
    @Published var errorMessage: String?
    private var copyFeedbackRevision = 0

    init(record: DownloadRecord) {
        showsSourceEditor = record.status == .failed || record.status == .waitingForSourceRefresh
            || record.sourceRefreshReason != nil
        let settings = record.taskSettings ?? DownloadTaskSettings()
        threadCount = settings.threadCount.map(String.init) ?? ""
        speedLimit = settings.speedLimit.map(String.init) ?? ""
        if let show = settings.showCompletionDialog {
            completionDialogMode = show ? .show : .hide
        } else {
            completionDialogMode = .global
        }
    }

    struct SourceHeaderDraft: Identifiable {
        let id = UUID()
        var name = ""
        var value = ""
    }

    func addSourceHeader() {
        guard sourceHeaders.count < 64 else { return }
        sourceHeaders.append(SourceHeaderDraft())
    }

    func removeSourceHeader(id: UUID) {
        sourceHeaders.removeAll { $0.id == id }
        if sourceHeaders.isEmpty {
            sourceHeaders = [SourceHeaderDraft()]
        }
    }

    func clearSourceDraft() {
        sourceLink = ""
        sourceHeaders = [SourceHeaderDraft()]
    }

    func markLinkCopied() {
        copyFeedbackRevision += 1
        let revision = copyFeedbackRevision
        didCopyLink = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.copyFeedbackRevision == revision else { return }
            self.didCopyLink = false
        }
    }
}
