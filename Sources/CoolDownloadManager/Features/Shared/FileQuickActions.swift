import AppKit
import SwiftUI
import CoolDownloadCore
import CoolFileActions

struct FileQuickActionButton: View {
    let record: DownloadRecord
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject private var actions: FileQuickActionController
    var onOpened: (() -> Void)?
    var onFailure: ((String) -> Void)?

    init(record: DownloadRecord, coordinator: AppCoordinator, onOpened: (() -> Void)? = nil, onFailure: ((String) -> Void)? = nil) {
        self.record = record
        self.coordinator = coordinator
        _actions = ObservedObject(wrappedValue: coordinator.fileActions)
        self.onOpened = onOpened
        self.onFailure = onFailure
    }

    var body: some View {
        if let kind = FileQuickActionKind.detect(record) {
            if let session = actions.session(for: record) {
                FileQuickSessionButton(record: record, session: session, coordinator: coordinator, onFailure: onFailure)
            } else {
                Button(kind.title, systemImage: kind.symbol) {
                    if kind == .archive {
                        coordinator.openQuickArchive(record, onOpened: onOpened, onFailure: onFailure)
                    } else {
                        coordinator.startFileQuickAction(record, onFailure: onFailure)
                    }
                }
            }
        }
    }
}

private struct FileQuickSessionButton: View {
    let record: DownloadRecord
    @ObservedObject var session: FileQuickActionSession
    @ObservedObject var coordinator: AppCoordinator
    let onFailure: ((String) -> Void)?

    var body: some View {
        Button(title, systemImage: symbol) {
            switch session.primaryAction {
            case .progress, .result: coordinator.showFileQuickAction(session, for: record)
            case .install, .retry: coordinator.startFileQuickAction(record, onFailure: onFailure)
            }
        }
    }

    private var title: String {
        switch session.primaryAction {
        case .progress: "查看安装进度"
        case .result: "查看安装结果"
        case .retry: "重试安装"
        case .install: session.kind.title
        }
    }

    private var symbol: String {
        switch session.primaryAction {
        case .progress: "ellipsis.circle"
        case .result: "checkmark.circle"
        case .retry: "arrow.clockwise"
        case .install: session.kind.symbol
        }
    }
}

struct FileQuickActionView: View {
    let record: DownloadRecord
    @ObservedObject var session: FileQuickActionSession
    @ObservedObject var coordinator: AppCoordinator
    let onClose: () -> Void
    @State private var errorMessage: String?
    @State private var failedToOpenResult = false
    @State private var isOpening = false

    private var openTitle: String {
        if isOpening { return "正在打开…" }
        return session.kind == .font ? "查看字体" : "打开应用"
    }

    var body: some View {
        VStack(spacing: 0) {
            NativePageHeader(title: session.kind == .font ? "字体安装" : "应用安装", subtitle: record.name,
                systemImage: session.kind.symbol) {}
            Divider()
            NativePageContent(maxWidth: NativePageLayout.compactContentWidth) {
                VStack(alignment: .leading, spacing: 12) {
                    if let error = session.error {
                        Label {
                            Text(session.message).font(.headline)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                        Text(error).textSelection(.enabled)
                    } else {
                        HStack(spacing: 12) {
                            if session.isRunning, session.prompt == nil { ProgressView().controlSize(.small) }
                            Text(session.message).font(.headline)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let prompt = session.prompt { promptContent(prompt) }
                    if let result = session.result {
                        Text(result.destination.path).foregroundStyle(.secondary).textSelection(.enabled)
                        ForEach(Array(result.warnings.enumerated()), id: \.offset) { _, warning in
                            Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            actionBar
        }
        .frame(minWidth: 640, minHeight: 360)
        .nativeMessageSheet(
            failedToOpenResult ? (session.kind == .font ? "无法查看字体" : "无法打开应用") : "操作未完成",
            subtitle: failedToOpenResult ? session.result?.destination.lastPathComponent : record.name,
            message: $errorMessage,
            reopen: failedToOpenResult ? { openResult() } : nil
        )
    }

    private var actionBar: some View {
        NativePageActionBar {
            if session.kind == .diskImage, !session.isRunning {
                Button("打开镜像", systemImage: "externaldrive") {
                    DownloadFileOpener.open(record) { message in
                        if let message { showSourceError(message) }
                    }
                }
                .disabled(isOpening)
                if session.result != nil {
                    Button("安装其他应用…") {
                        coordinator.startFileQuickAction(record, onFailure: showSourceError)
                    }
                    .disabled(isOpening)
                }
            }
            if !session.isRunning, session.result == nil {
                Button("重试", systemImage: "arrow.clockwise") {
                    coordinator.startFileQuickAction(record, onFailure: showSourceError)
                }
            }
            Spacer()
            if session.isRunning {
                Button(session.isCancelling ? "正在取消…" : "取消安装", role: .cancel) { session.cancel() }
                    .disabled(!session.canCancel)
                    .keyboardShortcut(.cancelAction)
                Button("隐藏窗口", action: onClose)
            } else {
                Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
            }
            if case .replace = session.prompt {
                Button("替换", role: .destructive) { session.answer(.replace) }
                    .buttonStyle(.borderedProminent)
            }
            if session.result != nil {
                Button(openTitle, systemImage: "arrow.up.right.square") { openResult() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isOpening)
                    .help("打开成功后自动关闭此窗口")
            }
        }
    }

    private func showSourceError(_ message: String) {
        failedToOpenResult = false
        errorMessage = message
    }

    private func openResult() {
        guard !isOpening, let result = session.result else { return }
        isOpening = true
        let application = session.kind == .font
            ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.FontBook") : nil
        DownloadFileOpener.openURL(result.destination, application: application) { message in
            isOpening = false
            if let message {
                failedToOpenResult = true
                errorMessage = message
            } else {
                onClose()
            }
        }
    }

    @ViewBuilder
    private func promptContent(_ prompt: FileActionPrompt) -> some View {
        switch prompt {
        case .permission:
            Text("没有权限写入系统“应用程序”目录。请选择安装方式；取消后不会安装，也不会自动更换位置。")
            VStack(alignment: .leading, spacing: 12) {
                Button("管理员授权安装") { session.answer(.authorize) }.buttonStyle(.borderedProminent)
                Button("仅为当前用户安装") { session.answer(.currentUser) }
                Text("当前用户安装位置：~/Applications").font(.caption).foregroundStyle(.secondary)
            }
        case .replace(let destination, let current, let incoming):
            Text("安装位置已存在同名文件。确认后将替换现有版本。")
            NativeSettingsGroup(title: "替换信息") {
                NativeSettingsRow(title: "现有版本", minimumHeight: 40) { Text(current).multilineTextAlignment(.trailing) }
                NativeSettingsRow(title: "安装版本", minimumHeight: 40) { Text(incoming).multilineTextAlignment(.trailing) }
                NativeSettingsRow(title: "安装位置", showsDivider: false, minimumHeight: 40) {
                    Text(destination.path).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                }
            }
        case .applications(let applications):
            Text("镜像内包含多个应用，请选择本次要安装的应用。")
            ForEach(applications, id: \.self) { application in
                Button { session.answer(.application(application)) } label: {
                    Label(application.lastPathComponent, systemImage: "app")
                }
                .help(application.path)
            }
        }
    }
}
