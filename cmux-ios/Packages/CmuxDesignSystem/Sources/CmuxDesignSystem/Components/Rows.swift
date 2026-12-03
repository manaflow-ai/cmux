import SwiftUI

/// A list row: a leading view, a title with an optional subtitle, and a trailing view.
///
/// It is the one row shape of the app. Screens compose it instead of drawing their own:
///
/// ```swift
/// ListRow("Build fix", subtitle: "Claude · 2m") { Avatar(name: "B") } trailing: { StatusDot(.working) }
/// ```
public struct ListRow<Leading: View, Trailing: View>: View {
    let title: Text
    let subtitle: Text?
    let subtitleLines: Int
    let leading: Leading
    let trailing: Trailing
    @Environment(\.theme) private var theme

    public init(
        _ title: Text,
        subtitle: Text? = nil,
        subtitleLines: Int = 1,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleLines = subtitleLines
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: theme.metrics.spacing.m) {
            leading
            VStack(alignment: .leading, spacing: theme.metrics.spacing.xxs) {
                title
                    .font(theme.type.rowTitle)
                    .foregroundStyle(theme.colors.label)
                    .lineLimit(1)
                if let subtitle {
                    subtitle
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2)
                        .lineLimit(subtitleLines)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .frame(minHeight: theme.metrics.listRowHeight - 16)
        .contentShape(.rect)
    }
}

extension ListRow where Leading == EmptyView {
    /// A row with only a trailing view. Write the label (`trailing: { ... }`): a bare trailing closure is the leading view.
    @_disfavoredOverload
    public init(_ title: Text, subtitle: Text? = nil, subtitleLines: Int = 1, @ViewBuilder trailing: () -> Trailing) {
        self.init(title, subtitle: subtitle, subtitleLines: subtitleLines, leading: { EmptyView() }, trailing: trailing)
    }
}

extension ListRow where Trailing == EmptyView {
    public init(_ title: Text, subtitle: Text? = nil, subtitleLines: Int = 1, @ViewBuilder leading: () -> Leading) {
        self.init(title, subtitle: subtitle, subtitleLines: subtitleLines, leading: leading, trailing: { EmptyView() })
    }
}

extension ListRow where Leading == EmptyView, Trailing == EmptyView {
    public init(_ title: Text, subtitle: Text? = nil, subtitleLines: Int = 1) {
        self.init(title, subtitle: subtitle, subtitleLines: subtitleLines, leading: { EmptyView() }, trailing: { EmptyView() })
    }
}

/// A settings row's label: a symbol in a fixed frame, so every title in a section starts on one line.
public struct SettingsLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let role: ButtonRole?
    @Environment(\.theme) private var theme

    public init(_ title: LocalizedStringKey, systemImage: String, role: ButtonRole? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.role = role
    }

    public var body: some View {
        let style = role == .destructive ? AnyShapeStyle(theme.colors.dangerText) : AnyShapeStyle(theme.colors.label)
        Label {
            Text(title).font(theme.type.rowTitle).foregroundStyle(style)
        } icon: {
            Image(systemName: systemImage)
                .font(.system(size: theme.metrics.glassSymbol))
                .foregroundStyle(style)
                .frame(width: theme.metrics.settingsIconFrame)
        }
    }
}

/// A row's trailing value in `label2`.
public struct RowValue: View {
    let text: Text
    @Environment(\.theme) private var theme

    public init(_ text: Text) {
        self.text = text
    }

    public init(verbatim: String) {
        self.text = Text(verbatim: verbatim)
    }

    public var body: some View {
        text.font(theme.type.rowTitle).foregroundStyle(theme.colors.label2).lineLimit(1)
    }
}

/// A timestamp or count at a row's trailing edge.
public struct RowMeta: View {
    let text: Text
    @Environment(\.theme) private var theme

    public init(_ text: Text) {
        self.text = text
    }

    public var body: some View {
        text.font(theme.type.meta).foregroundStyle(theme.colors.label2).monospacedDigit().lineLimit(1)
    }
}

/// A filter chip: a capsule that is filled while selected.
public struct Chip: View {
    let title: LocalizedStringKey
    let count: Int?
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.theme) private var theme

    public init(_ title: LocalizedStringKey, count: Int? = nil, isSelected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.count = count
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                if let count, count > 0 {
                    Text(count, format: .number).monospacedDigit().opacity(0.7)
                }
            }
            .font(theme.type.chip)
            .foregroundStyle(isSelected ? AnyShapeStyle(theme.colors.onAccent) : AnyShapeStyle(theme.colors.label))
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .background(isSelected ? AnyShapeStyle(theme.colors.accent) : AnyShapeStyle(theme.colors.fill), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A row of chips that scrolls sideways when it does not fit.
public struct ChipRow<Content: View>: View {
    let content: Content
    @Environment(\.theme) private var theme

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: theme.metrics.spacing.s) { content }
                .padding(.horizontal, theme.metrics.sideMargin)
        }
        .scrollIndicators(.hidden)
    }
}
