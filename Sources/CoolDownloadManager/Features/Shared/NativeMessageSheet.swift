import SwiftUI

extension View {
    func nativeMessageSheet(
        _ title: String,
        subtitle: String? = nil,
        message: Binding<String?>,
        isNotice: Bool = false,
        reopen: (() -> Void)? = nil
    ) -> some View {
        modifier(NativeMessageSheet(title: title, subtitle: subtitle, message: message, isNotice: isNotice, reopen: reopen))
    }
}

/// Keep keyboard focus and dismissal scoped to the window that started the operation.
private struct NativeMessageSheet: ViewModifier {
    let title: String
    let subtitle: String?
    @Binding var message: String?
    let isNotice: Bool
    let reopen: (() -> Void)?
    private enum Dismissal { case acknowledge, reopen }
    @State private var dismissal: Dismissal?

    func body(content: Content) -> some View {
        let reason = message ?? ""
        let presented = Binding(
            get: { message != nil && dismissal == nil },
            set: { if !$0, dismissal == nil { dismissal = .acknowledge } }
        )
        content.sheet(isPresented: presented, onDismiss: {
            // Clear only the displayed message, after its sheet has detached.
            let shouldReopen = dismissal == .reopen
            if message == reason { message = nil }
            dismissal = nil
            // Opening can fail synchronously. Wait for the old sheet to leave before
            // presenting the next failure or closing the result window on success.
            if shouldReopen { reopen?() }
        }) {
            VStack(spacing: 0) {
                NativePageHeader(
                    title: title,
                    subtitle: subtitle,
                    systemImage: isNotice ? "info.circle.fill" : "exclamationmark.triangle.fill",
                    tint: isNotice ? .accentColor : .orange
                )
                Divider()
                ViewThatFits(in: .vertical) {
                    description(reason)
                    ScrollView { description(reason) }
                }
                .frame(maxHeight: 144)
                .background(DownloadVisualStyle.contentBackground)
                NativePageActionBar {
                    Spacer()
                    if reopen != nil {
                        Button("返回", role: .cancel) { dismissal = .acknowledge }
                            .keyboardShortcut(.cancelAction)
                        Button("重新打开", systemImage: "arrow.clockwise") {
                            dismissal = .reopen
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    } else {
                        Button("确定") { dismissal = .acknowledge }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .onExitCommand { dismissal = .acknowledge }
                    }
                }
            }
            .frame(width: 400)
            .fixedSize(horizontal: false, vertical: true)
            .presentationSizing(.fitted)
        }
    }

    private func description(_ reason: String) -> some View {
        Text(reason)
            .font(.body)
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
    }
}
