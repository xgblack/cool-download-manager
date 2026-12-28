import SwiftUI

/// Shared structure for secondary pages. Window chrome and glass are owned by
/// the system; these components only establish content hierarchy and spacing.
enum NativePageLayout {
    static let contentWidth: CGFloat = 1_100
    static let compactContentWidth: CGFloat = 760
    static let headerHeight: CGFloat = 56
    static let actionBarHeight: CGFloat = 58
}

/// One navigation affordance for pushed workspace pages, including editors
/// that need to confirm unsaved changes before leaving.
struct NativeBackButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "chevron.left")
        }
        .labelStyle(.iconOnly)
        .help(title)
        .accessibilityLabel(title)
        .keyboardShortcut("[", modifiers: .command)
    }
}

struct NativePageHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let systemImage: String
    let tint: Color
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        tint: Color = .accentColor,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.tint = tint
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline.weight(.semibold))
                    .lineLimit(2)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(minHeight: NativePageLayout.headerHeight)
    }
}

extension NativePageHeader where Trailing == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        tint: Color = .accentColor
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            tint: tint
        ) {
            EmptyView()
        }
    }
}

struct NativePageContent<Content: View>: View {
    let maxWidth: CGFloat
    let spacing: CGFloat
    let insets: EdgeInsets
    @ViewBuilder let content: () -> Content

    init(
        maxWidth: CGFloat = NativePageLayout.contentWidth,
        spacing: CGFloat = 24,
        insets: EdgeInsets = EdgeInsets(top: 26, leading: 30, bottom: 40, trailing: 30),
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.maxWidth = maxWidth
        self.spacing = spacing
        self.insets = insets
        self.content = content
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) {
                content()
            }
            .frame(maxWidth: maxWidth, alignment: .topLeading)
            .padding(insets)
            // Keep the reading column anchored to the leading edge. A centered
            // max-width column makes wide download windows feel empty on the
            // left and separates secondary pages from the list below them.
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollContentBackground(.hidden)
        .background(DownloadVisualStyle.contentBackground)
    }
}

struct NativePageSurface<Content: View>: View {
    let padding: CGFloat
    @ViewBuilder let content: () -> Content

    init(
        padding: CGFloat = 16,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.padding = padding
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(padding)
        .background(DownloadVisualStyle.surface, in: RoundedRectangle(
            cornerRadius: DownloadVisualStyle.surfaceCornerRadius,
            style: .continuous
        ))
        .overlay {
            RoundedRectangle(
                cornerRadius: DownloadVisualStyle.surfaceCornerRadius,
                style: .continuous
            )
            .strokeBorder(DownloadVisualStyle.separator.opacity(0.55), lineWidth: DownloadVisualStyle.hairline)
        }
    }
}

/// Floating and fixed actions share the same control metrics, but own their backgrounds separately.
struct NativePageActionRow<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 10) {
            content()
        }
        .controlSize(.extraLarge)
        .labelStyle(ActionLabelStyle())
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private struct ActionLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 6) {
                // Keep taller symbols like trash and arrow.clockwise from stretching the button.
                configuration.icon
                    .imageScale(.large)
                    .frame(height: 16)
                configuration.title
            }
        }
    }
}

extension View {
    /// Only the buttons carry glass. The scroll view supplies the inset and fades the content beneath.
    func floatingPageActions<Actions: View>(@ViewBuilder _ actions: @escaping () -> Actions) -> some View {
        safeAreaBar(edge: .bottom, spacing: 0) {
            GlassEffectContainer(spacing: 6) {
                NativePageActionRow(content: actions)
                    .buttonBorderShape(.capsule)
                    .buttonStyle(.glass)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .clipped()
    }
}

/// Fixed actions sit beside the scrolling content. Keep the background flat
/// so spacers and status messages never become part of a glass surface.
struct NativePageActionBar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            NativePageActionRow(content: content)
                .frame(maxWidth: .infinity, minHeight: NativePageLayout.actionBarHeight)
        }
        .background(DownloadVisualStyle.contentBackground)
    }
}

struct NativeSidebarHeader: View {
    let title: String
    let count: Int
    let systemImage: String
    let tint: Color

    init(title: String, count: Int, systemImage: String, tint: Color = .accentColor) {
        self.title = title
        self.count = count
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
            Text(title)
                .font(.subheadline.weight(.semibold))
            Spacer(minLength: 8)
            Text("\(count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(DownloadVisualStyle.sidebarBackground.opacity(0.7))
    }
}

struct NativeEmptyState<Action: View>: View {
    let systemImage: String
    let title: String
    let message: String
    @ViewBuilder let action: () -> Action

    init(
        systemImage: String,
        title: String,
        message: String,
        @ViewBuilder action: @escaping () -> Action
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.action = action
    }

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            action()
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
    }
}

extension NativeEmptyState where Action == EmptyView {
    init(systemImage: String, title: String, message: String) {
        self.init(systemImage: systemImage, title: title, message: message) {
            EmptyView()
        }
    }
}
