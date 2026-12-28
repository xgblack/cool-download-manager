import SwiftUI

struct SidebarUpdateButton: View {
    @ObservedObject var controller: AppUpdateController
    @State private var showsDetails = false

    var body: some View {
        if let title = controller.state.sidebarTitle {
            Button {
                if controller.state.isWorking { showsDetails = true }
                else { controller.performAction() }
            } label: {
                HStack(spacing: 6) {
                    if controller.state.isWorking {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: controller.state.systemImage)
                    }
                    Text(title).lineLimit(1)
                }
                .font(.system(size: 12, weight: .medium))
                // Keep the hit targets stable as the update changes stages.
                .frame(width: 104)
                .frame(maxHeight: .infinity)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(controller.helpText)
            .accessibilityLabel(title)
            .accessibilityIdentifier("app-update-action")
            .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(controller.state.title ?? "应用更新").font(.headline)
                    Text(controller.helpText).font(.callout).foregroundStyle(.secondary)
                    if let progress = controller.progress {
                        ProgressView(value: progress)
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                    }
                    if controller.canCancel {
                        Button("取消下载") { controller.cancel(); showsDetails = false }
                    }
                }
                .padding(18)
                .frame(width: 250)
            }
        }
    }
}
