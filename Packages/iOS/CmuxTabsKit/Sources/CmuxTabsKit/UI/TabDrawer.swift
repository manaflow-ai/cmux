#if os(iOS)
import SwiftUI

/// The active tab's menu as a drawer that opens out of its chip in the top bar (Aziz, 2026-12-04:
/// "an expanding on open / collapsing on close drawer like Slack for our tab menus"). The chip's
/// glass capsule is the drawer's own shape: it grows from the chip's frame to a card nearly as wide
/// as the screen, the chip's glyph and title slide to the card's header beside a close button, and
/// the rows come in under them; closing runs it back into the chip. The card is laid out at its
/// width of the moment, so its buttons widen with it, and is clipped to its height.
///
/// Under the header: the menu's quick buttons (`TabsKitMenuItem.quickTitle`), a row of equal tiles,
/// a glyph over a word each; then the menu's groups, a hairline between two. The rows are the body
/// text style at the person's text size, up to the first accessibility size (larger, four tiles no
/// longer hold their words), with a glyph column that grows with the text, and a count at the
/// trailing edge where a row has one. The type is the system's sans serif whatever the page's own
/// design is (never a serif; Aziz, 2026-11-18). The card is light or dark as the bar it opens out of
/// is over the page (`TabsKitTab.glassScheme`): over a black terminal in light mode it is the bar's
/// dark glass with white rows, not a grey card with black ones.
struct TabDrawer: View {
    var tab: TabsKitTab?
    var groups: [[TabsKitMenuItem]]
    /// The chip's capsule the drawer opens from, in the screen's coordinates.
    var chip: CGRect
    var screen: CGSize
    /// The lowest the card may reach.
    var bottomLimit: CGFloat
    var expanded: Bool
    /// The rows, the close button and the subtitle: they fade in after the card starts to grow.
    var contentVisible: Bool
    var onDismiss: () -> Void
    var onSelect: (TabsKitMenuItem) -> Void

    @Environment(\.tabsKitTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var measured: CGFloat?
    /// A row's least height, its glyph column and a tile's height: with the text's size.
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 44
    @ScaledMetric(relativeTo: .body) private var glyphColumn: CGFloat = 30
    @ScaledMetric(relativeTo: .caption) private var tileHeight: CGFloat = 58

    private static let header: CGFloat = 52
    private static let close: CGFloat = 44
    private static let groupGap: CGFloat = 17
    /// The card's side padding for the tiles, and a row's highlight's.
    private static let inset: CGFloat = 12
    private static let rowInset: CGFloat = 6
    private static let tileGap: CGFloat = 8
    /// Under the tiles, before the first row.
    private static let tileSpace: CGFloat = 10
    /// The largest text size the drawer follows.
    static let largestType = DynamicTypeSize.accessibility1

    private var split: (quick: [TabsKitMenuItem], rows: [[TabsKitMenuItem]]) {
        TabDrawerLayout.split(groups, isQuick: { $0.quickTitle != nil }, id: \.id)
    }

    private var title: String { tab.map { $0.title.isEmpty ? "Untitled" : $0.title } ?? "" }
    /// The line under the title: a page's host, a terminal's directory; none when it says the same.
    private var subtitle: String {
        let text: String = switch tab?.address {
        case .title(_, let subtitle, _): subtitle
        case .url(let display, _, _): display
        default: ""
        }
        return text == title ? "" : text
    }

    private func estimate(_ s: (quick: [TabsKitMenuItem], rows: [[TabsKitMenuItem]])) -> CGFloat {
        let rows = CGFloat(s.rows.reduce(0) { $0 + $1.count })
        return Self.header + (s.quick.isEmpty ? 0 : tileHeight + Self.tileSpace)
            + rows * rowHeight + CGFloat(max(0, s.rows.count - 1)) * Self.groupGap + 8
    }

    var body: some View {
        let s = split
        let layout = TabDrawerLayout(chip: chip, size: screen, bottomLimit: bottomLimit, contentHeight: measured ?? estimate(s))
        let r = layout.frame(expanded: expanded)
        let shape = RoundedRectangle(cornerRadius: expanded ? TabDrawerLayout.radius : chip.height / 2, style: .continuous)
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(.rect)
                .onTapGesture(perform: onDismiss)
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                header(width: r.width)
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        if !s.quick.isEmpty { quickRow(s.quick) }
                        // A menu's rows, a few dozen at most, all measured for the card's height.
                        // visible-only: a tab's menu, bounded by its builder (under 60 rows); the card's height is its rows' sum
                        ForEach(Array(s.rows.enumerated()), id: \.element.first?.id) { index, group in
                            if index > 0 {
                                // From the rows' glyphs to their trailing edge, as the rows' own inset.
                                Rectangle().fill(theme.colors.separator)
                                    .frame(height: 0.5)
                                    .padding(.horizontal, Self.rowInset + 10)
                                    .frame(height: Self.groupGap)
                            }
                            // visible-only: the same bounded menu rows
                            ForEach(group) { item in row(item) }
                        }
                    }
                    .padding(.bottom, 8)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { measured = Self.header + $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .opacity(contentVisible ? 1 : 0)
                .blur(radius: contentVisible ? 0 : 6)
            }
            .frame(width: r.width, height: r.height, alignment: .top)
            // The system's sans serif at the person's text size, whatever the page under it uses.
            .fontDesign(.default)
            .dynamicTypeSize(...Self.largestType)
            .clipShape(shape)
            .glassEffect(.regular, in: shape)
            .overlay { shape.strokeBorder(theme.colors.label.opacity(expanded ? 0.12 : 0), lineWidth: 0.5) }
            // The card takes the touches on it: a tap between two rows closes nothing.
            .contentShape(shape)
            .onTapGesture {}
            .offset(x: r.minX, y: r.minY)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("tabs.tabDrawer")
            .accessibilityAddTraits(.isModal)
            // The bar's own light or dark over this page, for the glass and everything on it.
            .environment(\.colorScheme, tab?.glassScheme(in: colorScheme) ?? colorScheme)
        }
    }

    // MARK: Header

    /// The chip's glyph and title where the chip had them while closed, and beside the close
    /// button, over the subtitle, once open.
    @ViewBuilder private func header(width: CGFloat) -> some View {
        let m = theme.metrics
        let hasSubtitle = !subtitle.isEmpty
        ZStack(alignment: .leading) {
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.colors.label)
                    .frame(width: Self.close, height: Self.close)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.leading, 4)
            .opacity(contentVisible ? 1 : 0)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("tabs.tabDrawer.close")

            HStack(spacing: m.stripChipIconGap) {
                if let tab {
                    Image(systemName: tab.systemImage)
                        .font(.system(size: m.stripChipFont - 1, weight: .medium))
                        .opacity(0.75)
                }
                Text(title)
                    .font(.system(size: m.stripChipFont, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(theme.colors.label)
            .offset(y: expanded && hasSubtitle ? -8 : 0)
            .overlay(alignment: .leading) {
                if hasSubtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.colors.secondaryLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .fixedSize()
                        .frame(maxWidth: max(0, width - Self.close - 4 - Self.inset), alignment: .leading)
                        .offset(y: 9)
                        .opacity(contentVisible ? 1 : 0)
                }
            }
            .padding(.leading, expanded ? Self.close + 4 : m.stripChipPadding)
            .padding(.trailing, expanded ? Self.inset : m.stripChipPadding)
            // Closed, the label sits where the strip's chip has it: centered in the capsule (a chip
            // is a little wider than its label), not against its leading edge, so nothing shifts
            // when the strip's chip takes over at the end of the close.
            .frame(width: width, alignment: expanded ? .leading : .center)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
        .frame(width: width, height: expanded ? Self.header : chip.height, alignment: .leading)
    }

    // MARK: Rows

    /// The quick buttons: equal tiles, a glyph over a word each.
    @ViewBuilder private func quickRow(_ items: [TabsKitMenuItem]) -> some View {
        HStack(spacing: Self.tileGap) {
            ForEach(items) { item in
                Button {
                    onSelect(item)
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: item.systemImage)
                            .font(.body.weight(.medium))
                            .frame(height: 22)
                        Text(item.quickTitle ?? item.title)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(tint(item))
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity)
                    .frame(height: tileHeight)
                    .background(theme.colors.label.opacity(0.06), in: .rect(cornerRadius: 14, style: .continuous))
                    .contentShape(.rect)
                }
                .buttonStyle(TabDrawerPressStyle(radius: 14))
                .disabled(!item.isEnabled)
                // The row's whole title for VoiceOver, not the tile's word ("Find in Chat…", not "Find").
                .accessibilityLabel(item.title)
                .accessibilityIdentifier("tabs.tabMenu.\(item.id)")
            }
        }
        .padding(.horizontal, Self.inset)
        .padding(.bottom, Self.tileSpace)
    }

    @ViewBuilder private func row(_ item: TabsKitMenuItem) -> some View {
        Button {
            onSelect(item)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.systemImage)
                    .font(.body)
                    .frame(width: glyphColumn)
                Text(item.title)
                    .font(.body)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if let detail = item.detail {
                    Text(detail)
                        .font(.body.monospacedDigit())
                        .foregroundStyle(item.isEnabled ? theme.colors.secondaryLabel : theme.colors.glyphDisabled)
                }
            }
            .foregroundStyle(tint(item))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: rowHeight)
            .contentShape(.rect)
        }
        .buttonStyle(TabDrawerPressStyle(radius: 12))
        .padding(.horizontal, Self.rowInset)
        .disabled(!item.isEnabled)
        .accessibilityIdentifier("tabs.tabMenu.\(item.id)")
    }

    private func tint(_ item: TabsKitMenuItem) -> Color {
        !item.isEnabled ? theme.colors.glyphDisabled : (item.isDestructive ? Color.red : theme.colors.label)
    }
}

/// A drawer row under the finger: a rounded highlight, as the drawer's selected row.
private struct TabDrawerPressStyle: ButtonStyle {
    var radius: CGFloat
    @Environment(\.tabsKitTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(theme.colors.label.opacity(configuration.isPressed ? 0.1 : 0), in: .rect(cornerRadius: radius, style: .continuous))
    }
}
#endif
