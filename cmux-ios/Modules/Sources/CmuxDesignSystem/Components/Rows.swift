import SwiftUI

/// A list row with one text column: `mark` hangs in the leading gutter, `content` starts at the
/// list's text column, `trailing` sits at the far edge.
///
/// Every list row in the app is built on this, so every title, header and separator in a list
/// starts at one x (``ListColumn``). The gutter keeps its width whatever the mark is: a row with
/// no mark (an empty `mark` closure, or a branch that draws nothing) starts its text at the same
/// x as its neighbors.
///
/// Give it the column itself, or the list's kind (`GutterRow(.grouped) { ... }`), which follows
/// the text size without the caller reading it.
public struct GutterRow<Mark: View, Content: View, Trailing: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let kind: ListKind
    let minHeight: CGFloat
    let alignment: VerticalAlignment
    let mark: Mark
    let content: Content
    let trailing: Trailing

    public init(
        column: ListColumn,
        minHeight: CGFloat = Sizing.listRow,
        alignment: VerticalAlignment = .center,
        @ViewBuilder mark: () -> Mark,
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        kind = .fixed(column)
        self.minHeight = minHeight
        self.alignment = alignment
        self.mark = mark()
        self.content = content()
        self.trailing = trailing()
    }

    /// A row in a list of `kind`, its column following the text size. `minHeight` is 0 by
    /// default: a system list sets its rows' height itself (`Sizing.settingsRow` in Settings).
    public init(
        _ kind: ListKind,
        minHeight: CGFloat = 0,
        alignment: VerticalAlignment = .center,
        @ViewBuilder mark: () -> Mark,
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.kind = kind
        self.minHeight = minHeight
        self.alignment = alignment
        self.mark = mark()
        self.content = content()
        self.trailing = trailing()
    }

    public var body: some View {
        let column = kind.column(dynamicTypeSize)
        HStack(alignment: alignment, spacing: 0) {
            // The stack is the gutter: it has the column's width even when `mark` is no view at
            // all (a frame on an empty view is no view either, and the text would slide left).
            // A mark wider than the gutter (a 28 pt avatar in the 22 pt column) stays centered
            // on it, so the text keeps its x.
            ZStack { mark }
                .frame(width: column.mark)
                .padding(.trailing, column.gap)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                // In a system `List`, the separator starts at the text, never under the gutter.
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            trailing
        }
        .frame(minHeight: minHeight)
        .contentShape(.rect)
    }
}

/// Two lines of row text: a semibold title, an optional trailing detail on the title's line (a
/// time), and up to `subtitleLines` of subtitle.
public struct RowText: View {
    let title: String
    let detail: String?
    let subtitle: String?
    let isStrong: Bool
    let subtitleLines: Int
    let detailIsStrong: Bool
    let isDimmed: Bool
    let styledSubtitle: Text?

    /// - Parameters:
    ///   - isStrong: The title is semibold, as every two-line list row's title is. Pass false
    ///     only for a row that is not a list item's first line (a plain value row).
    ///   - detailIsStrong: The detail is drawn in `label` (a row that needs the person).
    ///   - isDimmed: The title is drawn in `label3` and the subtitle at 60% (an offline Mac's row).
    public init(
        title: String,
        detail: String? = nil,
        subtitle: String? = nil,
        isStrong: Bool = true,
        subtitleLines: Int = 1,
        detailIsStrong: Bool = false,
        isDimmed: Bool = false
    ) {
        self.title = title
        self.detail = detail
        self.subtitle = subtitle
        self.isStrong = isStrong
        self.subtitleLines = subtitleLines
        self.detailIsStrong = detailIsStrong
        self.isDimmed = isDimmed
        self.styledSubtitle = nil
    }

    /// A row whose second line carries its own emphasis: a lead-in in `label` before the rest
    /// ("**Claude is waiting** · Refactor transport layer"). The line's base color is `label2`.
    public init(
        title: String,
        detail: String? = nil,
        styledSubtitle: Text,
        subtitleLines: Int = 1,
        detailIsStrong: Bool = false,
        isDimmed: Bool = false
    ) {
        self.title = title
        self.detail = detail
        self.subtitle = nil
        self.isStrong = true
        self.subtitleLines = subtitleLines
        self.detailIsStrong = detailIsStrong
        self.isDimmed = isDimmed
        self.styledSubtitle = styledSubtitle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ListRowMetrics.lineSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Text(title)
                    .font(isStrong ? Typeface.rowTitleStrong : Typeface.rowTitle)
                    .foregroundStyle(isDimmed ? Palette.label3 : Palette.label)
                    .lineLimit(1)
                Spacer(minLength: Spacing.s)
                if let detail {
                    Text(detail)
                        .font(Typeface.meta)
                        .foregroundStyle(detailIsStrong ? Palette.label : Palette.label2)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            if let line = styledSubtitle ?? subtitle.map({ Text($0) }) {
                line
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(Palette.label2)
                    .lineLimit(subtitleLines)
                    .multilineTextAlignment(.leading)
                    .opacity(isDimmed ? 0.6 : 1)
            }
        }
    }
}

/// A plain list's section title, on the list's text column. It is a row that scrolls with the
/// list, not a pinned header (pinned plain headers overlap rows under the glass bar).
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, column.text)
            .padding(.top, ListRowMetrics.headerInsets.top)
            .padding(.bottom, ListRowMetrics.headerInsets.bottom)
            .padding(.trailing, ListRowMetrics.headerInsets.trailing)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A settings row's icon: a 17 pt line symbol in the grouped lists' icon column, both growing
/// with Dynamic Type up to twice their size.
public struct SettingsIcon: View {
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = Sizing.settingsSymbol
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let symbol: String

    public init(_ symbol: String) {
        self.symbol = symbol
    }

    public var body: some View {
        Image(systemName: symbol)
            .font(.system(size: min(size, Sizing.settingsSymbolMax)))
            .frame(width: ListColumn.grouped(dynamicTypeSize).mark)
            // Decoration: the row's title says what the row is. Left readable, VoiceOver says
            // the symbol's name ("gearshape") before the title.
            .accessibilityHidden(true)
    }
}

/// A settings row's label: a monochrome line icon in a fixed column, the title, and an optional
/// trailing value. At accessibility text sizes the value goes under the title, as in iOS
/// Settings, and the title is ``UnbrokenText``, so it never breaks mid-word.
///
/// It sets no height: the list's own row height does (`Sizing.settingsRow`).
public struct SettingsLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    let symbol: String
    let role: ButtonRole?
    let value: String?

    public init(_ title: String, symbol: String, role: ButtonRole? = nil, value: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.role = role
        self.value = value
    }

    public var body: some View {
        let tint = role == .destructive ? Palette.dangerText : Palette.label
        HStack(spacing: ListColumn.groupedGap) {
            SettingsIcon(symbol).foregroundStyle(tint)
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    UnbrokenText(title).foregroundStyle(tint)
                    if let value {
                        Text(value).font(Typeface.rowTitle).foregroundStyle(Palette.label2)
                    }
                }
            } else {
                Text(title).font(Typeface.rowTitle).foregroundStyle(tint)
                if let value {
                    Spacer(minLength: Spacing.s)
                    Text(value).font(Typeface.rowTitle).foregroundStyle(Palette.label2).lineLimit(1)
                }
            }
        }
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
        SettingsLabel(title, symbol: symbol, value: value)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }
}

/// The chevron at the trailing edge of a row that opens something, where the system does not
/// draw one (a `Button` row, a row outside a `List`).
public struct DisclosureChevron: View {
    public init() {}

    public var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: Sizing.disclosureChevron, weight: .semibold))
            .foregroundStyle(Palette.label3)
            .accessibilityHidden(true)
    }
}

/// A glass banner that floats under the toolbar to say one thing about the app's state
/// ("Sample data", "Offline", "Reconnecting…"). Never more than one at a time.
///
/// A 36 pt capsule when it fits on one line; else a wrapped card with the action beside the
/// text, or under it at accessibility text sizes.
public struct StatusBanner: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let symbol: String?
    let text: String
    let showsSpinner: Bool
    let detail: String?
    let actionTitle: String
    let action: (@MainActor () -> Void)?

    /// - Parameters:
    ///   - showsSpinner: A small spinner stands in for the symbol (work under way).
    ///   - detail: A second, smaller line for what to do next.
    ///   - action: The banner's one button, titled `actionTitle`.
    public init(
        _ text: String,
        symbol: String? = nil,
        showsSpinner: Bool = false,
        detail: String? = nil,
        actionTitle: String = RetryButton.defaultTitle,
        action: (@MainActor () -> Void)? = nil
    ) {
        self.text = text
        self.symbol = symbol
        self.showsSpinner = showsSpinner
        self.detail = detail
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        // One line when it fits; a long message or a large text size wraps instead of clipping.
        ViewThatFits(in: .horizontal) {
            if detail == nil { oneLine }
            wrapped
        }
        .font(Typeface.meta.weight(.semibold))
        .foregroundStyle(Palette.label)
        // A banner over the list: readable, never a wall of text.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityElement(children: action != nil ? .contain : .combine)
    }

    private var oneLine: some View {
        HStack(spacing: Spacing.s) {
            leading
            Text(text).lineLimit(1)
            if let action {
                Text(verbatim: "·").accessibilityHidden(true)
                actionButton(action)
            }
        }
        .fixedSize()
        .padding(.horizontal, Sizing.chipPadding)
        .frame(minHeight: Sizing.banner)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.banner, style: .continuous))
    }

    private var wrapped: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                leading
                VStack(alignment: .leading, spacing: 1) {
                    Text(text)
                    if let detail {
                        Text(detail).font(Typeface.meta).foregroundStyle(Palette.label2)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let action, !stacked {
                    Text(verbatim: "·").accessibilityHidden(true)
                    actionButton(action).fixedSize()
                }
            }
            if let action, stacked { actionButton(action) }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .frame(minHeight: Sizing.banner)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.card, style: .continuous))
    }

    @ViewBuilder private var leading: some View {
        if showsSpinner {
            Spinner(.small).accessibilityHidden(true)
        } else if let symbol {
            Image(systemName: symbol).accessibilityHidden(true)
        }
    }

    private func actionButton(_ action: @escaping @MainActor () -> Void) -> some View {
        Button(actionTitle, action: action).buttonStyle(.pressFill)
    }
}

/// A transient message under the top safe area: a glass capsule, an optional symbol, three seconds.
public struct Toast: Sendable, Hashable, Identifiable {
    public let id = UUID()
    public let symbol: String?
    public let text: String

    public init(_ text: String, symbol: String? = nil) {
        self.text = text
        self.symbol = symbol
    }
}

extension View {
    /// Shows `toast` under the top safe area for `Motion.toastDuration`. One at a time; the
    /// newest replaces the one showing. A tap dismisses it.
    public func toast(_ toast: Binding<Toast?>) -> some View {
        overlay(alignment: .top) { ToastHost(toast: toast) }
    }

    /// Switches in a container that takes the neutral app tint would turn white (dark) or black
    /// (light) when on. This pins them to the system's green.
    public func switchTint() -> some View { tint(Palette.success.color) }

    /// The app's neutral control tint (`label`) for a screen or sheet whose toggles are
    /// switches: pickers, links, steppers and checkmarks follow `label`, switches stay green.
    /// Not for menus: their toggles are checkmark items and keep the default style.
    public func neutralControlTint() -> some View {
        tint(Palette.label.color).toggleStyle(GreenSwitchToggleStyle())
    }
}

/// A switch in the `success` green, whatever tint surrounds it.
public struct GreenSwitchToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(Palette.success.color)
    }
}

// Private on purpose: a public modifier that calls `.task(id:)` would be serialized into client
// modules under cross-module optimization and reference an opaque type they do not emit.
private struct ToastHost: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var toast: Toast?

    var body: some View {
        ZStack {
            if let value = toast {
                HStack(spacing: Spacing.s) {
                    if let symbol = value.symbol { Image(systemName: symbol).accessibilityHidden(true) }
                    Text(value.text)
                }
                .font(Typeface.meta.weight(.semibold))
                .foregroundStyle(Palette.label)
                .padding(.horizontal, Sizing.chipPadding)
                .padding(.vertical, Spacing.s)
                .frame(minHeight: Sizing.banner)
                .glassEffect(.regular, in: .capsule)
                .padding(.top, Spacing.s)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: Motion.bannerEntryOffset)))
                .id(value.id)
                .task(id: value.id) {
                    try? await Task.sleep(for: Motion.toastDuration)
                    if toast?.id == value.id { toast = nil }
                }
                .onTapGesture { if toast?.id == value.id { toast = nil } }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityAction(named: "Dismiss") { if toast?.id == value.id { toast = nil } }
            }
        }
        .motion(Motion.snappy, value: toast)
    }
}
