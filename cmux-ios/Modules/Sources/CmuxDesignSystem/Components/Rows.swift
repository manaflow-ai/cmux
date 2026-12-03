import SwiftUI

/// A list row with one text column: `mark` hangs in the leading gutter, `content` starts at the
/// list's text column, `trailing` sits at the far edge.
///
/// Every list row in the app is built on this, so every title, header and separator in a list
/// starts at one x (``ListColumn``).
public struct GutterRow<Mark: View, Content: View, Trailing: View>: View {
    let column: ListColumn
    let minHeight: CGFloat
    let mark: Mark
    let content: Content
    let trailing: Trailing

    public init(
        column: ListColumn,
        minHeight: CGFloat = Sizing.listRow,
        @ViewBuilder mark: () -> Mark,
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.column = column
        self.minHeight = minHeight
        self.mark = mark()
        self.content = content()
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 0) {
            mark.frame(width: column.mark, alignment: .center)
            Color.clear.frame(width: column.gap, height: 1)
            content.frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .frame(minHeight: minHeight)
        .contentShape(.rect)
    }
}

/// Two lines of row text: a title (stronger when the row is unread or needs the person), an
/// optional trailing detail on the title's line (a time), and up to `subtitleLines` of subtitle.
public struct RowText: View {
    let title: String
    let detail: String?
    let subtitle: String?
    let isStrong: Bool
    let subtitleLines: Int

    public init(title: String, detail: String? = nil, subtitle: String? = nil, isStrong: Bool = false, subtitleLines: Int = 1) {
        self.title = title
        self.detail = detail
        self.subtitle = subtitle
        self.isStrong = isStrong
        self.subtitleLines = subtitleLines
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Text(title)
                    .font(isStrong ? Typeface.rowTitleStrong : Typeface.rowTitle)
                    .foregroundStyle(Palette.label)
                    .lineLimit(1)
                Spacer(minLength: Spacing.s)
                if let detail {
                    Text(detail)
                        .font(Typeface.meta)
                        .foregroundStyle(Palette.label2)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            if let subtitle {
                Text(subtitle)
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(Palette.label2)
                    .lineLimit(subtitleLines)
                    .multilineTextAlignment(.leading)
            }
        }
    }
}

/// A plain list's section header, on the list's text column.
public struct ListSectionHeader: View {
    let title: String
    let column: ListColumn

    public init(_ title: String, column: ListColumn) {
        self.title = title
        self.column = column
    }

    public var body: some View {
        Text(title)
            .font(Typeface.sectionHeader)
            .foregroundStyle(Palette.label2)
            .textCase(nil)
            .padding(.leading, column.text)
            .padding(.vertical, Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A settings row's label: a monochrome line icon in a fixed column, then the title.
public struct SettingsLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    let symbol: String
    let role: ButtonRole?

    public init(_ title: String, symbol: String, role: ButtonRole? = nil) {
        self.title = title
        self.symbol = symbol
        self.role = role
    }

    public var body: some View {
        let column = ListColumn.grouped(dynamicTypeSize)
        let tint = role == .destructive ? Palette.dangerText : Palette.label
        HStack(spacing: column.gap) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: column.mark)
                .accessibilityHidden(true)
            Text(title).font(Typeface.rowTitle).foregroundStyle(tint)
        }
        .frame(minHeight: Sizing.settingsRow - 22)
    }
}

/// A settings row that shows a value at its trailing edge.
public struct SettingsValueRow: View {
    let title: String
    let symbol: String
    let value: String

    public init(_ title: String, symbol: String, value: String) {
        self.title = title
        self.symbol = symbol
        self.value = value
    }

    public var body: some View {
        HStack(spacing: Spacing.s) {
            SettingsLabel(title, symbol: symbol)
            Spacer(minLength: Spacing.s)
            Text(value)
                .font(Typeface.rowTitle)
                .foregroundStyle(Palette.label2)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A glass capsule that floats under the toolbar to say one thing about the app's state
/// ("Sample data", "You're offline"). Never more than one at a time.
public struct StatusBanner: View {
    let symbol: String?
    let text: String

    public init(_ text: String, symbol: String? = nil) {
        self.text = text
        self.symbol = symbol
    }

    public var body: some View {
        HStack(spacing: Spacing.s) {
            if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
            Text(text)
        }
        .font(Typeface.meta.weight(.semibold))
        .foregroundStyle(Palette.label)
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// Switches in a container that takes the neutral app tint would turn white (dark) or black
    /// (light) when on. This pins them to the system's green.
    public func switchTint() -> some View { tint(Palette.success.color) }
}
