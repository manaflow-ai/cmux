#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import UIKit

/// Frames of the three glass shapes for the current chrome state, in screen
/// points.
///
/// `safeLeading` and `safeTrailing` are the screen's side safe-area insets (iPhone Duo's
/// vertical bar on one side; 0 on other iPhones): the bar lays out in the band between them,
/// exactly as it does on a screen that band's width, so no control sits under a side bar.
struct ToolbarLayout: Equatable {
    var back: CGRect
    var capsule: CGRect
    var right: CGRect

    static func make(metrics m: TabsKitTheme.Metrics, size: CGSize, safeTop: CGFloat = 0, safeBottom: CGFloat, keyboard: CGFloat,
                     bar: ChromeState.Bar, editing: Bool, splitBack: Bool, labelWidth: CGFloat, noBack: Bool = false,
                     backExtra: CGFloat? = nil, leadingCorner: CGSize = .zero, safeLeading: CGFloat = 0,
                     safeTrailing: CGFloat = 0) -> ToolbarLayout {
        if safeLeading > 0 || safeTrailing > 0 {
            let band = bandSize(size, safeLeading: safeLeading, safeTrailing: safeTrailing)
            return make(metrics: m, size: band, safeTop: safeTop, safeBottom: safeBottom, keyboard: keyboard, bar: bar,
                        editing: editing, splitBack: splitBack, labelWidth: labelWidth, noBack: noBack, backExtra: backExtra,
                        leadingCorner: bandCorner(leadingCorner, safeLeading: safeLeading))
                .offsetBy(dx: safeLeading)
        }
        if m.barEdge == .top {
            return makeTop(metrics: m, size: size, safeTop: safeTop, bar: bar, editing: editing, splitBack: splitBack,
                           labelWidth: labelWidth, noBack: noBack, backExtra: backExtra, leadingCorner: leadingCorner)
        }
        let w = size.width
        let bottom = size.height - max(safeBottom, 20)
        let backW = m.control + (backExtra ?? (splitBack ? m.forwardExtra : 0))
        let barY = bottom - m.control
        let back = CGRect(x: m.sideInset, y: barY, width: backW, height: m.control)
        let tabs = CGRect(x: w - m.sideInset - m.control, y: barY, width: m.control, height: m.control)
        if editing {
            if keyboard > 0 {
                let y = size.height - keyboard - m.editInset - m.control
                let close = CGRect(x: w - m.editInset - m.control, y: y, width: m.control, height: m.control)
                let field = CGRect(x: m.editInset, y: y, width: close.minX - m.gap - m.editInset, height: m.control)
                return ToolbarLayout(back: back.offsetBy(dx: 0, dy: y - barY), capsule: field, right: close)
            }
            let field = CGRect(x: m.sideInset, y: barY, width: tabs.minX - m.gap - m.sideInset, height: m.control)
            return ToolbarLayout(back: back, capsule: field, right: tabs)
        }
        // Tabs without history: the capsule takes the back slot too.
        let capsuleX = noBack ? m.sideInset : back.maxX + m.gap
        let capsule = CGRect(x: capsuleX, y: barY, width: tabs.minX - m.gap - capsuleX, height: m.control)
        if bar == .collapsed {
            // Hugs the label, never wider than the gap between the side controls.
            let pillW = CollapsedPill.width(labelWidth: labelWidth, scale: m.collapsedScale, padding: m.pillPadding,
                                            maxWidth: collapsedMaxWidth(metrics: m, screenWidth: w, backWidth: backW))
            let pill = CGRect(x: (w - pillW) / 2, y: size.height - m.pillBottom - m.pillHeight, width: pillW, height: m.pillHeight)
            // Side circles travel inward with the pill edges while fading.
            let b = CGRect(x: pill.minX - m.gap - back.width, y: pill.midY - m.control / 2, width: back.width, height: m.control)
            let t = CGRect(x: pill.maxX + m.gap, y: pill.midY - m.control / 2, width: m.control, height: m.control)
            return ToolbarLayout(back: b, capsule: pill, right: t)
        }
        return ToolbarLayout(back: back, capsule: capsule, right: tabs)
    }

    /// The toolbar's ‹ › row (`TabsKitHistoryStyle.dock`): a back | forward capsule the bar's
    /// control height, at the bar's side inset, so its leading edge lines up with Back.
    /// With a top bar it rests on the bottom edge where Safari's bottom bar sits (above a
    /// software keyboard), or, with the controls at the top too (`controlsEdge`), one row under
    /// the bar, where the keyboard never reaches; with a bottom bar it sits one row above the bar.
    static func dock(metrics m: TabsKitTheme.Metrics, size: CGSize, safeTop: CGFloat = 0, safeBottom: CGFloat,
                     keyboard: CGFloat, leadingCorner: CGSize = .zero, safeLeading: CGFloat = 0) -> CGRect {
        if safeLeading > 0 {
            return dock(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: keyboard,
                        leadingCorner: bandCorner(leadingCorner, safeLeading: safeLeading))
                .offsetBy(dx: safeLeading, dy: 0)
        }
        let w = m.control + m.forwardExtra
        let rowY: CGFloat
        let x: CGFloat
        if m.controlsAtTop {
            rowY = topBarY(metrics: m, safeTop: safeTop) + m.control + m.gap
            x = topLeading(metrics: m, rowY: rowY, corner: leadingCorner)
        } else if m.barEdge == .top {
            x = m.topSideInset
            rowY = keyboard > 0 ? size.height - keyboard - m.editInset - m.control
                : size.height - max(safeBottom, 20) - m.control
        } else {
            x = m.sideInset
            rowY = size.height - max(safeBottom, 20) - m.control - m.gap - m.control
        }
        return CGRect(x: x, y: rowY, width: w, height: m.control)
    }

    /// The bar under the status bar (`barEdge == .top`). It never moves for the keyboard:
    /// Back, the address and Tabs stay one tap away while a composer below is focused.
    /// Editing keeps the field in the bar's row (Safari's top address bar); collapsed, the
    /// pill sits just under the status bar.
    private static func makeTop(metrics m: TabsKitTheme.Metrics, size: CGSize, safeTop: CGFloat, bar: ChromeState.Bar,
                                editing: Bool, splitBack: Bool, labelWidth: CGFloat, noBack: Bool, backExtra: CGFloat?,
                                leadingCorner: CGSize) -> ToolbarLayout {
        let w = size.width
        let inset = m.topSideInset
        let backW = m.control + (backExtra ?? (splitBack ? m.forwardExtra : 0))
        let barY = topBarY(metrics: m, safeTop: safeTop)
        let leading = topLeading(metrics: m, rowY: barY, corner: leadingCorner)
        let back = CGRect(x: leading, y: barY, width: backW, height: m.control)
        let tabs = CGRect(x: w - inset - m.control, y: barY, width: m.control, height: m.control)
        let capsuleX = noBack || editing ? leading : back.maxX + m.gap
        let capsule = CGRect(x: capsuleX, y: barY, width: tabs.minX - m.gap - capsuleX, height: m.control)
        if editing { return ToolbarLayout(back: back, capsule: capsule, right: tabs) }
        if bar == .collapsed {
            let pillW = CollapsedPill.width(labelWidth: labelWidth, scale: m.collapsedScale, padding: m.pillPadding,
                                            maxWidth: collapsedMaxWidth(metrics: m, screenWidth: w, backWidth: backW))
            let pill = CGRect(x: (w - pillW) / 2, y: max(0, safeTop - m.pillHeight / 4), width: pillW, height: m.pillHeight)
            let b = CGRect(x: pill.minX - m.gap - back.width, y: pill.midY - m.control / 2, width: back.width, height: m.control)
            let t = CGRect(x: pill.maxX + m.gap, y: pill.midY - m.control / 2, width: m.control, height: m.control)
            return ToolbarLayout(back: b, capsule: pill, right: t)
        }
        return ToolbarLayout(back: back, capsule: capsule, right: tabs)
    }

    /// The top bar's row: just under the status bar (20 pt where a screen reports none).
    static func topBarY(metrics m: TabsKitTheme.Metrics, safeTop: CGFloat) -> CGFloat {
        max(safeTop, m.minimumTopInset) + m.topBarGap
    }

    /// Where a top row's first control starts (`TabsKitTheme.Metrics.topLeading`).
    static func topLeading(metrics m: TabsKitTheme.Metrics, rowY: CGFloat, corner: CGSize) -> CGFloat {
        m.topLeading(rowY: rowY, corner: corner)
    }

    /// The page height the bar covers from its edge, gap below it included: the content inset on that edge.
    static func barInset(metrics m: TabsKitTheme.Metrics, size: CGSize, safeTop: CGFloat, safeBottom: CGFloat) -> CGFloat {
        let expanded = make(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: 0, bar: .expanded,
                            editing: false, splitBack: false, labelWidth: 69)
        return m.barEdge == .top ? expanded.capsule.maxY + 8 : max(0, size.height - expanded.capsule.minY + 8)
    }

    static func collapsedMaxWidth(metrics m: TabsKitTheme.Metrics, screenWidth: CGFloat, backWidth: CGFloat) -> CGFloat {
        CollapsedPill.maxWidth(screenWidth: screenWidth, sideInset: m.sideInset, backWidth: backWidth, control: m.control,
                               gap: m.gap, padding: m.pillPadding)
    }

    /// The screen less its side insets: the width the bar lays out in.
    static func bandSize(_ size: CGSize, safeLeading: CGFloat, safeTrailing: CGFloat) -> CGSize {
        CGSize(width: max(0, size.width - safeLeading - safeTrailing), height: size.height)
    }

    /// The window's top-leading corner as the band sees it: the part of it past the leading inset.
    static func bandCorner(_ corner: CGSize, safeLeading: CGFloat) -> CGSize {
        CGSize(width: max(0, corner.width - safeLeading), height: corner.height)
    }

    func offsetBy(dx: CGFloat) -> ToolbarLayout {
        ToolbarLayout(back: back.offsetBy(dx: dx, dy: 0), capsule: capsule.offsetBy(dx: dx, dy: 0),
                      right: right.offsetBy(dx: dx, dy: 0))
    }
}

/// Safari's floating bottom toolbar: back circle (split back | forward when
/// there is forward history), address capsule, tabs circle. Collapses to the
/// mini pill, and morphs into the address field while editing.
struct TabsToolbar: View {
    @Bindable var chrome: ChromeState
    var tab: TabsKitTab?
    var bandScheme: ColorScheme?
    var size: CGSize
    var safeTop: CGFloat = 0
    var safeBottom: CGFloat
    /// The screen's side safe-area insets (`ToolbarLayout`): the bar sits between them.
    var safeLeading: CGFloat = 0
    var safeTrailing: CGFloat = 0
    var keyboard: CGFloat
    /// Long-press menus on back and forward (nil: none).
    var history: ((TabsKitHistoryDirection) -> [TabsKitHistoryItem])?
    var onHistoryItem: (TabsKitHistoryItem) -> Void
    var onBack: () -> Void
    var onForward: () -> Void
    /// Where page history lives (`TabsKitHistoryStyle`); the Thumb Dock ships.
    var historyStyle: TabsKitHistoryStyle = .shipped
    /// Top-left Back under a style whose Back leaves the tab.
    var onLeave: () -> Void = {}
    /// The page's own back step (the style's page controls).
    var onPageBack: () -> Void = {}
    var onReload: () -> Void
    var onMenu: () -> Void
    /// The active chip of the paged strip was tapped: the tab's drawer opens out of this capsule.
    var onTabDrawer: (CGRect) -> Void = { _ in }
    var onTabs: () -> Void
    var onBeginEditing: () -> Void
    var onEndEditing: () -> Void
    var onGo: (String) -> Void
    var onSwipeChanged: (CGFloat) -> Void
    var onSwipeEnded: (CGFloat, CGFloat) -> Void
    /// Swipe up on the bar (Safari opens the tab grid, following the
    /// finger): the upward translation and velocity in points (/s).
    var onSwipeUpChanged: (CGFloat, CGFloat) -> Void = { _, _ in }
    var onSwipeUpEnded: (CGFloat, CGFloat) -> Void = { _, _ in }
    /// The system cancelled a bar drag on this axis (the app left the
    /// foreground, a system gesture took the touch): no end comes.
    var onSwipeCancelled: (BarSwipe.Axis) -> Void = { _ in }
    /// The paged strip in place of the address capsule (`TabsKitToolbarStyle.pagedTabs`, top
    /// bar only); nil keeps the capsule.
    var strip: ToolbarStrip? = nil

    @State private var labelWidth: CGFloat = 69
    /// The bar drag's direction, fixed once it moved past the slop.
    @State private var swipeAxis: BarSwipe.Axis?
    /// A bar drag moved past the slop: the button under the finger must not
    /// act on touch-up (Safari never opens a menu from a swipe).
    @State private var swipeMoved = false
    /// True while a bar drag is down. A gesture state resets when the drag
    /// ends or is cancelled; only an end calls `onEnded`.
    @GestureState private var swipeDown = false
    @State private var progressShown: CGFloat = 0
    @State private var progressOpacity: Double = 0
    /// The history controls' taps and menu rows, kept for the toolbar's life (``TabsHistoryMenu``).
    @State private var historyActions = MenuActions<TabsHistoryChoice>()
    @Environment(\.tabsKitTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.tabsKitLeadingCorner) private var leadingCorner

    static let defaultPlaceholder = "Search or enter website"

    private var showsStrip: Bool { strip != nil && !chrome.editing && theme.metrics.barEdge == .top }
    /// Back and Tabs are the host bar's items (`TabsKitTheme.Metrics.hostBar`): the kit draws neither
    /// (editing keeps its Cancel, which closes the field).
    private var hostOwnsSides: Bool { theme.metrics.hostBar && theme.metrics.barEdge == .top }
    private var collapsed: Bool { chrome.bar == .collapsed && !chrome.editing }
    private var historyState: BackForwardState { BackForwardState(tab: tab, sidesVisible: chrome.sidesVisible, editing: chrome.editing) }
    private var splitBack: Bool { historyStyle == .today && historyState.forwardShown }
    private var pageControls: PageHistoryControls {
        PageHistoryControls(style: historyStyle, tab: tab, editing: chrome.editing,
                            accessoryOwnsHistory: strip != nil && theme.metrics.barEdge == .top)
    }
    /// The ← → capsule's width beside Back (`split`), gap included.
    private static let splitGap: CGFloat = 6
    private var backExtra: CGFloat? {
        guard historyStyle != .today else { return nil }
        return pageControls.splitCapsule ? Self.splitGap + 2 * theme.metrics.forwardExtra : 0
    }
    /// The ‹ › inside the address capsule (`address`), each this wide.
    private static let addressChevron: CGFloat = 34
    private var addressInset: CGFloat { pageControls.inAddress && titleOnly == nil && !isPlaceholder ? Self.addressChevron : 0 }
    private var address: TabsKitAddress { tab?.address ?? .placeholder(Self.defaultPlaceholder) }
    private var features: TabsKitTabFeatures { tab?.features ?? [.addressEditing] }
    private var isPlaceholder: Bool { if case .placeholder = address { true } else { false } }
    private var titleOnly: (title: String, subtitle: String, monospaced: Bool)? {
        if case .title(let t, let s, let m) = address { (t, s, m) } else { nil }
    }
    private var showsMenuGlyph: Bool { features.contains(.pageMenu) && !isPlaceholder && titleOnly == nil }
    private var showsReload: Bool { features.contains(.reload) && !isPlaceholder && titleOnly == nil }
    private var loading: Bool { tab?.navigation.isLoading == true }
    /// The width between the side insets, where the bar lays out.
    private var bandWidth: CGFloat { ToolbarLayout.bandSize(size, safeLeading: safeLeading, safeTrailing: safeTrailing).width }

    var body: some View {
        let _ = setHistoryActions()
        let m = theme.metrics
        let layout = ToolbarLayout.make(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: keyboard, bar: chrome.bar,
                                        editing: chrome.editing, splitBack: splitBack, labelWidth: labelWidth,
                                        noBack: !features.contains(.history), backExtra: backExtra, leadingCorner: leadingCorner,
                                        safeLeading: safeLeading, safeTrailing: safeTrailing)
        let sideOpacity: Double = chrome.sidesVisible && !chrome.editing ? 1 : 0
        // Separate glass shapes (no container): a container renders its
        // shapes together and ignores per-shape opacity, which the side
        // circles need for Safari's fade while they slide inward.
        ZStack(alignment: .topLeading) {
            // The whole bar row takes touches, gaps included: a touch between
            // the controls must not reach the page under the toolbar.
            let row = layout.back.union(layout.capsule).union(layout.right)
            Color.clear
                .frame(width: row.width, height: row.height)
                .contentShape(.rect)
                .onTapGesture {}
                .position(x: row.midX, y: row.midY)
                .allowsHitTesting(!collapsed)
                .accessibilityHidden(true)
            if showsStrip, let strip {
                // Its chips fade out at both ends before Back and Tabs.
                // Between Back and Tabs, as Conductor's: a chip is gone by the side buttons' edge.
                let frame = layout.stripFrame(metrics: theme.metrics)
                PagedTabStrip(entries: strip.entries, activeID: strip.activeID, restToken: strip.restToken, drawerToken: strip.drawerToken,
                              frame: frame, centerX: layout.stripCenterX(idiom: UIDevice.current.userInterfaceIdiom,
                                                                       bandCenter: safeLeading + bandWidth / 2),
                              onMove: strip.onMove, onRelease: strip.onRelease, onActiveTap: { capsule in
                                  // The tab's menu, never the address field: a web page's address
                                  // is edited from its own search field (Aziz, 2026-12-03).
                                  if features.contains(.pageMenu) { onTabDrawer(capsule) }
                              }, hidesActive: chrome.drawerOpen,
                              newTabIsPage: strip.newTabIsPage, newTabMenu: strip.newTabMenu,
                              onNewTabPick: strip.onNewTabPick, onNewTabMenuDismiss: strip.onNewTabMenuDismiss,
                              onNewTabUnavailable: strip.onNewTabUnavailable, quick: strip.quick,
                              follow: strip.follow)
                    .opacity(chrome.menuDim)
                    .position(x: frame.midX, y: frame.midY)
            }
            if showsStrip, hostOwnsSides, let ids = m.stripButtonIDs {
                // Match the 44-point inline row. The split sidebar already
                // covers the leading gutter when it is visible. On iPhone the bar's own
                // Back and Tabs sit 16 pt from the edges and 4 pt above the strip's middle
                // (iOS 26.5), so the pair is in the same place whichever of them shows.
                let circle = CGRect(x: 0, y: 0, width: 44, height: 44)
                let phone = UIDevice.current.userInterfaceIdiom != .pad
                let inset: CGFloat = phone ? 4 : 10
                let y = row.midY - (phone ? 4 : 0)
                exitCircle(circle)
                    .accessibilityIdentifier(ids.exit)
                    .position(x: layout.back.minX - (m.leadingInsetCovered ? 0 : inset) + circle.midX, y: y)
                rightButton(circle)
                    .accessibilityIdentifier(ids.tabs)
                    .position(x: layout.right.maxX + inset - circle.midX, y: y)
            }
            if !hostOwnsSides {
                backSlot(layout.back)
                    .scaleEffect(collapsed ? 0.8 : 1)
                    .opacity(features.contains(.history) ? sideOpacity : 0)
                    .position(x: layout.back.midX, y: layout.back.midY)
                    .allowsHitTesting(historyState.visible)
                    .accessibilityHidden(!historyState.visible)
            }
            if !showsStrip {
                capsule(layout.capsule)
                    .position(x: layout.capsule.midX, y: layout.capsule.midY)
            }
            if !hostOwnsSides || chrome.editing {
                rightButton(layout.right)
                    .scaleEffect(collapsed ? 0.8 : 1)
                    .opacity(chrome.editing ? 1 : sideOpacity)
                    .position(x: layout.right.midX, y: layout.right.midY)
                    .allowsHitTesting(chrome.editing || sideOpacity > 0)
                    .accessibilityHidden(!chrome.editing && sideOpacity == 0)
            }
            if pageControls.dock {
                dock()
                    .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: theme.metrics.controlsAtTop ? .topLeading : .bottomLeading)))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .environment(\.colorScheme, bandScheme ?? colorScheme)
        .background(alignment: .topLeading) {
            // Width of the label (and its glyph) at 17 pt; the pill hugs it.
            labelContent(m).fixedSize().hidden()
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { labelWidth = $0 }
        }
        // Back <-> back | forward and the enabled tint morph with the toolbar spring.
        .animation(theme.motion.resolve(theme.motion.expandTap), value: splitBack)
        .animation(theme.motion.resolve(theme.motion.expandTap), value: pageControls)
        .animation(theme.motion.resolve(.easeInOut(duration: 0.2)), value: tab?.navigation.canGoBack == true)
        .onChange(of: loading, initial: true) { _, loading in updateProgress(loading: loading) }
        .onChange(of: tab?.navigation.progress ?? 1) { _, _ in updateProgress(loading: loading) }
    }

    // MARK: Back / forward

    /// The top-left slot for the current history style.
    @ViewBuilder private func backSlot(_ r: CGRect) -> some View {
        switch historyStyle {
        case .today: backButton(r)
        case .split: splitStyleBack(r)
        case .hold: holdBack(r)
        case .address, .dock: exitCircle(CGRect(origin: r.origin, size: CGSize(width: theme.metrics.control, height: r.height)))
                .frame(width: r.width, height: r.height, alignment: .leading)
        }
    }

    /// Back that only leaves the tab: one 48 pt glass circle.
    @ViewBuilder private func exitCircle(_ r: CGRect) -> some View {
        Button(action: onLeave) {
            Image(systemName: theme.metrics.exitSymbol).font(.system(size: 19, weight: .medium))
                .foregroundStyle(theme.colors.label)
                .frame(width: r.width, height: r.height)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .opacity(chrome.menuDim)
        .frame(width: r.width, height: r.height)
        .cmuxTabsGlassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(theme.metrics.exitLabel)
        .accessibilityHint(theme.metrics.exitHint)
    }

    /// `split`: the exit circle, and beside it a ← → capsule while the page has history.
    @ViewBuilder private func splitStyleBack(_ r: CGRect) -> some View {
        let control = theme.metrics.control
        let pc = pageControls
        HStack(spacing: Self.splitGap) {
            exitCircle(CGRect(x: 0, y: 0, width: control, height: r.height))
            if pc.splitCapsule {
                pageArrows(height: r.height, each: theme.metrics.forwardExtra, back: "arrow.left", forward: "arrow.right", size: 16)
                    .cmuxTabsGlassEffect(.regular.interactive(), in: .capsule)
                    .transition(.opacity.combined(with: .offset(x: -24)).combined(with: .scale(scale: 0.8, anchor: .leading)))
            }
        }
        .frame(width: r.width, height: r.height, alignment: .leading)
    }

    /// `hold`: tap leaves; press and hold lists the page's history, both ways.
    @ViewBuilder private func holdBack(_ r: CGRect) -> some View {
        let control = theme.metrics.control
        Menu {
            if let history {
                let forward = history(.forward)
                if !forward.isEmpty {
                    Section("Forward") {
                        ForEach(forward.reversed()) { item in historyButton(item) }
                    }
                }
                let back = history(.back)
                Section(back.isEmpty ? "No earlier pages" : "Back") {
                    ForEach(back) { item in historyButton(item) }
                }
            }
            Section {
                Button(action: onLeave) { Label("Leave Tab", systemImage: "chevron.left") }
            }
        } label: {
            Image(systemName: "chevron.left").font(.system(size: 19, weight: .medium))
                .foregroundStyle(theme.colors.label)
                .frame(width: control, height: r.height)
                .contentShape(.circle)
                .overlay(alignment: .topTrailing) {
                    if pageControls.holdDot {
                        Circle().fill(theme.colors.label)
                            .frame(width: 6, height: 6)
                            .padding(9)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
        } primaryAction: {
            onLeave()
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .opacity(chrome.menuDim)
        .frame(width: control, height: r.height)
        .cmuxTabsGlassEffect(.regular.interactive(), in: .circle)
        .frame(width: r.width, height: r.height, alignment: .leading)
        .accessibilityLabel("Back")
        .accessibilityHint(pageControls.holdDot ? "Leaves the tab. Touch and hold for the page's history." : "Leaves the tab")
    }

    @ViewBuilder private func historyButton(_ item: TabsKitHistoryItem) -> some View {
        Button { onHistoryItem(item) } label: {
            Text(item.title)
            if !item.subtitle.isEmpty { Text(item.subtitle) }
        }
    }

    /// The page's back and forward as two halves of one shape (each `each` wide), with
    /// long-press history menus when the source has them.
    @ViewBuilder private func pageArrows(height: CGFloat, each: CGFloat, back: String, forward: String, size: CGFloat) -> some View {
        let pc = pageControls
        HStack(spacing: 0) {
            historyControl(.back, step: .pageBack,
                           glyph: TabsHistoryGlyph(systemName: back, size: size, weight: .semibold, width: each, height: height))
            .disabled(!pc.backEnabled)
            .tabsKitHistoryGlyph(enabled: pc.backEnabled)
            .accessibilityLabel("Page Back")
            historyControl(.forward, step: .forward,
                           glyph: TabsHistoryGlyph(systemName: forward, size: size, weight: .semibold, width: each, height: height))
            .disabled(!pc.forwardEnabled)
            .tabsKitHistoryGlyph(enabled: pc.forwardEnabled)
            .accessibilityLabel("Page Forward")
        }
        .buttonStyle(.plain)
        .opacity(chrome.menuDim)
        .frame(width: 2 * each, height: height)
        .clipShape(.capsule)
        .animation(theme.motion.resolve(.easeInOut(duration: 0.2)), value: pc)
    }

    /// `dock`: the page's ‹ › as the toolbar's row: in thumb reach at the bottom, or under Back
    /// with the controls at the top. Its frame comes from `ToolbarLayout.dock`, so it lines up
    /// with the bar's Back and shares its size.
    @ViewBuilder private func dock() -> some View {
        let m = theme.metrics
        let r = ToolbarLayout.dock(metrics: m, size: size, safeTop: safeTop, safeBottom: safeBottom, keyboard: keyboard,
                                   leadingCorner: leadingCorner, safeLeading: safeLeading)
        pageArrows(height: r.height, each: r.width / 2, back: "chevron.left", forward: "chevron.right", size: 19)
            .cmuxTabsGlassEffect(.regular.interactive(), in: .capsule)
            .opacity(collapsed ? 0.0 : 1)
            .allowsHitTesting(!collapsed)
            .position(x: r.midX, y: r.midY)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Page history")
    }

    /// One glass capsule whose width animates between the 48 pt back circle
    /// and the back | forward capsule; the forward glyph slides and fades
    /// inside it, and the disabled tint crossfades, all on the toolbar spring.
    @ViewBuilder private func backButton(_ r: CGRect) -> some View {
        let canBack = historyState.backEnabled
        let control = theme.metrics.control
        let half = splitBack ? r.width / 2 : control
        ZStack(alignment: .leading) {
            historyControl(.back, step: .back,
                           glyph: TabsHistoryGlyph(systemName: "chevron.left", size: 19, weight: .medium, width: half, height: r.height))
            .disabled(!canBack)
            .tabsKitHistoryGlyph(enabled: canBack)
            .frame(width: half, height: r.height)
            .accessibilityLabel("Back")
            if splitBack {
                // Laid out (not offset) beside the back half, so its hit
                // area is exactly the forward half.
                // The forward glyph is this control's label, inserted and
                // removed with the capsule's animation (fades in sliding out
                // of the back circle's center); a separate transparent glyph
                // stayed in the accessibility tree as a stray "Forward".
                HStack(spacing: 0) {
                    Spacer(minLength: 0).frame(width: half)
                    historyControl(.forward, step: .forward,
                                   glyph: TabsHistoryGlyph(systemName: "chevron.right", size: 19, weight: .medium,
                                                           width: max(1, r.width - half), height: r.height))
                        .foregroundStyle(theme.colors.label)
                    .accessibilityLabel("Forward")
                }
                .transition(.opacity.combined(with: .offset(x: control / 2 - r.width / 2)))
            }
        }
        .buttonStyle(.plain)
        .opacity(chrome.menuDim)
        .frame(width: r.width, height: r.height, alignment: .leading)
        .accessibilityElement(children: .contain)
        .clipShape(.capsule)
        .cmuxTabsGlassEffect(.regular.interactive(), in: .capsule)
    }

    /// A back or forward button; with history menus, a menu whose tap is
    /// the step and whose long press lists the history (``TabsHistoryMenu``, its own view of plain
    /// values: this toolbar runs again with every run of the tab view, which reads every tab).
    @ViewBuilder private func historyControl(_ direction: TabsKitHistoryDirection, step: TabsHistoryStep,
                                             glyph: TabsHistoryGlyph) -> some View {
        if let history {
            TabsHistoryMenu(direction: direction, step: step, items: history(direction), glyph: glyph, actions: historyActions)
                .equatable()
        } else {
            Button { historyActions(.step(step)) } label: { glyph }
        }
    }

    /// What a history control's tap and its menu's rows do (``historyActions``), set on each run.
    private func setHistoryActions() {
        let onBack = onBack, onPageBack = onPageBack, onForward = onForward, onHistoryItem = onHistoryItem
        historyActions.run = { choice in
            switch choice {
            case .step(.back): onBack()
            case .step(.pageBack): onPageBack()
            case .step(.forward): onForward()
            case .item(let item): onHistoryItem(item)
            }
        }
    }

    // MARK: Tabs / close

    @ViewBuilder private func rightButton(_ r: CGRect) -> some View {
        Button {
            if chrome.editing { onEndEditing() } else { onTabs() }
        } label: {
            ZStack {
                // One glyph at a time, cross-faded by the transition.
                if chrome.editing {
                    Image(systemName: "xmark").font(.system(size: 19, weight: .regular))
                        .transition(.opacity)
                } else {
                    Image(systemName: "square.on.square").font(.system(size: 22.2, weight: .regular))
                        .transition(.opacity)
                }
            }
            .foregroundStyle(theme.colors.label)
            .opacity(chrome.menuDim)
            .frame(width: r.width, height: r.height)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .frame(width: r.width, height: r.height)
        .cmuxTabsGlassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(chrome.editing ? "Cancel" : "Tabs")
    }

    // MARK: Capsule

    @ViewBuilder private func capsule(_ r: CGRect) -> some View {
        let m = theme.metrics
        let glyphOpacity: Double = (collapsed || chrome.editing ? 0 : 1) * (chrome.menuDim)
        ZStack {
            // Leading page-menu slot (48 pt).
            Button(action: unlessSwiped(onMenu)) {
                PageMenuGlyph()
                    .fill(theme.colors.label)
                    .frame(width: 16.3, height: 12.3)
                    .offset(x: 0.7)
                    .frame(width: m.control, height: m.control)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .opacity(showsMenuGlyph ? glyphOpacity : 0)
            .allowsHitTesting(!collapsed && !chrome.editing && showsMenuGlyph)
            .accessibilityHidden(collapsed || chrome.editing || !showsMenuGlyph)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Page Menu")

            if addressInset > 0 {
                // `address`: ‹ beside the page menu, › beside reload.
                let pc = pageControls
                HStack(spacing: 0) {
                    Spacer(minLength: 0).frame(width: m.control - 6)
                    Button(action: unlessSwiped(onPageBack)) {
                        Image(systemName: "chevron.backward").font(.system(size: 15, weight: .semibold))
                            .frame(width: Self.addressChevron, height: m.control).contentShape(.rect)
                    }
                    .disabled(!pc.backEnabled)
                    .tabsKitHistoryGlyph(enabled: pc.backEnabled)
                    .accessibilityLabel("Page Back")
                    Spacer(minLength: 0)
                    Button(action: unlessSwiped(onForward)) {
                        Image(systemName: "chevron.forward").font(.system(size: 15, weight: .semibold))
                            .frame(width: Self.addressChevron, height: m.control).contentShape(.rect)
                    }
                    .disabled(!pc.forwardEnabled)
                    .tabsKitHistoryGlyph(enabled: pc.forwardEnabled)
                    .accessibilityLabel("Page Forward")
                    Spacer(minLength: 0).frame(width: 44 - 6)
                }
                .buttonStyle(.plain)
                .opacity(glyphOpacity)
                .allowsHitTesting(!collapsed && !chrome.editing)
                .accessibilityHidden(collapsed || chrome.editing)
            }

            if let t = titleOnly {
                titleLabel(t, r)
            } else if !chrome.editing {
                label(r)
            } else {
                AddressField(text: $chrome.editText, placeholder: isPlaceholder ? address.label : Self.defaultPlaceholder, onGo: onGo)
                    .padding(.leading, 12)
                    .padding(.trailing, 44)
                    .frame(width: r.width, height: r.height)
                    .transition(.opacity)
                if !chrome.editText.isEmpty {
                    Button { chrome.editText = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 17))
                            .foregroundStyle(theme.colors.label)
                            .frame(width: 44, height: 48).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityLabel("Clear text")
                }
            }

            // Trailing reload / stop.
            Button(action: unlessSwiped(onReload)) {
                ZStack {
                    if loading {
                        Image(systemName: "xmark").transition(.opacity)
                    } else {
                        Image(systemName: "arrow.clockwise").transition(.opacity)
                    }
                }
                .offset(y: -1)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: m.control)
                .contentShape(.rect)
                .animation(theme.motion.resolve(.easeInOut(duration: 0.15)), value: loading)
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.colors.label)
            .opacity(showsReload ? glyphOpacity : 0)
            .allowsHitTesting(!collapsed && !chrome.editing && showsReload)
            .accessibilityHidden(collapsed || chrome.editing || !showsReload)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel(loading ? "Stop" : "Reload")
        }
        .frame(width: r.width, height: r.height)
        .overlay(alignment: .bottomLeading) {
            Rectangle().fill(theme.colors.accent)
                .frame(width: r.width * progressShown, height: m.progressHeight)
                .opacity(chrome.editing ? 0 : progressOpacity)
        }
        .clipShape(.capsule)
        .cmuxTabsGlassEffect(.regular.interactive(), in: .capsule)
        .contentShape(.capsule)
        .simultaneousGesture(swipe, including: chrome.editing || collapsed ? .subviews : .all)
        .onChange(of: swipeDown) { _, down in
            guard !down else { return }
            // After `onEnded` of the same touch-up, which clears the axis.
            Task { @MainActor in
                guard let axis = swipeAxis else { return }
                swipeAxis = nil
                swipeMoved = false
                onSwipeCancelled(axis)
            }
        }
        .overlay {
            // Collapsed: the whole pill is one hit target that starts the
            // expand spring on touch-up. A zero-distance drag ends on
            // touch-up without waiting for another gesture to fail.
            if collapsed {
                Capsule().fill(Color.clear)
                    .contentShape(.capsule)
                    .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .local).onEnded { _ in
                        chrome.expand(tap: true, theme)
                    })
                    .accessibilityElement()
                    .accessibilityLabel("Show toolbar, \(address.label)")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { chrome.expand(tap: true, theme) }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Title over a subtitle (a terminal's `host ~/cwd`); collapses to the title.
    @ViewBuilder private func titleLabel(_ t: (title: String, subtitle: String, monospaced: Bool), _ r: CGRect) -> some View {
        Button(action: unlessSwiped {
            if collapsed { chrome.expand(tap: true, theme) } else if features.contains(.pageMenu) { onMenu() }
        }) {
            VStack(spacing: 0) {
                Text(t.title)
                    .font(.system(size: collapsed ? 13 : 15, weight: .semibold))
                    .lineLimit(1)
                if !collapsed, !t.subtitle.isEmpty {
                    Text(t.subtitle)
                        .font(t.monospaced ? .system(size: 11).monospaced() : .system(size: 11))
                        .foregroundStyle(theme.colors.secondaryLabel)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .foregroundStyle(theme.colors.label)
            // Collapsed, a title capped by the pill keeps 12 pt clear of its ends.
            .frame(width: max(0, r.width - (collapsed ? 24 : 2 * theme.metrics.control)), height: r.height)
            .contentShape(.rect)
        }
        .buttonStyle(GlassContentButtonStyle())
        .accessibilityLabel(t.subtitle.isEmpty ? t.title : "\(t.title), \(t.subtitle)")
    }

    /// The address label: a glyph (search, file) and one truncating line.
    @ViewBuilder private func labelContent(_ m: TabsKitTheme.Metrics) -> some View {
        let isSearch: Bool = if case .url(_, _, let s) = address { s } else { false }
        HStack(spacing: 5) {
            if isPlaceholder || isSearch {
                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium))
            } else if address.isFile {
                Image(systemName: "doc").font(.system(size: 14, weight: .medium))
            }
            Text(address.label)
                .font(.system(size: m.urlFont, weight: isPlaceholder ? .regular : .medium))
                .lineLimit(1)
                // A file name keeps its extension; a host keeps its start.
                .truncationMode(address.isFile ? .middle : .tail)
        }
    }

    @ViewBuilder private func label(_ r: CGRect) -> some View {
        let m = theme.metrics
        // A placeholder has no menu glyph, so it may use the leading slot.
        let maxW = max(40, r.width - (isPlaceholder ? m.control + 24 : 2 * m.control + 8) - 2 * addressInset)
        // Collapsed, the label is drawn at 17 pt and scaled down: its unscaled
        // width is the measured one, capped by the pill.
        // One point over the measured width, so rounding never adds an ellipsis to a label that fits.
        let collapsedW = CollapsedPill.labelWidth(
            labelWidth: labelWidth + 1, scale: m.collapsedScale, padding: m.pillPadding,
            maxWidth: ToolbarLayout.collapsedMaxWidth(metrics: m, screenWidth: bandWidth,
                                                      backWidth: m.control + (splitBack ? m.forwardExtra : 0)))
        Button(action: unlessSwiped {
            if collapsed {
                chrome.expand(tap: true, theme)
            } else if features.contains(.addressEditing) {
                onBeginEditing()
            } else if features.contains(.pageMenu) {
                onMenu()
            }
        }) {
            labelContent(m)
            .foregroundStyle(isPlaceholder ? theme.colors.secondaryLabel : theme.colors.label)
            .frame(width: collapsed ? collapsedW : nil)
            .frame(maxWidth: collapsed ? nil : maxW)
            // The label rides with its page during a toolbar swipe.
            .offset(x: chrome.swiping ? chrome.swipeOffset : 0)
            .opacity(chrome.swiping ? 1 - min(1, abs(chrome.swipeOffset) / (size.width * 0.5)) : 1)
            .fixedSize(horizontal: collapsed, vertical: false)
            .scaleEffect(collapsed ? m.collapsedScale : 1)
            // Expanded, the label owns only the middle; the 48 pt slots at
            // either end belong to the menu and reload buttons.
            .frame(width: collapsed ? r.width : max(0, r.width - (isPlaceholder ? m.control : 2 * m.control) - 2 * addressInset), height: r.height)
            .contentShape(.rect)
        }
        .buttonStyle(GlassContentButtonStyle())
        .accessibilityLabel(collapsed ? "Show toolbar, \(address.label)" : "Address, \(address.label)")
    }

    /// A button action that does nothing when the touch was a bar swipe.
    private func unlessSwiped(_ action: @escaping () -> Void) -> () -> Void {
        {
            if swipeMoved { swipeMoved = false } else { action() }
        }
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($swipeDown) { _, down, _ in down = true }
            .onChanged { v in
                guard !chrome.editing, !collapsed else { return }
                swipeMoved = true
                let axis = swipeAxis ?? BarSwipe.axis(v.translation)
                if swipeAxis == nil { swipeAxis = axis }
                switch axis {
                case .horizontal: onSwipeChanged(v.translation.width)
                // Away from the bar's edge into the page opens the grid: up from a bottom bar, down from a top one.
                case towardPage: onSwipeUpChanged(gridTravel(v.translation.height), gridTravel(v.velocity.height))
                default: break
                }
            }
            .onEnded { v in
                let axis = swipeAxis
                swipeAxis = nil
                // After the button under the finger saw this touch-up.
                Task { @MainActor in swipeMoved = false }
                if axis == .horizontal {
                    if chrome.swiping { onSwipeEnded(v.translation.width, v.predictedEndTranslation.width) }
                } else if axis == towardPage {
                    onSwipeUpEnded(gridTravel(v.translation.height), gridTravel(v.velocity.height))
                }
            }
    }

    /// The bar drag that opens the grid: into the page, away from the bar's edge.
    private var towardPage: BarSwipe.Axis { theme.metrics.barEdge == .top ? .down : .up }

    /// A vertical drag as travel into the page (positive), from either edge.
    private func gridTravel(_ dy: CGFloat) -> CGFloat { theme.metrics.barEdge == .top ? dy : -dy }

    // MARK: Progress

    private func updateProgress(loading: Bool) {
        if loading {
            let p = max(0.03, CGFloat(tab?.navigation.progress ?? 0))
            if progressOpacity == 0 {
                progressShown = 0
                progressOpacity = 1
                withAnimation(theme.motion.resolve(.easeOut(duration: 0.25))) { progressShown = p }
            } else {
                withAnimation(theme.motion.resolve(.easeOut(duration: 0.25))) { progressShown = max(progressShown, p) }
            }
        } else if progressOpacity > 0 {
            withAnimation(theme.motion.resolve(.easeOut(duration: 0.2))) { progressShown = 1 } completion: {
                withAnimation(theme.motion.resolve(.easeOut(duration: 0.25))) { progressOpacity = 0 }
            }
        }
    }
}

/// What the toolbar's paged strip shows and reports (`PagedTabStrip`).
struct ToolbarStrip {
    var entries: [StripEntry]
    /// The entry the strip rests on: the active tab, or the New Tab chip while it is picked.
    var activeID: String?
    /// The active tab, whose live page `ChromeState.swipeOffset` moves (the bands slide with it).
    var liveID: String? = nil
    /// A swipe reaches the New Tab chip (`TabsKitDevSwitch.newTabMenuKey`).
    var newTabIsPage = false
    /// The New Tab chip's menu, open while non-nil (`PagedTabStrip.newTabMenu`).
    var newTabMenu: [TabsKitNewTabOption]? = nil
    var onNewTabPick: (TabsKitNewTabOption) -> Void = { _ in }
    var onNewTabMenuDismiss: () -> Void = {}
    /// A tap on the New Tab chip asks it first: true when no tab can be made and the source said
    /// why (`PagedTabStrip.onNewTabUnavailable`).
    var onNewTabUnavailable: () -> Bool = { false }
    /// Bumped to send the strip back to the active chip (a New Tab that failed).
    var restToken: Int
    /// Bumped to open the active chip's drawer as a tap on it does (`PagedTabStrip.drawerToken`).
    var drawerToken: Int = 0
    var onMove: (CGFloat) -> Void
    var onRelease: (Int) -> Void
    /// The quick slide (`TabsKitQuickSlide`); nil: off.
    var quick: QuickSlideContext? = nil
    /// A page swipe's position for the row to follow (`PagedTabStrip.follow`); nil: none.
    var follow: CGFloat? = nil
}

extension ToolbarLayout {
    /// The leading window controls can leave the iPad strip with asymmetric margins.
    func stripCenterX(idiom: UIUserInterfaceIdiom, bandCenter: CGFloat) -> CGFloat {
        idiom == .pad ? (back.maxX + right.minX) / 2 : bandCenter
    }

    /// The paged strip's frame: between Back and Tabs, as Conductor's (a chip is gone by the
    /// side buttons' edge).
    func stripFrame(metrics m: TabsKitTheme.Metrics) -> CGRect {
        CGRect(x: back.maxX + m.gap / 2, y: capsule.minY, width: right.minX - back.maxX - m.gap, height: capsule.height)
    }
}

/// Glass buttons highlight through the interactive glass itself; the
/// label must not dim on press (it would flash during the pill expand).
struct GlassContentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// Safari's page-menu glyph: three left-aligned rounded lines, the last
/// one shorter (16.3 x 12.3 pt, 1.8 pt strokes). Public for a page's own address row (the
/// strip's bottom row), which draws the bar's capsule.
public struct PageMenuGlyph: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let t: CGFloat = 1.8
        let pitch = (rect.height - t) / 2
        var p = Path()
        for (i, frac) in [1.0, 1.0, 0.675].enumerated() {
            p.addRoundedRect(in: CGRect(x: rect.minX, y: rect.minY + CGFloat(i) * pitch, width: rect.width * frac, height: t),
                             cornerSize: CGSize(width: t / 2, height: t / 2))
        }
        return p
    }
}

/// The address field: full text selected on focus, Go key navigates.
struct AddressField: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onGo: (String) -> Void

    func makeUIView(context: Context) -> UITextField {
        let f = UITextField()
        f.font = .systemFont(ofSize: 17)
        f.keyboardType = .webSearch
        f.returnKeyType = .go
        f.autocorrectionType = .no
        f.autocapitalizationType = .none
        f.spellCheckingType = .no
        f.clearButtonMode = .never
        f.textContentType = .URL
        f.placeholder = placeholder
        f.delegate = context.coordinator
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.text = text
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // justification: becomeFirstResponder needs the field in its window,
        // which happens after makeUIView returns (next main-queue turn).
        DispatchQueue.main.async {
            f.becomeFirstResponder()
            f.selectAll(nil)
        }
        return f
    }

    func updateUIView(_ f: UITextField, context: Context) {
        context.coordinator.parent = self
        // Only push external changes (the clear button); echoing our own
        // edits back can drop keystrokes that arrived in between.
        if text != context.coordinator.lastEmitted, f.text != text {
            f.text = text
            context.coordinator.lastEmitted = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: AddressField
        var lastEmitted: String
        init(parent: AddressField) { self.parent = parent; lastEmitted = parent.text }

        @objc func changed(_ f: UITextField) {
            lastEmitted = f.text ?? ""
            parent.text = lastEmitted
        }

        func textFieldShouldReturn(_ f: UITextField) -> Bool {
            parent.onGo(f.text ?? "")
            return false
        }
    }
}
/// Which step a history control takes on a tap.
enum TabsHistoryStep: Hashable { case back, pageBack, forward }

/// A history control's tap (its step) or a row of its menu.
enum TabsHistoryChoice { case step(TabsHistoryStep), item(TabsKitHistoryItem) }

/// A back or forward glyph, as plain values (a history menu's label).
struct TabsHistoryGlyph: View, Equatable {
    let systemName: String
    let size: CGFloat
    let weight: Font.Weight
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Image(systemName: systemName).font(.system(size: size, weight: weight))
            .frame(width: width, height: height)
            .contentShape(.rect)
    }
}

/// A page's back or forward with its history on a long press: a menu whose tap is the step. Its
/// fields are plain values and a kept `MenuActions`, so the toolbar's runs for other tabs' titles
/// and loads skip it and an open history menu holds still (cmux-next-ios/CLAUDE.md, "Menus that
/// hold still").
struct TabsHistoryMenu: View, Equatable {
    let direction: TabsKitHistoryDirection
    let step: TabsHistoryStep
    let items: [TabsKitHistoryItem]
    let glyph: TabsHistoryGlyph
    let actions: MenuActions<TabsHistoryChoice>

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.direction == b.direction && a.step == b.step && a.items == b.items && a.glyph == b.glyph && a.actions === b.actions
    }

    var body: some View {
        let actions = actions
        let step = step
        Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("tabs.history")
            #endif
            ForEach(items) { item in
                Button { actions(.item(item)) } label: {
                    Text(item.title)
                    if !item.subtitle.isEmpty { Text(item.subtitle) }
                }
            }
        } label: {
            glyph
        } primaryAction: {
            actions(.step(step))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
    }
}
#endif
