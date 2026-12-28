import SwiftUI
import CoolDownloadCore

func displayedConnectionLimit(
    for record: DownloadRecord,
    globalLimit: Int,
    perHostSettings: [PerHostSettingsItem]
) -> Int {
    if let taskLimit = record.taskSettings?.threadCount {
        return min(max(1, taskLimit), 64)
    }
    guard let host = URL(string: record.source.link)?.host?.lowercased(), !host.isEmpty else {
        return min(max(1, globalLimit), 64)
    }
    let hostLimit = perHostSettings
        .sorted { lhs, rhs in
            let lhsWildcards = lhs.host.filter { $0 == "*" }.count
            let rhsWildcards = rhs.host.filter { $0 == "*" }.count
            if lhsWildcards != rhsWildcards { return lhsWildcards < rhsWildcards }
            return lhs.host.count > rhs.host.count
        }
        .first { $0.matches(host: host) }?
        .threadCount
    return min(max(1, hostLimit ?? globalLimit), 64)
}

struct RangeOverviewLayout {
    let spacing: CGFloat
    let segmentWidths: [CGFloat]

    var occupiedWidth: CGFloat {
        segmentWidths.reduce(0, +)
            + spacing * CGFloat(max(0, segmentWidths.count - 1))
    }
}

func rangeOverviewLayout(
    totalWidth: CGFloat,
    partLengths: [Int64?],
    preferredSpacing: CGFloat = 1
) -> RangeOverviewLayout {
    guard !partLengths.isEmpty else {
        return RangeOverviewLayout(spacing: 0, segmentWidths: [])
    }

    let width = max(0, totalWidth)
    let gapCount = max(0, partLengths.count - 1)
    let maximumSpacing = width / CGFloat(max(1, partLengths.count * 2 - 1))
    let spacing = gapCount == 0 ? 0 : min(max(0, preferredSpacing), maximumSpacing)
    let availableWidth = max(0, width - spacing * CGFloat(gapCount))

    let hasCompleteRanges = partLengths.allSatisfy { ($0 ?? 0) > 0 }
    let weights = hasCompleteRanges
        ? partLengths.map { CGFloat($0 ?? 1) }
        : Array(repeating: CGFloat(1), count: partLengths.count)
    let totalWeight = weights.reduce(0, +)
    let segmentWidths = weights.map { availableWidth * $0 / totalWeight }

    return RangeOverviewLayout(spacing: spacing, segmentWidths: segmentWidths)
}

/// Native macOS progress surface for one download.
///
/// Aggregate progress stays primary while persisted Range work remains
/// available as optional diagnostics after reopening or resuming a download.
struct DownloadProgressView: View {
    let record: DownloadRecord
    @ObservedObject var store: DownloadListStore
    @ObservedObject var coordinator: AppCoordinator
    let onClose: () -> Void

    @StateObject private var viewState = ProgressViewState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var currentRecord: DownloadRecord {
        store.record(id: record.id) ?? record
    }

    private var currentSpeed: Double? {
        store.speed(
            for: currentRecord.id,
            average: coordinator.store.settings.useAverageSpeed
        )
    }

    private var presentation: DownloadProgressPresentation {
        DownloadProgressPresentation(record: currentRecord)
    }

    private var progress: Double? { presentation.fraction }

    private var remainingText: String? {
        guard let total = currentRecord.totalBytes,
              let speed = currentSpeed,
              speed > 0,
              total > currentRecord.downloadedBytes else {
            return nil
        }
        return formattedDuration(Double(total - currentRecord.downloadedBytes) / speed)
    }

    private var connectionLimit: Int {
        displayedConnectionLimit(
            for: currentRecord,
            globalLimit: coordinator.store.settings.threadCount,
            perHostSettings: coordinator.store.perHostSettings
        )
    }

    private var activeConnectionCount: Int {
        store.activeConnectionCount(for: currentRecord.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            NativePageContent(maxWidth: NativePageLayout.contentWidth, spacing: 18) {
                if DownloadFailureView.isVisible(for: currentRecord.status) {
                    NativePageSurface {
                        DownloadFailureView(record: currentRecord)
                    }
                }
                NativePageSurface {
                    overview
                }
                NativePageSurface {
                    partSection
                }
            }
            actionBar
        }
        .modifier(DownloadPanelSurface())
        .frame(minWidth: 820, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .onChange(of: currentRecord.status) { _, status in
            if status == .completed {
                onClose()
            }
        }
        .onChange(of: store.record(id: record.id) == nil) { _, isRemoved in
            if isRemoved { onClose() }
        }
        .confirmationDialog(
            "停止并删除此下载？",
            isPresented: $viewState.isShowingRemoveConfirmation,
            titleVisibility: .visible
        ) {
            Button("仅删除记录", role: .destructive) {
                removeDownload(removePartialFiles: false)
            }
            Button("删除记录和临时文件", role: .destructive) {
                removeDownload(removePartialFiles: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止“\(currentRecord.name)”的下载。仅删除记录会保留临时文件；同时删除临时文件会将其移到废纸篓。")
        }
        .alert("无法删除下载", isPresented: Binding(
            get: { viewState.errorMessage != nil },
            set: { if !$0 { viewState.errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(viewState.errorMessage ?? "请重试。")
        }
    }

    private var header: some View {
        DownloadPanelHeader(
            title: currentRecord.name,
            subtitle: statusText,
            systemImage: headerIcon,
            tint: DownloadVisualStyle.indicatorTint(for: currentRecord.status)
        ) {
            if let progress {
                Text("\(Int((progress * 100).rounded()))%")
                    .font(DownloadVisualStyle.percentage)
                    .foregroundStyle(headerColor)
                    .fixedSize()
            }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("总体进度")
                    .font(DownloadVisualStyle.sectionTitle)
                Spacer()
                Text(sizeText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let progress {
                DownloadProgressTrack(
                    value: progress,
                    tint: DownloadVisualStyle.indicatorTint(for: currentRecord.status),
                    height: 8
                )
            } else if presentation.isIndeterminate {
                if !reduceMotion {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .accessibilityLabel(presentation.statusMessage)
                }
                Text(presentation.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(presentation.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 0) {
                metric("速度", value: speedText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider().frame(height: 40)
                metric("剩余时间", value: remainingText ?? "--")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 18)
                Divider().frame(height: 40)
                metric(
                    "连接数（当前 / 设置上限）",
                    value: "\(activeConnectionCount) / \(connectionLimit)"
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 18)
                    .help("当前正在执行的 HTTP 数据请求数 / 本任务设置的连接上限；HTTP/2 可能复用底层 TCP 连接")
            }
            .padding(.vertical, 3)

            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: ResumeSupportPresentation.systemImage(currentRecord.supportsResume))
                    .foregroundStyle(ResumeSupportPresentation.tint(currentRecord.supportsResume))
                metric(
                    "断点续传",
                    value: ResumeSupportPresentation.text(currentRecord.supportsResume),
                    valueColor: ResumeSupportPresentation.tint(currentRecord.supportsResume),
                    valueFont: DownloadVisualStyle.numeric
                )
            }

            Text(currentRecord.source.link)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private var partSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Range 工作块")
                    .font(DownloadVisualStyle.sectionTitle)
                Spacer()
                if !currentRecord.parts.isEmpty {
                    Text("已完成 \(completedPartCount) / \(currentRecord.parts.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 1)) {
                        viewState.showsPartDetails.toggle()
                    }
                } label: {
                    Label(
                        viewState.showsPartDetails ? "收起详情" : "展开详情",
                        systemImage: viewState.showsPartDetails ? "chevron.up" : "chevron.down"
                    )
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            if currentRecord.parts.isEmpty {
                Text("暂无 Range 工作块")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
            } else {
                partOverviewBar
                if viewState.showsPartDetails {
                    partTable
                }
            }
        }
    }

    private var partOverviewBar: some View {
        GeometryReader { proxy in
            let layout = rangeOverviewLayout(
                totalWidth: proxy.size.width,
                partLengths: sortedParts.map(\.length)
            )
            HStack(spacing: layout.spacing) {
                ForEach(Array(sortedParts.enumerated()), id: \.element.id) { index, part in
                    PartProgressSegment(
                        part: part,
                        color: partColor(part, isIndicator: true),
                        width: layout.segmentWidths[index]
                    )
                }
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .frame(height: 12)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("各 Range 工作块总体进度")
    }

    @ViewBuilder
    private var partTable: some View {
        if currentRecord.status == .downloading {
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                partTableContent(at: context.date)
            }
        } else {
            partTableContent(at: currentRecord.updatedAt)
        }
    }

    private func partTableContent(at date: Date) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("工作块")
                    .frame(width: 50, alignment: .leading)
                Text("状态")
                    .frame(width: 90, alignment: .leading)
                Text("进度")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("已下载")
                    .frame(width: 100, alignment: .trailing)
                Text("速度")
                    .frame(width: 96, alignment: .trailing)
                Text("范围")
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .trailing)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            ForEach(sortedParts, id: \.id) { part in
                Divider()
                HStack(spacing: 12) {
                    Text("#\(part.id + 1)")
                        .frame(width: 50, alignment: .leading)
                    Label {
                        Text(partStatus(part))
                            .foregroundStyle(partColor(part))
                    } icon: {
                        Image(systemName: partIcon(part))
                            .foregroundStyle(partColor(part, isIndicator: true))
                    }
                        .labelStyle(.titleAndIcon)
                        .symbolRenderingMode(.monochrome)
                        .frame(width: 90, alignment: .leading)
                    DownloadProgressTrack(value: partProgress(part), tint: partColor(part, isIndicator: true))
                        .frame(maxWidth: .infinity)
                    Text(partSizeText(part))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 100, alignment: .trailing)
                    Text(partSpeedText(part, at: date))
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
                        .frame(width: 96, alignment: .trailing)
                    Text(partRangeText(part))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 96, alignment: .trailing)
                        .help(partRangeText(part))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
        }
        .font(.caption)
    }

    private var actionBar: some View {
        NativePageActionBar(usesGlass: true) {
            if requiresSourceRefresh {
                Button("更新来源", systemImage: "link.badge.plus") {
                    coordinator.openDetail(for: currentRecord.id)
                }
            } else {
                switch currentRecord.status {
                case .preparing, .downloading, .retrying:
                    Button("暂停", systemImage: "pause.fill") {
                        store.pause(id: currentRecord.id)
                    }
                case .added, .paused:
                    Button("继续", systemImage: "play.fill") {
                        store.start(id: currentRecord.id)
                    }
                case .failed, .cancelled:
                    Button("重试", systemImage: "arrow.clockwise") {
                        store.retry(id: currentRecord.id)
                    }
                default:
                    EmptyView()
                }
            }

            if currentRecord.status == .failed, !requiresSourceRefresh {
                Button("更新来源", systemImage: "link.badge.plus") {
                    coordinator.openDetail(for: currentRecord.id)
                }
            }

            Button("查看详情", systemImage: "info.circle") {
                coordinator.openDetail(for: currentRecord.id)
            }
            .disabled(store.record(id: currentRecord.id) == nil)

            Spacer()
            Button(viewState.isRemoving ? "正在停止并删除…" : "停止并删除", systemImage: "trash", role: .destructive) {
                viewState.isShowingRemoveConfirmation = true
            }
            .foregroundStyle(.red)
            .disabled(viewState.isRemoving || store.record(id: currentRecord.id) == nil)

            Button("关闭") {
                onClose()
            }
            .keyboardShortcut(.cancelAction)
        }
        .disabled(viewState.isRemoving)
        .controlSize(.large)
    }

    private func removeDownload(removePartialFiles: Bool) {
        guard !viewState.isRemoving, store.record(id: record.id) != nil else { return }
        viewState.isRemoving = true
        viewState.errorMessage = nil
        Task { @MainActor in
            do {
                try await store.remove(id: record.id, removePartialFiles: removePartialFiles)
                onClose()
            } catch {
                viewState.isRemoving = false
                viewState.errorMessage = error.localizedDescription
            }
        }
    }

    private var sortedParts: [DownloadPart] {
        currentRecord.parts.sorted { $0.id < $1.id }
    }

    private var completedPartCount: Int {
        sortedParts.filter { part in
            part.completed || (partProgress(part) >= 1 && part.length != nil)
        }.count
    }

    private func metric(
        _ title: String,
        value: String,
        valueColor: Color = .primary,
        valueFont: Font = DownloadVisualStyle.metric
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(valueFont)
                .foregroundStyle(valueColor)
        }
    }

    private var sizeText: String {
        let downloaded = formattedByteCount(currentRecord.downloadedBytes)
        guard let total = currentRecord.totalBytes else { return downloaded }
        return "\(downloaded) / \(formattedByteCount(total))"
    }

    private var speedText: String {
        guard let currentSpeed, currentSpeed > 0 else { return "--" }
        return "\(speedFormatter.string(fromByteCount: Int64(currentSpeed))) / 秒"
    }

    private var statusText: String {
        switch currentRecord.status {
        case .added: return "已添加"
        case .preparing: return "准备中"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .retrying: return "等待重试"
        case .waitingForSourceRefresh: return "等待更新来源"
        case .completed: return "已完成"
        case .failed: return "下载失败"
        case .cancelled: return "已取消"
        }
    }

    private var headerIcon: String {
        switch currentRecord.status {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .waitingForSourceRefresh: return "link.badge.plus"
        case .retrying: return "clock.arrow.circlepath"
        case .paused, .cancelled: return "pause.circle.fill"
        default: return "arrow.down.circle.fill"
        }
    }

    private var headerColor: Color {
        DownloadVisualStyle.tint(for: currentRecord.status)
    }

    private var requiresSourceRefresh: Bool {
        currentRecord.status == .waitingForSourceRefresh || currentRecord.sourceRefreshReason != nil
    }

    private var byteFormatter: ByteCountFormatter {
        let formatter = ByteCountFormatter()
        formatter.countStyle = coordinator.store.settings.sizeUnit == "DecimalBytes" ? .decimal : .binary
        return formatter
    }

    private var speedFormatter: ByteCountFormatter {
        let formatter = ByteCountFormatter()
        formatter.countStyle = coordinator.store.settings.speedUnit == "DecimalBytes" ? .decimal : .binary
        formatter.allowsNonnumericFormatting = false
        return formatter
    }

    private func formattedDuration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.up)))
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        let remainingSeconds = seconds % 60
        if hours > 0 {
            return "\(hours) 小时 \(minutes) 分钟"
        }
        if minutes > 0 {
            return "\(minutes) 分钟 \(remainingSeconds) 秒"
        }
        return "\(remainingSeconds) 秒"
    }

    private func formattedByteCount(_ byteCount: Int64) -> String {
        ByteCountText.string(fromByteCount: byteCount, formatter: byteFormatter)
    }

    private func partProgress(_ part: DownloadPart) -> Double {
        guard let to = part.to, to >= part.from else {
            return part.completed ? 1 : 0
        }
        let length = max(1, to - part.from + 1)
        return min(1, max(0, Double(part.downloaded) / Double(length)))
    }

    private func partStatus(_ part: DownloadPart) -> String {
        if part.completed || partProgress(part) >= 1 { return "已完成" }
        if currentRecord.status == .paused { return "已暂停" }
        if currentRecord.status == .failed || currentRecord.status == .cancelled { return "已停止" }
        if currentRecord.status == .retrying { return "等待重试" }
        if currentRecord.status == .waitingForSourceRefresh { return "等待来源" }
        if part.downloaded > 0 { return "下载中" }
        return "等待中"
    }

    private func partIcon(_ part: DownloadPart) -> String {
        if part.completed || partProgress(part) >= 1 { return "checkmark.circle.fill" }
        switch currentRecord.status {
        case .failed: return "exclamationmark.triangle.fill"
        case .paused, .cancelled: return "pause.circle.fill"
        case .retrying: return "clock.arrow.circlepath"
        case .waitingForSourceRefresh: return "link.badge.plus"
        default: break
        }
        if part.downloaded > 0 { return "arrow.down.circle.fill" }
        return "circle"
    }

    private func partColor(_ part: DownloadPart, isIndicator: Bool = false) -> Color {
        if part.completed || partProgress(part) >= 1 {
            return isIndicator ? DownloadVisualStyle.indicatorTint(for: .completed) : DownloadVisualStyle.success
        }
        if currentRecord.status == .failed || currentRecord.status == .cancelled { return DownloadVisualStyle.failure }
        if currentRecord.status == .paused || currentRecord.status == .retrying
            || currentRecord.status == .waitingForSourceRefresh {
            return isIndicator ? DownloadVisualStyle.indicatorTint(for: .paused) : DownloadVisualStyle.warning
        }
        if part.downloaded > 0 { return .accentColor }
        return .secondary.opacity(0.45)
    }

    private func partSizeText(_ part: DownloadPart) -> String {
        let downloaded = formattedByteCount(part.downloaded)
        guard let to = part.to, to >= part.from else { return downloaded }
        return "\(downloaded) / \(formattedByteCount(to - part.from + 1))"
    }

    private func partSpeedText(_ part: DownloadPart, at date: Date) -> String {
        guard currentRecord.status == .downloading,
              !part.completed,
              let speed = store.speed(for: currentRecord.id, partID: part.id, at: date) else {
            return "--"
        }
        return "\(speedFormatter.string(fromByteCount: Int64(speed)))/秒"
    }

    private func partRangeText(_ part: DownloadPart) -> String {
        guard let to = part.to else { return "\(part.from)+" }
        return "\(part.from)-\(to)"
    }
}

@MainActor
private final class ProgressViewState: ObservableObject {
    @Published var showsPartDetails = false
    @Published var isShowingRemoveConfirmation = false
    @Published var isRemoving = false
    @Published var errorMessage: String?
}

private struct PartProgressSegment: View {
    let part: DownloadPart
    let color: Color
    let width: CGFloat

    var body: some View {
        GeometryReader { proxy in
            Color.primary.opacity(0.07)
                .overlay(alignment: .leading) {
                    color
                        .frame(width: proxy.size.width * CGFloat(progress))
                }
        }
        .frame(width: width)
        .accessibilityLabel("Range 工作块 \(part.id + 1)，\(Int(progress * 100))%")
    }

    private var progress: Double {
        guard let to = part.to, to >= part.from else { return part.completed ? 1 : 0 }
        return min(1, max(0, Double(part.downloaded) / Double(to - part.from + 1)))
    }
}

private extension DownloadPart {
    var length: Int64? {
        guard let to, to >= from else { return nil }
        return to - from + 1
    }
}
