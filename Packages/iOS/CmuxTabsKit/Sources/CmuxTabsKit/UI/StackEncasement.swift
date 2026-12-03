#if os(iOS)
import SwiftUI
import UIKit

/// The outline of a stack's encasement: its rows (`StackOutlineRects`) as
/// rounded rects joined by bridges across the row gap, with the inner
/// corners where rows meet rounded too, so a stack spanning rows reads as
/// one liquid shape (the drawing's L around the first three cards).
/// Animatable: while a stack opens or folds, the rows are interpolated and
/// the outline is rebuilt every frame from them.
struct StackOutlineShape: Shape {
    var rects: StackOutlineRects
    /// Convex corner radius.
    var radius: CGFloat
    /// Concave (inner) corner radius.
    var innerRadius: CGFloat
    /// Widest gap between rows that is bridged.
    var maxGap: CGFloat
    /// Variant C: a folder tab grows from the first row's top leading edge.
    var folderTab = false

    var animatableData: AnimatablePair<CGRect.AnimatableData, AnimatablePair<CGRect.AnimatableData, CGRect.AnimatableData>> {
        get { AnimatablePair(rects.a.animatableData, AnimatablePair(rects.b.animatableData, rects.c.animatableData)) }
        set {
            rects.a.animatableData = newValue.first
            rects.b.animatableData = newValue.second.first
            rects.c.animatableData = newValue.second.second
        }
    }

    func path(in _: CGRect) -> Path {
        Path(Self.outline(rects, radius: radius, innerRadius: innerRadius, maxGap: maxGap, folderTab: folderTab))
    }

    // perf-hot: three rounded rects and at most three bridges, a few CGPath boolean ops per stack per frame while it morphs
    static func outline(_ rects: StackOutlineRects, radius: CGFloat, innerRadius: CGFloat, maxGap: CGFloat, folderTab: Bool = false) -> CGPath {
        let (rows, bridges) = rects.pieces(maxGap: maxGap, overlap: radius)
        var shape: CGPath?
        for r in rows where r.width > 0.5 && r.height > 0.5 {
            let rr = min(radius, r.width / 2, r.height / 2)
            let piece = CGPath(roundedRect: r, cornerWidth: rr, cornerHeight: rr, transform: nil)
            shape = shape.map { $0.union(piece) } ?? piece
        }
        for r in bridges {
            let piece = CGPath(rect: r, transform: nil)
            shape = shape.map { $0.union(piece) } ?? piece
        }
        if folderTab {
            // Reaches down into the row, so only its top corners show.
            let t = StackControlMetrics.folderTabRect(above: rects.a)
            let tab = CGRect(x: t.minX, y: t.minY, width: t.width, height: t.height + StackControlMetrics.folderTabRadius)
            let piece = CGPath(roundedRect: tab, cornerWidth: StackControlMetrics.folderTabRadius,
                               cornerHeight: StackControlMetrics.folderTabRadius, transform: nil)
            shape = shape.map { $0.union(piece) } ?? piece
        }
        guard let shape else { return CGMutablePath() }
        // One piece: nothing to smooth.
        guard rows.count > 1 || folderTab, innerRadius > 0 else { return shape }
        // Closing (grow, then shrink by the same amount) rounds the inner
        // corners where a row meets a bridge, and leaves the outer ones.
        let band = { (p: CGPath) in p.copy(strokingWithWidth: innerRadius * 2, lineCap: .round, lineJoin: .round, miterLimit: 1) }
        let grown = shape.union(band(shape))
        return grown.subtracting(band(grown))
    }
}

/// A stack's liquid glass encasement, behind its cards in the grid's content.
/// It is drawn from the outline's bounds so the glass covers only the
/// shape; a hairline rim catches the light as glass edges do.
struct StackEncasement: View {
    var rects: StackOutlineRects
    var radius: CGFloat
    var maxGap: CGFloat
    /// Variant C: the folder tab's label (the pane's name, its tab count and a chevron).
    var folderTab: (title: String, count: Int, isOpen: Bool)? = nil
    var onTap: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.tabsKitTheme) private var theme

    var body: some View {
        // The encasement's own coordinates: the rows' union, so the frame and
        // the outline move together (`EncasementFrame`).
        EncasementFrame(rects: rects, folderTab: folderTab != nil) { local, bounds in
            let shape = StackOutlineShape(rects: local, radius: radius, innerRadius: 10, maxGap: maxGap, folderTab: folderTab != nil)
            Color.clear
                .frame(width: bounds.width, height: bounds.height)
                .glassEffect(.regular.tint(tint), in: shape)
                .overlay {
                    shape.stroke(rim, lineWidth: 0.75)
                }
                .overlay(alignment: .topLeading) {
                    if let folderTab {
                        let t = StackControlMetrics.folderTabRect(above: local.a)
                        HStack(spacing: 4) {
                            Text("\(folderTab.title) · \(folderTab.count)")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.colors.label)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(theme.colors.label)
                                .rotationEffect(.degrees(folderTab.isOpen ? -180 : 0))
                        }
                        .padding(.horizontal, 10)
                        .frame(width: t.width, height: t.height)
                        .offset(x: t.minX, y: t.minY)
                        .allowsHitTesting(false)
                    }
                }
                .contentShape(shape)
                .onTapGesture(perform: onTap)
                .offset(x: bounds.minX, y: bounds.minY)
        }
        .accessibilityHidden(true)
    }

    private var tint: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.22)
    }

    private var rim: Color {
        colorScheme == .dark ? Color.white.opacity(0.22) : Color.white.opacity(0.7)
    }
}

/// Re-runs its content on every animation frame with the interpolated rows
/// (in content coordinates) and gives it the rows in its own coordinates.
private struct EncasementFrame<Content: View>: View, Animatable {
    var rects: StackOutlineRects
    /// Variant C: the bounds take in the first row's folder tab.
    var folderTab = false
    @ViewBuilder var content: (StackOutlineRects, CGRect) -> Content

    // The rows are plain values: SwiftUI interpolates them off the main actor's view body.
    nonisolated var animatableData: AnimatablePair<CGRect.AnimatableData, AnimatablePair<CGRect.AnimatableData, CGRect.AnimatableData>> {
        get { AnimatablePair(rects.a.animatableData, AnimatablePair(rects.b.animatableData, rects.c.animatableData)) }
        set {
            rects.a.animatableData = newValue.first
            rects.b.animatableData = newValue.second.first
            rects.c.animatableData = newValue.second.second
        }
    }

    var body: some View {
        let rows = rects.a.union(rects.b).union(rects.c)
        let bounds = folderTab ? rows.union(StackControlMetrics.folderTabRect(above: rects.a)) : rows
        let dx = -bounds.minX, dy = -bounds.minY
        let local = StackOutlineRects(a: rects.a.offsetBy(dx: dx, dy: dy), b: rects.b.offsetBy(dx: dx, dy: dy),
                                      c: rects.c.offsetBy(dx: dx, dy: dy))
        content(local, bounds)
    }
}

/// The stack's "v" at its first card's top trailing corner, with the card's
/// close button to its left. It wears the close button's plain fill, not
/// glass: the encasement is the stack's one piece of glass (Aziz,
/// 2026-11-25: "avoid liquid glass overload"). Down while the stack is
/// folded, turning up as it opens.
struct StackChevron: View {
    var isOpen: Bool
    var count: Int
    var title: String
    var action: () -> Void

    @Environment(\.tabsKitTheme) private var theme

    /// The close button's size (`TabsKitTheme.Metrics.cardClose`).
    static let size: CGFloat = 22
    /// How far left of the chevron a stack card's close button sits: one
    /// 30 pt button frame less a 2 pt overlap, so the circles are 6 pt apart.
    static let closeInset: CGFloat = 28

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.colors.cardCloseGlyph)
                .rotationEffect(.degrees(isOpen ? -180 : 0))
                .frame(width: theme.metrics.cardClose, height: theme.metrics.cardClose)
                .background(theme.colors.cardCloseFill, in: .circle)
                .padding(4)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isOpen ? "Stack \(title)" : "Show \(count) tabs in \(title)")
        .accessibilityIdentifier("tabs.stack.chevron")
        .accessibilityValue(isOpen ? "Open" : "Folded")
    }
}
#endif

#if os(iOS)
/// Every stack's chevron on the settled grid, above the live page that draws
/// the active card (so the active card leading a stack keeps its chevron).
/// Each sits at its stack's first slot and stays there while the stack opens
/// or folds; it follows the grid's scroll by itself (only this small layer
/// reads the scroll position) and fades out under the top controls and the
/// bottom bar, as the cards pass under them.
struct StackChevronLayer: View {
    var stacks: [TabStackPlan.Stack]
    /// The grid's cards in order (a stack's first card hides its chevron while swiped).
    var cardIDs: [String]
    var layout: OverviewLayout
    var scroll: GridScrollTracker
    /// A card whose chevron another layer draws (the zooming page's).
    var excluding: String? = nil
    var swipes: CardSwipeState
    var opacity: Double
    var topLimit: CGFloat
    var interactive: Bool
    /// Where each stack's control sits (`TabsKitStackControl`).
    var control: TabsKitStackControl = .cornerChevron
    var onToggle: (String) -> Void

    /// Points over which a chevron fades at the top and bottom limits.
    static let fade: CGFloat = 18

    var body: some View {
        let origin = scroll.screenOrigin
        let bottomLimit = layout.barRect.minY - 6
        ZStack(alignment: .topLeading) {
            ForEach(stacks, id: \.id) { stack in
                let hit = Self.controlRect(control, stack: stack, layout: layout)
                let y = hit.midY + origin.y
                // The drawn control's half height (A: the 22 pt chevron in its 30 pt frame).
                let half = control == .cornerChevron ? StackChevron.size / 2 : hit.height / 2
                let edge = min(y - half - topLimit, bottomLimit - (y + half))
                let shown = max(0, min(1, edge / Self.fade + 1))
                let card = stack.anchor < cardIDs.count ? cardIDs[stack.anchor] : nil
                let swiped = card.map { swipes.isRaised($0) || swipes.menuCard == $0 || $0 == excluding } ?? false
                controlView(stack, size: hit.size)
                    .position(x: hit.midX, y: hit.midY)
                    .opacity(swiped ? 0 : shown)
                    .allowsHitTesting(interactive && !swiped && shown > 0.5)
                    .accessibilityHidden(shown < 0.5)
            }
        }
        .frame(width: layout.size.width, height: max(layout.size.height, layout.contentHeight), alignment: .topLeading)
        .offset(x: origin.x, y: origin.y)
        .opacity(opacity)
    }

    @ViewBuilder private func controlView(_ stack: TabStackPlan.Stack, size: CGSize) -> some View {
        let toggle = { onToggle(stack.id) }
        switch control {
        case .cornerChevron:
            StackChevron(isOpen: stack.isOpen, count: stack.members.count, title: stack.title, action: toggle)
        case .countBadge:
            StackCountBadge(isOpen: stack.isOpen, count: stack.members.count, title: stack.title, action: toggle)
        case .titleCapsule, .folderTab:
            // Drawn by the card's title row (B) or the encasement (C); this takes the tap.
            StackHitTarget(isOpen: stack.isOpen, count: stack.members.count, title: stack.title, size: size, action: toggle)
        }
    }

    /// Where a stack's control is, in the grid's content coordinates: its
    /// button's frame (A, D), the front card's title row (B) or the folder tab (C).
    static func controlRect(_ control: TabsKitStackControl, stack: TabStackPlan.Stack, layout: OverviewLayout) -> CGRect {
        let r = layout.card(stack.anchor)
        switch control {
        case .cornerChevron:
            // Where a card's close button is: 30 pt square at the top trailing corner.
            return CGRect(x: r.maxX - 30, y: r.minY, width: 30, height: 30)
        case .titleCapsule:
            return CGRect(x: r.minX, y: r.maxY, width: r.width, height: OverviewLayout.titleRow + 2)
        case .folderTab:
            let row = StackOutlineRects.make(layout: layout, first: stack.anchor, count: stack.slots, pad: StackControlMetrics.encasementPad).a
            return StackControlMetrics.folderTabRect(above: row)
        case .countBadge:
            let b = StackControlMetrics.badge
            return CGRect(x: r.minX + 6 - 4, y: r.minY + 4 - 4, width: b.width + 8, height: b.height + 8)
        }
    }
}

/// Sizes the stack controls share with the encasement.
enum StackControlMetrics {
    /// Variant C: how much further apart the grid's rows are, for the folder tabs.
    static let folderTabHeadroom: CGFloat = 20
    static let folderTabHeight: CGFloat = 24
    static let folderTabRadius: CGFloat = 10
    /// The encasement's padding past its cards (`TabOverview.encasementPad`).
    static let encasementPad: CGFloat = 6
    /// Variant D's badge.
    static let badge = CGSize(width: 46, height: 22)

    /// Variant C's tab on a stack's first encasement row: 8 pt in from its
    /// leading edge, standing 18 pt above it (the rest overlaps the row).
    static func folderTabRect(above row: CGRect) -> CGRect {
        let width = max(0, min(row.width - 16, 140))
        return CGRect(x: row.minX + 8, y: row.minY - (folderTabHeight - 6), width: width, height: folderTabHeight)
    }
}

/// Variant B: the "3 ⌄" capsule after a stack's front card's title. It wears
/// the close button's plain fill, as the chevron does.
struct StackTitleCapsule: View {
    var count: Int
    var isOpen: Bool

    @Environment(\.tabsKitTheme) private var theme

    var body: some View {
        HStack(spacing: 3) {
            Text("\(count)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .rotationEffect(.degrees(isOpen ? -180 : 0))
        }
        .foregroundStyle(theme.colors.cardCloseGlyph)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(theme.colors.cardCloseFill, in: .capsule)
        .accessibilityHidden(true)
    }
}

/// Variant D: a stacked-pages icon, the count and a chevron at a stack's
/// front card's top leading corner, across from its close button.
struct StackCountBadge: View {
    var isOpen: Bool
    var count: Int
    var title: String
    var action: () -> Void

    @Environment(\.tabsKitTheme) private var theme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "square.on.square").font(.system(size: 10, weight: .semibold))
                Text("\(count)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(isOpen ? -180 : 0))
            }
            .foregroundStyle(theme.colors.cardCloseGlyph)
            .frame(width: StackControlMetrics.badge.width, height: StackControlMetrics.badge.height)
            .background(theme.colors.cardCloseFill, in: .capsule)
            .padding(4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .stackControlAccessibility(isOpen: isOpen, count: count, title: title)
    }
}

/// Variants B and C: the control is drawn under it (the title row's capsule,
/// the encasement's folder tab); this is its tap target and its element.
struct StackHitTarget: View {
    var isOpen: Bool
    var count: Int
    var title: String
    var size: CGSize
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Color.clear.frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .stackControlAccessibility(isOpen: isOpen, count: count, title: title)
    }
}

extension View {
    /// Every variant's control is one element, as the chevron's.
    func stackControlAccessibility(isOpen: Bool, count: Int, title: String) -> some View {
        accessibilityLabel(isOpen ? "Stack \(title)" : "Show \(count) tabs in \(title)")
            .accessibilityIdentifier("tabs.stack.chevron")
            .accessibilityValue(isOpen ? "Open" : "Folded")
    }
}
#endif
