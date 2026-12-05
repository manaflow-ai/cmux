#if os(iOS)
import SwiftUI

/// The tab drawer: the tab's menu as a card that grows out of the tab's chip in the top bar and
/// folds back into it, as Slack's channel menu does (Aziz, 2026-12-04, screen recording: "an
/// expanding on open, collapsing on close drawer"). Measured from that recording's 60 fps frames:
///
/// - It grows from the chip's own frame to a card 8 pt in from both sides, its top where the chip's
///   top was, and is full size about 110 ms after the tap. Closing takes about 270 ms.
/// - Its rows are laid out at the card's width on every frame (not scaled), so while it grows or
///   folds the quick-action titles truncate ("Sear") instead of squashing.
/// - Its content fades and unblurs in over the first frames and out before the card has moved
///   far; the card's surface outlives the content and fades last, over the chip returning.
/// - The header row (close, title, subtitle) stands where the chip stood; under it come the
///   quick actions and the menu's rows, groups set apart by a hairline.
struct PageMenu: View {
    var groups: [[TabsKitMenuItem]]
    /// The header's title and subtitle (the tab's name, where it stands among the tabs).
    var title: String
    var subtitle: String
    /// The chip (or bar capsule) the card grows from and folds into, in screen points.
    var anchor: CGRect
    var screen: CGSize
    var safeLeading: CGFloat = 0
    var safeTrailing: CGFloat = 0
    var topLimit: CGFloat
    /// A top bar's menu drops down from the chip to here (nil: it grows up from a bottom bar).
    var bottomLimit: CGFloat? = nil
    var expanded: Bool
    /// Content fades in and unblurs on its own clock.
    var contentVisible: Bool
    /// The card's surface and border: they fade last on close, over the chip.
    var surfaceVisible: Bool
    var onDismiss: () -> Void
    var onSelect: (TabsKitMenuItem) -> Void

    @Environment(\.tabsKitTheme) private var theme
    @State private var measured: CGFloat?

    private var growsUp: Bool { bottomLimit == nil }
    private var quickCount: Int { DrawerGeometry.quickCount(firstGroup: groups.first?.count ?? 0) }
    private var quick: [TabsKitMenuItem] { Array((groups.first ?? []).prefix(quickCount)) }
    /// The rows under the quick actions, in their groups.
    private var listGroups: [[TabsKitMenuItem]] {
        var rest = groups.filter { !$0.isEmpty }
        if quickCount > 0, !rest.isEmpty { rest[0] = Array(rest[0].dropFirst(quickCount)) }
        return rest.filter { !$0.isEmpty }
    }

    private var headerHeight: CGFloat { max(DrawerGeometry.minHeader, anchor.height) }
    private var quickHeight: CGFloat { quickCount > 0 ? 52 : 0 }

    /// The height the card wants before it is measured: header, quick row and rows.
    private var estimatedHeight: CGFloat {
        let m = theme.metrics
        let lists = listGroups
        let rows = CGFloat(lists.reduce(0) { $0 + $1.count })
        return headerHeight + quickHeight + rows * m.menuRow + CGFloat(max(0, lists.count - 1)) * m.menuGroupGap + 12
    }

    private var geometry: DrawerGeometry {
        .make(anchor: anchor, screen: screen, safeLeading: safeLeading, safeTrailing: safeTrailing,
              contentHeight: measured ?? estimatedHeight, topLimit: topLimit, bottomLimit: bottomLimit)
    }

    var body: some View {
        let full = geometry.frame
        let r = expanded ? full : anchor
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(.rect)
                .onTapGesture(perform: onDismiss)
                .accessibilityHidden(true)
            card(width: r.width, height: r.height, fullHeight: full.height)
                .frame(width: r.width, height: r.height, alignment: .topLeading)
                .background {
                    DrawerShape(progress: expanded ? 1 : 0, finalRadius: theme.metrics.menuRadius)
                        .fill(theme.colors.drawerSurface)
                        .opacity(surfaceVisible ? 1 : 0)
                }
                .overlay {
                    DrawerShape(progress: expanded ? 1 : 0, finalRadius: theme.metrics.menuRadius)
                        .stroke(theme.colors.drawerStroke, lineWidth: 1)
                        .opacity(surfaceVisible ? 1 : 0)
                }
                .clipShape(DrawerShape(progress: expanded ? 1 : 0, finalRadius: theme.metrics.menuRadius))
                .offset(x: r.minX, y: r.minY)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tabs.pageMenu")
    }

    /// The card's content, laid out at `width` on every frame of the morph.
    @ViewBuilder private func card(width: CGFloat, height: CGFloat, fullHeight: CGFloat) -> some View {
        let m = theme.metrics
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                if !growsUp { header }
                if !quick.isEmpty { quickRow }
                ForEach(Array(listGroups.enumerated()), id: \.offset) { index, group in
                    if index > 0 {
                        Rectangle().fill(theme.colors.separator)
                            .frame(height: 0.5)
                            .padding(.horizontal, 16)
                            .frame(height: m.menuGroupGap)
                    }
                    ForEach(group) { item in row(item) }
                }
                if growsUp { header }
            }
            .padding(.bottom, growsUp ? 0 : 12)
            .padding(.top, growsUp ? 12 : 0)
            .frame(width: width, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { measured = $0 }
        }
        .defaultScrollAnchor(growsUp ? .bottom : .top)
        .scrollDisabled(estimatedContentFits(fullHeight))
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: width, height: fullHeight, alignment: growsUp ? .bottom : .top)
        .frame(width: width, height: height, alignment: growsUp ? .bottom : .top)
        .opacity(contentVisible ? 1 : 0)
        .blur(radius: contentVisible ? 0 : 6)
    }

    private func estimatedContentFits(_ height: CGFloat) -> Bool { (measured ?? estimatedHeight) <= height + 0.5 }

    /// Close, then the tab's name and where it stands, where the chip stood.
    private var header: some View {
        HStack(spacing: 0) {
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(theme.colors.label)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.leading, 6)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("tabs.pageMenu.close")
            VStack(alignment: .leading, spacing: 1) {
                Text(title.isEmpty ? "Untitled" : title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.colors.label)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.colors.secondaryLabel)
                        .lineLimit(1)
                }
            }
            .padding(.leading, 4)
            Spacer(minLength: 12)
        }
        .frame(height: headerHeight)
        .accessibilityElement(children: .contain)
    }

    /// Slack's Add, Move, Search: the menu's first rows as three bordered buttons side by side.
    private var quickRow: some View {
        HStack(spacing: 8) {
            ForEach(quick) { item in
                Button { onSelect(item) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.systemImage).font(.system(size: 15))
                        Text(item.title)
                            .font(.system(size: 14, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(!item.isEnabled ? theme.colors.glyphDisabled : (item.isDestructive ? Color.red : theme.colors.label))
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.colors.drawerFill))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(theme.colors.drawerStroke, lineWidth: 1))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!item.isEnabled)
                .accessibilityLabel(item.title)
                .accessibilityIdentifier("tabs.pageMenu.\(item.id)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 12)
        .frame(height: quickHeight, alignment: .top)
    }

    @ViewBuilder private func row(_ item: TabsKitMenuItem) -> some View {
        let m = theme.metrics
        Button { onSelect(item) } label: {
            HStack(spacing: 0) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 18))
                    .frame(width: 30)
                    .padding(.leading, 16)
                Text(item.title)
                    .font(.system(size: 17))
                    .padding(.leading, 12)
                    .lineLimit(1)
                Spacer(minLength: 12)
            }
            .foregroundStyle(!item.isEnabled ? theme.colors.glyphDisabled : (item.isDestructive ? Color.red : theme.colors.label))
            .frame(height: m.menuRow)
            .contentShape(.rect)
        }
        .buttonStyle(DrawerRowStyle(pressed: theme.colors.drawerFill))
        .disabled(!item.isEnabled)
        .accessibilityIdentifier("tabs.pageMenu.\(item.id)")
    }
}

/// A row presses to a faint fill, edge to edge (Slack's rows).
struct DrawerRowStyle: ButtonStyle {
    var pressed: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? pressed : .clear)
    }
}

/// A rounded rect that is a capsule (radius = half the short side) while the card is the chip's
/// size and settles to the card's radius as it opens, and the other way as it folds.
struct DrawerShape: Shape {
    var progress: CGFloat
    var finalRadius: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let capsule = min(rect.width, rect.height) / 2
        let radius = capsule + (min(finalRadius, capsule) - capsule) * max(0, min(1, progress))
        return Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
    }
}

#if DEBUG
/// DEBUG choreography for simulator recordings (the app's `-cmux-mobile-demo` scenes): nothing taps
/// the screen there, so a scene posts `tabMenu` to open the active chip's drawer the way a tap
/// does (`userInfo[openKey] = false` closes it).
public struct TabsKitDemo {
    public init() {}
    public static let tabMenu = Notification.Name("CmuxTabsKit.demo.tabMenu")
    public static let openKey = "open"
}
#endif
#endif
