import AppKit
import SwiftUI
import CoolDownloadCore

struct CompletionView: View {
    let record: DownloadRecord
    @ObservedObject var store: DownloadListStore
    @ObservedObject var coordinator: AppCoordinator
    let onClose: () -> Void
    @State private var openError: String?
    @State private var errorTitle = "无法打开文件"

    private var currentRecord: DownloadRecord {
        store.record(id: record.id) ?? record
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            NativePageContent(maxWidth: NativePageLayout.compactContentWidth) {
                NativeSettingsGroup(title: "下载信息") {
                    NativeSettingsRow(title: "文件大小") {
                        Text(sizeText)
                            .monospacedDigit()
                    }
                    NativeSettingsRow(title: "保存位置", showsDivider: false) {
                        Text(currentRecord.destinationURL.path)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 280, alignment: .trailing)
                    }
                }
            }
            actionBar
        }
        .nativeMessageSheet(errorTitle, subtitle: currentRecord.name, message: $openError)
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
    }

    private var header: some View {
        NativePageHeader(
            title: "下载完成",
            subtitle: currentRecord.name,
            systemImage: "checkmark.circle.fill",
            tint: .green
        ) {
            fileIcon
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .help(currentRecord.name)
        }
    }

    private var actionBar: some View {
        NativePageActionBar {
            Button("重新下载", systemImage: "arrow.clockwise") {
                store.redownload(id: currentRecord.id)
                onClose()
            }
            .disabled(currentRecord.status != .completed)

            Spacer()

            Button("完成") {
                onClose()
            }
            .keyboardShortcut(.cancelAction)

            Menu("更多操作", systemImage: "ellipsis.circle") {
                if FileQuickActionKind.detect(currentRecord) == .font {
                    Button("使用字体册打开", systemImage: "textformat") {
                        let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.FontBook")
                        DownloadFileOpener.openURL(currentRecord.destinationURL, application: application, completion: didOpen)
                    }
                }
                Button("打开文件", systemImage: "arrow.up.right.square") {
                    DownloadFileOpener.open(currentRecord, completion: didOpen)
                }
                Button("显示位置", systemImage: "folder") {
                    coordinator.revealFile(currentRecord)
                    onClose()
                }
                OpenWithMenu(record: currentRecord, coordinator: coordinator, onFailure: { didOpen($0) }, onOpened: onClose)
            }
            .disabled(currentRecord.status != .completed)

            if let kind = FileQuickActionKind.detect(currentRecord) {
                FileQuickActionButton(record: currentRecord, coordinator: coordinator, onOpened: onClose) { message in
                    errorTitle = kind == .archive ? "无法打开压缩包" : "无法开始安装"
                    openError = message
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("打开文件", systemImage: "arrow.up.right.square") {
                    DownloadFileOpener.open(currentRecord, completion: didOpen)
                }
                .buttonStyle(.borderedProminent)
                .disabled(currentRecord.status != .completed)
            }
        }
    }

    private func didOpen(_ message: String?) {
        guard let message else { onClose(); return }
        errorTitle = "无法打开文件"
        openError = message
    }

    private var fileIcon: some View {
        let image = NSWorkspace.shared.icon(forFile: currentRecord.destinationURL.path)
        return Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .accessibilityHidden(true)
    }

    private var sizeText: String {
        let byteCount = currentRecord.totalBytes ?? currentRecord.downloadedBytes
        let formatter = ByteCountFormatter()
        formatter.countStyle = coordinator.store.settings.sizeUnit == "DecimalBytes" ? .decimal : .binary
        return ByteCountText.string(fromByteCount: byteCount, formatter: formatter)
    }

}
