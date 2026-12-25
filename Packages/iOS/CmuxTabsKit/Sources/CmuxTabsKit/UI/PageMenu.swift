#if os(iOS)
import SwiftUI

/// The page menu: one glass panel, 250 pt wide, left-aligned with the
/// capsule, that grows out of the menu button like a droplet.
struct PageMenu: View {
    var groups: [[TabsKitMenuItem]]
    /// The menu button frame (start of the morph) and the capsule frame.
    var origin: CGRect
    var capsule: CGRect
    var topLimit: CGFloat
    /// A top bar's menu drops down from the capsule to here (nil: it grows up from a bottom bar).
    var bottomLimit: CGFloat? = nil
    var expanded: Bool
    /// Content fades in over 80-200 ms and unblurs, on its own clock.
    var contentVisible: Bool
    var onDismiss: () -> Void
    var onSelect: (TabsKitMenuItem) -> Void

    @Environment(\.tabsKitTheme) private var theme
    @State private var measured: CGFloat?
    /// The open submenu (a row with `children`): its rows stand in the menu's place under a back
    /// row, as a system menu's submenu does. Nil: the menu's own rows.
    @State private var submenu: TabsKitMenuItem?
    /// A submenu just opened or closed: the panel's next height change follows on the menu's spring.
    @State private var resizes = false

    /// The rows on show: the menu's, or the open submenu's under its back row.
    private var shown: [[TabsKitMenuItem]] {
        guard let submenu else { return groups }
        return [[Self.backRow(submenu)]] + submenu.children
    }

    private var contentHeight: CGFloat {
        if let measured { return measured }
        let m = theme.metrics
        let shown = shown
        let rows = CGFloat(shown.reduce(0) { $0 + $1.count })
        return rows * m.menuRow + CGFloat(max(0, shown.count - 1)) * m.menuGroupGap + 20
    }

    static let backID = "tabs.pageMenu.back"
    /// Room between a grown-up menu's bottom and the capsule it grew from.
    static let gapAboveCapsule: CGFloat = 8

    /// The submenu's first row: its title, and the way back to the menu.
    static func backRow(_ submenu: TabsKitMenuItem) -> TabsKitMenuItem {
        TabsKitMenuItem(id: backID, title: submenu.title, systemImage: "chevron.left") {}
    }

    /// A row's tap: a submenu opens in place; any other row is the caller's.
    private func select(_ item: TabsKitMenuItem) {
        if item.id == Self.backID { return show(nil) }
        if !item.children.isEmpty { return show(item) }
        onSelect(item)
    }

    private func show(_ next: TabsKitMenuItem?) {
        resizes = true
        withAnimation(theme.motion.resolve(theme.motion.menu)) { submenu = next }
    }

    /// The capsule a menu opened from a page's own row (`TabsKitContentContext.openPageMenu`)
    /// grows from: `anchor`, moved left when the menu would run past the screen's trailing edge
    /// (a row's capsule can start further right than the bar's), keeping 8 pt from either edge,
    /// measured inside the screen's side safe-area insets.
    static func capsule(from anchor: CGRect, screenWidth: CGFloat, menuWidth: CGFloat,
                        safeLeading: CGFloat = 0, safeTrailing: CGFloat = 0) -> CGRect {
        var r = anchor
        r.origin.x = max(safeLeading + 8, min(anchor.minX, screenWidth - safeTrailing - menuWidth - 8))
        return r
    }

    /// The open menu's frame: it drops down from a top bar's capsule (to `bottomLimit`) or
    /// grows up from a bottom bar's (to `topLimit`).
    private var fullFrame: CGRect {
        let width = theme.metrics.menuWidth
        if let bottomLimit {
            let top = capsule.minY + 1
            return CGRect(x: capsule.minX, y: top, width: width, height: max(1, min(contentHeight, bottomLimit - top)))
        }
        // Above the capsule it grew from, never over it: the row's ≡, address and ⟳ stay in sight
        // (the menu had covered the page's bottom row; Aziz, 2026-12-13).
        let bottom = capsule.minY - Self.gapAboveCapsule
        let height = max(1, min(contentHeight, bottom - topLimit))
        return CGRect(x: capsule.minX, y: bottom - height, width: width, height: height)
    }

    var body: some View {
        let m = theme.metrics
        let full = fullFrame
        let height = full.height
        let r = expanded ? full : origin
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(.rect)
                .onTapGesture(perform: onDismiss)
                .accessibilityHidden(true)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { index, group in
                        if index > 0 {
                            Rectangle().fill(theme.colors.separator)
                                .frame(height: 0.5)
                                .padding(.leading, 20).padding(.trailing, 10)
                                .frame(height: m.menuGroupGap)
                        }
                        ForEach(group) { item in row(item) }
                    }
                }
                .padding(.vertical, 10)
                .frame(width: m.menuWidth, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    guard resizes, measured != nil else { measured = height; return }
                    resizes = false
                    withAnimation(theme.motion.resolve(theme.motion.menu)) { measured = height }
                }
            }
            // A submenu starts at its top, and its rows come in as a new list.
            .id(submenu?.id ?? "")
            // The menu stays mounted while shut: only an open one is the list.
            .accessibilityIdentifier(expanded ? "tabs.pageMenu.list" : "tabs.pageMenu.shut")
            .accessibilityValue(submenu?.title ?? "")
            .scrollDisabled(contentHeight <= height)
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: m.menuWidth, height: height, alignment: .top)
            .opacity(contentVisible ? 1 : 0)
            .blur(radius: contentVisible ? 0 : 8)
            // The rows scale with the droplet (they are lensed, not clipped).
            .scaleEffect(x: r.width / full.width, y: r.height / full.height, anchor: .topLeading)
            .frame(width: r.width, height: r.height, alignment: .topLeading)
            .clipShape(DropletShape(progress: expanded ? 1 : 0, finalRadius: m.menuRadius))
            .cmuxTabsGlassEffect(.regular.interactive(), in: DropletShape(progress: expanded ? 1 : 0, finalRadius: m.menuRadius))
            .offset(x: r.minX, y: r.minY)
        }
        // Each opening starts on the menu's own rows (its content is hidden as it opens).
        .onChange(of: expanded) { _, open in
            guard open, submenu != nil else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { submenu = nil }
        }
    }

    @ViewBuilder private func row(_ item: TabsKitMenuItem) -> some View {
        let m = theme.metrics
        let back = item.id == Self.backID
        Button {
            select(item)
        } label: {
            HStack(spacing: 0) {
                Image(tabsSymbol: item.systemImage)
                    .font(.system(size: back ? 16 : 18, weight: back ? .semibold : .regular))
                    .frame(width: 30)
                    .padding(.leading, 18)
                // One line a row, as a system menu's: a long title shrinks a little, then truncates.
                Text(item.title)
                    .font(.system(size: 17, weight: back ? .semibold : .regular))
                    .padding(.leading, 10)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .truncationMode(.tail)
                Spacer(minLength: 12)
                // A submenu's row: its rows open in the menu's place.
                if !item.children.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.colors.secondaryLabel)
                        .padding(.trailing, 18)
                }
            }
            .foregroundStyle(!item.isEnabled ? theme.colors.glyphDisabled : (item.isDestructive ? Color.red : theme.colors.label))
            .padding(.vertical, 10)
            .frame(width: m.menuWidth, alignment: .leading)
            .frame(minHeight: m.menuRow)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .accessibilityIdentifier("tabs.pageMenu.\(item.id)")
        .accessibilityLabel(back ? Text("Back to \(item.title)") : Text(item.accessibilityLabel ?? item.title))
        .accessibilityHint(item.children.isEmpty ? Text("") : Text("Opens a submenu"))
    }
}

/// Rounded rect that stays a capsule (radius = half the short side) while
/// the droplet grows and only settles to the panel radius near the end.
struct DropletShape: Shape {
    var progress: CGFloat
    var finalRadius: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let capsule = min(rect.width, rect.height) / 2
        let t = max(0, min(1, (progress - 0.6) / 0.4))
        let radius = capsule + (min(finalRadius, capsule) - capsule) * t * t * (3 - 2 * t)
        return Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
    }
}
#endif
