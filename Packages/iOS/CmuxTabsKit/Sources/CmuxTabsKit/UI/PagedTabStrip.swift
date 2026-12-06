#if os(iOS)
import SwiftUI
import UIKit

/// One page of the paged strip: a tab, or the trailing New Tab chip.
enum StripEntry: Hashable, Identifiable {
    case tab(TabsKitTab)
    case newTab

    var id: String {
        switch self {
        case .tab(let tab): tab.id
        case .newTab: PagedTabStrip.newTabID
        }
    }

    var isNewTab: Bool { if case .newTab = self { true } else { false } }

    /// The chip's view identity (`TabsKitTab.viewID`): a tab that took over another's views keeps
    /// its chip, and its place.
    var viewID: String {
        switch self {
        case .tab(let tab): tab.viewID
        case .newTab: PagedTabStrip.newTabID
        }
    }

    /// The pane the chip's tab is in (`TabsKitTab.stripGroup`); nil for the New Tab chip.
    var group: String? {
        if case .tab(let tab) = self { tab.stripGroup } else { nil }
    }
}

/// A chip the strip draws, at its place in the row (identified by the chip's view identity).
struct StripSlot: Identifiable {
    var index: Int
    var entry: StripEntry
    var id: String { entry.viewID }
}

/// Conductor's horizontal tabs (`TabsKitToolbarStyle.pagedTabs`): every tab of the workspace as
/// glass chips in one row, pane by pane with a thin divider between two panes, the active chip
/// centered on the screen. The row tracks the finger 1:1
/// (rubber-banding past either end), and a release pages it one chip at most (`StripPaging`) on
/// the toolbar's swipe spring. Its position, a fractional page, drives the page under it 1:1
/// while the finger is down (`onMove`); a release or a tapped chip hands the page it goes to to
/// the parent (`onRelease`), which runs the page on the same spring, so strip and page land
/// together. Its ends fade out before Back and Tabs (the soft scroll edge effect).
///
/// A 40+ tab workspace stays cheap: a chip's width comes from its title's text metrics (no
/// measuring pass), every chip's place is worked out once per change (`StripPaging`), and only
/// the chips in view and a screen's width either side are views at all. A tab the Mac opens,
/// closes or moves slides into its new place on the swipe spring (the row keeps the active chip
/// centered); a drag in progress keeps the chip under the finger where it is.
struct PagedTabStrip: View {
    static let newTabID = "tabs.strip.new"

    var entries: [StripEntry]
    var activeID: String?
    var restToken: Int = 0
    /// The strip's frame in the toolbar (screen points), and the screen x the active chip centers
    /// on: the middle of the screen between its side insets.
    var frame: CGRect
    var centerX: CGFloat
    /// The finger moved the strip: the page it shows, as a fractional index into `entries`.
    var onMove: (CGFloat) -> Void
    /// The strip is heading to `entries[index]` on the swipe spring (a release or a tapped chip);
    /// the active page itself when a drag springs back.
    var onRelease: (Int) -> Void
    /// The active chip was tapped: the tab's menu, the drawer that opens out of the chip
    /// (`TabDrawer`), the same for every tab kind, never the address field (Aziz, 2026-12-03). The
    /// rect is the chip's glass capsule in the screen's coordinates.
    var onActiveTap: (CGRect) -> Void
    /// The drawer is open: it draws the active chip's capsule and title itself, so the strip's own
    /// are hidden under it.
    var hidesActive = false
    /// A swipe reaches the New Tab chip (`TabsKitDevSwitch.newTabMenuKey`); else a swipe stops at
    /// the last tab and the New Tab chip only takes a tap.
    var newTabIsPage = false
    /// The New Tab chip's menu, open while non-nil: the new-tab kinds, in a popover anchored to the
    /// chip (Aziz, 2026-12-02: "once we roll to the new tab chip, the new tab chip surfaces a menu
    /// with options to choose from for the new tab").
    var newTabMenu: [TabsKitNewTabOption]? = nil
    var onNewTabPick: (TabsKitNewTabOption) -> Void = { _ in }
    /// The menu went away without a pick (a tap outside it).
    var onNewTabMenuDismiss: () -> Void = {}
    /// The quick slide that jumps many tabs at once (`TabsKitQuickSlide`); nil: off.
    var quick: QuickSlideContext? = nil
    /// A swipe on the page itself is moving it (`ContentPaging`): the fractional page the row
    /// shows, following the page 1:1 and settling with it on the same spring (nil: the row rests
    /// on the active chip, or follows its own drag).
    var follow: CGFloat? = nil

    @Environment(\.tabsKitTheme) private var theme
    /// The entries on screen: `entries`, taken over on the swipe spring when the Mac's list
    /// changes, so a chip slides into its place instead of jumping.
    @State private var shown: [StripEntry]
    /// The row's scroll offset: page `i` is `paging.offset(i)`.
    @State private var x: CGFloat = 0
    /// Where a slide on the spring started and is heading, while it runs: every chip it passes
    /// is drawn, so a jump of many tabs (the quick slide) shows the whole row going by.
    @State private var sliding: ClosedRange<CGFloat>?
    @State private var slideToken = 0
    /// The offset the finger's drag started from (nil: no drag).
    @State private var dragBase: CGFloat?
    /// What the strip last did, for UI tests (its accessibility value).
    @State private var trace = ""
    /// True while the drag gesture is live; SwiftUI resets it when the system cancels the drag (a
    /// navigation swipe that takes the touch), which never calls `onEnded`.
    @GestureState private var dragLive = false
    /// When the last drag, hold or pull lifted, on the touches' own clock (`DragGesture.Value.time`):
    /// a chip's tap whose touch went down before it is that drag's touch; one that went down after
    /// it is a new touch, taken however soon after the lift.
    ///
    /// A gesture's `time` is the touch's own timestamp, seconds since the device started, as a
    /// `Date` (it reads as early 2001), never comparable with `Date()`. Touch times are compared only
    /// with touch times, and `Date()` only with `Date()` (`dragEndedAt`, `lastChipTap`).
    @State private var dragEnded = Date.distantPast
    /// When the last drag, hold or pull lifted, by `Date()`: for a chip button's own action
    /// (VoiceOver's activate), which has no touch time.
    @State private var dragEndedAt = Date.distantPast
    /// When the touch `chipTap` is following went down, on the touches' clock (nil: none).
    @State private var tapStart: Date?
    /// The chip that touch went down on, as the row stood then, whether it was the current tab's,
    /// and whether a chip's button had already acted on it. With the quick slide off the chip's own
    /// button takes the same touch and pages the row before it ends; the chip under the finger at
    /// the end was then the next one over, and a tap on the neighbor paged two tabs
    /// (ChipTabMenuUITests, iPhone 17 Pro, 2026-12-04).
    @State private var tapDown: (index: Int, wasActive: Bool, buttonTook: Bool)?
    /// When the strip's tap last saw a touch, by `Date()`: a chip button's action for that same
    /// touch is the strip's to handle, however late it comes on a busy main thread (VoiceOver's
    /// activate, which no touch precedes, still goes through the button).
    @State private var stripTouchAt = Date.distantPast
    /// When a chip last took a tap, by `Date()`: a chip button's action within `tapDebounce` of it
    /// is the same touch.
    @State private var lastChipTap = Date.distantPast
    /// When a chip's button last acted on its own, by `Date()`. A busy main thread can run the
    /// button's action before the strip's tap sees the touch go down: a touch the strip first sees
    /// within `buttonHolds` of it is the one the button took.
    @State private var buttonActedAt = Date.distantPast
    static let buttonHolds: TimeInterval = 0.5
    /// Bumped by a tap on the New Tab chip while its menu is still on: the menu, if it is on its
    /// way out, opens again once it is gone (`NewTabChipMenu`).
    @State private var newTabMenuAgain = 0
    /// For UI tests (the strip's value): how many touches the strip's tap saw go down, what the
    /// last one did, and how many it lost to a cancel (the system or another gesture took the
    /// touch, and `onEnded` never ran). A tap on a chip that does nothing says here whether the
    /// strip saw it at all, and which guard dropped it.
    @State private var touches = 0
    @State private var touchNote = ""
    @State private var tapCancels = 0
    /// True while `chipTap` follows a touch; SwiftUI resets it when that touch is cancelled.
    @GestureState private var tapLive = false
    static let tapDebounce: TimeInterval = 0.3
    /// How long after the strip's tap saw a touch a chip button's action is that touch's.
    static let stripTouchHolds: TimeInterval = 1.5
    /// The quick slide's hold-and-scrub gesture is live (reset when the system cancels it).
    @GestureState private var scrubLive = false
    /// The drag being tracked is the drawer's pull (`drop`), fixed on its first move.
    @State private var dragPulls: Bool?
    /// The row is gliding to the New Tab chip (a quick slide let go on it): its menu opens when it
    /// arrives.
    @State private var gliding = false

    /// The glide to the New Tab chip after a quick slide: the design system's `spring.smooth`
    /// (240 ms, no bounce: the app moves it, not the finger).
    static let toNewTab: Animation = .spring(duration: 0.24, bounce: 0)

    private var quickMode: TabsKitQuickSlide { quick?.mode ?? .off }
    /// A hold on the strip opens the quick slide (the scrubber, the dock).
    private var holdOpens: Bool { quickMode == .scrub || quickMode == .dock }

    init(entries: [StripEntry], activeID: String?, restToken: Int = 0, frame: CGRect, centerX: CGFloat,
         onMove: @escaping (CGFloat) -> Void, onRelease: @escaping (Int) -> Void, onActiveTap: @escaping (CGRect) -> Void,
         hidesActive: Bool = false, newTabIsPage: Bool = false, newTabMenu: [TabsKitNewTabOption]? = nil,
         onNewTabPick: @escaping (TabsKitNewTabOption) -> Void = { _ in }, onNewTabMenuDismiss: @escaping () -> Void = {},
         quick: QuickSlideContext? = nil, follow: CGFloat? = nil) {
        self.entries = entries
        self.activeID = activeID
        self.restToken = restToken
        self.frame = frame
        self.centerX = centerX
        self.onMove = onMove
        self.onRelease = onRelease
        self.onActiveTap = onActiveTap
        self.hidesActive = hidesActive
        self.newTabIsPage = newTabIsPage
        self.newTabMenu = newTabMenu
        self.onNewTabPick = onNewTabPick
        self.onNewTabMenuDismiss = onNewTabMenuDismiss
        self.quick = quick
        self.follow = follow
        _shown = State(initialValue: entries)
    }

    /// The extra room between the last chip of a pane and the first of the next (the divider
    /// stands in its middle).
    static let paneGap: CGFloat = 12
    /// How much of the New Tab chip shows at the strip's trailing edge while the row has not brought
    /// it in (`StripPaging.heldLastStart`): its "+" whole, at rest on any tab (Aziz, 2026-12-04:
    /// "ensure that a part of it is always visible"). Its title shows only once the strip's end no
    /// longer cuts it (`StripPaging.lastTitleOpacity`).
    static let newTabPeek: CGFloat = 44
    /// The New Tab chip's own soft trailing edge: it is cut softly at the strip's end, as the
    /// terminal's key row cuts its last key, and its "+" stays whole.
    static let newTabEdge: CGFloat = 14
    /// The chips sliding under the held New Tab chip fade out over this many points before its "+".
    static let underNewTabFade: CGFloat = 16
    /// The New Tab chip's title fades in over this many points of the row's travel once the strip's
    /// soft trailing edge no longer reaches it (`StripPaging.lastTitleOpacity`).
    static let newTabTitleRamp: CGFloat = 16

    /// The New Tab chip's place in `shown`: the last chip, when the workspace can make a tab.
    private var newTabIndex: Int? { shown.last?.isNewTab == true ? shown.count - 1 : nil }

    /// The active chip's place in `shown` (nil while the active tab is not on screen yet).
    private var activeSlot: Int? { shown.firstIndex { $0.id == activeID } }
    private var activeIndex: Int { activeSlot ?? 0 }
    /// The active chip's pane (`StripEntry.group`), for the strip's accessibility value.
    private var activePane: String { activeSlot.flatMap { shown[$0].group } ?? "-" }

    private var paging: StripPaging {
        let m = theme.metrics
        var breaks = Set<Int>()
        for i in shown.indices.dropFirst() {
            if let a = shown[i - 1].group, let b = shown[i].group, a != b { breaks.insert(i) }
        }
        return StripPaging(widths: shown.map { width($0) }, gap: m.stripChipGap, anchor: centerX - frame.minX,
                           viewport: frame.width, groupGap: Self.paneGap, breaks: breaks)
    }

    var body: some View {
        let p = paging
        // Where the row is drawn: following a page swipe, or at its own offset.
        let rowX = rowOffset(p)
        let at = p.position(offset: rowX)
        // The chips in view, and a screen's width either side: a page turn or a live change
        // never brings in a chip that was not already laid out.
        let low = min(rowX, sliding?.lowerBound ?? rowX), high = max(rowX, sliding?.upperBound ?? rowX)
        let newTab = newTabIndex
        // The New Tab chip is drawn on its own, held at the trailing edge (below).
        let drawn = p.chips(from: low - frame.width, to: high + 2 * frame.width).filter { $0 != newTab }
        let fade = theme.metrics.stripEdgeFade
        ZStack(alignment: .leading) {
            // Each chip is placed at its own x inside a row as wide as all of them (`StripRow`), so a
            // chip's frame is where it is drawn: a tap on a chip far from the first one reaches it
            // (an offset outside its container's frame drew the chip there but taps missed it).
            StripRow(width: max(frame.width, p.contentWidth), height: frame.height) {
                // A thin divider between two panes, in the middle of the wider gap.
                ForEach(drawn.filter { p.breaks.contains($0) }.map { StripSlot(index: $0, entry: shown[$0]) }) { slot in
                    Capsule()
                        .fill(theme.colors.label.opacity(0.22))
                        .frame(width: 1, height: theme.metrics.stripChipHeight * 0.45)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                        .layoutValue(key: StripRowX.self, value: p.gapCenter(before: slot.index) - 0.5)
                }
                ForEach(drawn.map { StripSlot(index: $0, entry: shown[$0]) }) { slot in
                    chip(slot.entry, index: slot.index, width: p.widths[slot.index],
                         emphasis: max(0, 1 - abs(CGFloat(slot.index) - at)))
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        .layoutValue(key: StripRowX.self, value: p.starts[slot.index])
                }
            }
            .offset(x: -rowX)
            .frame(width: frame.width, height: frame.height, alignment: .leading)
            // The tabs slide under the held New Tab chip, gone before its "+".
            .mask(alignment: .leading) {
                if newTab != nil {
                    NewTabHold(part: .cut, paging: p, offset: rowX, peek: Self.newTabPeek,
                               inset: newTabCut, fade: Self.underNewTabFade, height: frame.height) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    }
                } else {
                    Color.black
                }
            }
            // A chip slides out under Back and Tabs instead of being cut at the strip's edge.
            .mask(StripEdgeFade(width: frame.width, fade: fade))
            if let newTab {
                // Held at the trailing edge with its "+" in view until the row brings it in, then in
                // its place in the row; frame by frame, as the row springs (`NewTabHold`).
                NewTabHold(part: .chip, paging: p, offset: rowX, peek: Self.newTabPeek, height: frame.height) {
                    chip(shown[newTab], index: newTab, width: p.widths[newTab],
                         emphasis: max(0, 1 - abs(CGFloat(newTab) - at)),
                         titleFade: NewTabTitleFade(paging: p, offset: x, peek: Self.newTabPeek,
                                                    inset: theme.metrics.stripChipPadding, edge: Self.newTabEdge,
                                                    ramp: Self.newTabTitleRamp))
                }
                .frame(width: frame.width, height: frame.height, alignment: .leading)
                .mask(StripEdgeFade(width: frame.width, fade: fade, trailing: Self.newTabEdge))
                .transition(.opacity)
            }
        }
        .frame(width: frame.width, height: frame.height, alignment: .leading)
        // One glass capsule held at the anchor: the chips slide under it and it takes the width of
        // the chip in the middle, so only that chip is lit while the row moves (Aziz, 2026-11-28:
        // every chip lighting up during a drag looked wrong).
        .background(alignment: .leading) {
            Capsule()
                .fill(.clear)
                .frame(width: p.highlightWidth(position: at), height: theme.metrics.stripChipHeight)
                .glassEffect(.regular, in: .capsule)
                .offset(x: p.anchor - p.highlightWidth(position: at) / 2)
                .opacity(hidesActive ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // The New Tab chip's menu waits until the row rests on the chip (`NewTabChipMenu`).
        .environment(\.tabsKitNewTabMenuArrived, menuArrived)
        .contentShape(.rect)
        .clipped()
        // `scrub` and `dock`: a hold opens them; a drag that moves first pages as before.
        .highPriorityGesture(scrub.exclusively(before: drag), isEnabled: holdOpens)
        .highPriorityGesture(drag, isEnabled: !holdOpens)
        // A tap that is neither is the chip's (`chipTap`), beside those, never behind them.
        .simultaneousGesture(chipTap)
        #if DEBUG
        // A recording's scripted tap on the active chip (`TabsKitDemo.tabMenu`).
        .onReceive(NotificationCenter.default.publisher(for: TabsKitDemo.tabMenu)) { note in
            if note.userInfo?[TabsKitDemo.openKey] as? Bool != false { onActiveTap(activeCapsule) }
        }
        #endif
        .onChange(of: scrubLive) { _, live in
            guard !live, let q = quick, q.state.phase == .scrubbing || q.state.phase == .docking else { return }
            DispatchQueue.main.async {
                // The system took the touch: close with no jump.
                guard !scrubLive, q.state.phase == .scrubbing || q.state.phase == .docking else { return }
                q.state.frames.stop()
                withAnimation(.easeOut(duration: 0.15)) { q.state.dockOpen = 0 }
                q.state.end()
            }
        }
        .onChange(of: entries) { _, next in take(next) }
        // The row's own offset keeps up with a page swipe it follows, so it rests where the
        // swipe left it when the follow ends (the landed tab's chip, or back on the active one).
        .onChange(of: follow) { _, position in
            guard let position, dragBase == nil else { return }
            x = paging.offset(atPosition: position)
        }
        .onChange(of: activeID) { old, new in
            // The active tab and the list changed together: `take` moves the row.
            guard dragBase == nil, shown.map(\.viewID) == entries.map(\.viewID) else { return }
            if new == Self.newTabID, abs(x - paging.offset(activeIndex)) > 0.5 {
                // Onto the New Tab chip from afar (a quick slide let go on it): the row glides to
                // the chip, and its menu waits until it is there, instead of the row snapping
                // under a menu already open.
                gliding = true
                slide(on: Self.toNewTab) { rest() } done: { gliding = false }
                return
            }
            // Off the New Tab chip (its menu dismissed, or the tab it made opened): roll back on
            // the swipe spring rather than jump.
            if old == Self.newTabID { slide { rest() } } else { rest() }
        }
        .onChange(of: p) { _, _ in if dragBase == nil { rest() } }
        .onChange(of: restToken) { _, _ in slide { rest() } }
        .onChange(of: tapLive) { _, live in
            // A touch `chipTap` followed went away with no `onEnded` (cancelled: the system or
            // another gesture took it). Forget it: its `tapStart` left set made the next touch
            // that touch, held for seconds, and that tap did nothing.
            guard !live else { return }
            DispatchQueue.main.async {
                guard !tapLive, tapStart != nil else { return }
                tapCancels += 1
                tapStart = nil
                tapDown = nil
            }
        }
        .onChange(of: dragLive) { _, live in
            // A cancelled drag leaves `dragBase` set: the row would stop following the active tab.
            // Spring back to the active chip (and the page with it), as a short release would.
            guard !live else { return }
            DispatchQueue.main.async {
                if !dragLive, let q = quick, q.state.phase == .dropping || q.state.phase == .flinging {
                    q.state.end()
                    q.state.trace = "cancelled"
                }
                if !dragLive { dragPulls = nil }
                guard !dragLive, dragBase != nil else { return }
                dragBase = nil
                trace = "cancelled at \(Int(x)) -> \(activeIndex)"
                go(to: activeIndex)
            }
        }
        .onAppear {
            if shown != entries { shown = entries }
            rest()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tabs.strip")
        .accessibilityValue(stripAccessibilityValue(p, rowX: rowX))
    }

    /// The strip's accessibility value, for UI tests: the last drag or tap, whether the row is
    /// `centered` on the active chip (chip frames can trail the row on iOS 27.2), which tab of how
    /// many, the active tab's pane, what the strip's tap did with the last touch, the New Tab menu,
    /// and a quick slide's state. Built in steps here, not as one interpolated expression in `body`:
    /// that one timed out Xcode 26.6's type checker ("unable to type-check this expression in
    /// reasonable time") and broke the iPhone build.
    private func stripAccessibilityValue(_ p: StripPaging, rowX: CGFloat) -> String {
        let rest: String = abs(rowX - p.offset(activeIndex)) < 0.5 ? "centered" : "off"
        var value: String = "\(trace); \(rest) \(activeIndex) of \(shown.count); in \(activePane)"
        value += "; touch \(touches) \(touchNote); tap cancels \(tapCancels)"
        let menu: String = newTabMenu == nil ? "off" : (menuArrived ? "on" : "waiting")
        value += "; new tab menu \(menu)"
        if let quick {
            value += "; quick \(quick.mode.rawValue): \(quick.state.trace)"
        }
        return value
    }

    /// The offset the row is drawn at: the page swipe's position while one moves the page and the
    /// finger is not on the strip itself, else the row's own.
    private func rowOffset(_ p: StripPaging) -> CGFloat {
        guard let follow, dragBase == nil else { return x }
        return p.offset(atPosition: follow)
    }

    /// The row rests on the active chip (not gliding to it, nor about to): the New Tab chip's menu
    /// opens only then. `x` is already the glide's end while it runs, so `gliding` covers that.
    private var menuArrived: Bool { !gliding && abs(x - paging.offset(activeIndex)) < 0.5 }

    /// Puts the active chip in the middle (no animation unless the caller animates). Nothing moves
    /// while the active tab is not on screen yet.
    private func rest() {
        guard let i = activeSlot else { return }
        x = paging.offset(i)
    }

    /// Runs `change` on the swipe spring (or `animation`), drawing every chip between where the
    /// row was and where it goes until the spring settles; then `done`.
    private func slide(on animation: Animation? = nil, _ change: () -> Void, done: @escaping () -> Void = {}) {
        let from = x
        slideToken &+= 1
        let token = slideToken
        withAnimation(theme.motion.resolve(animation ?? theme.motion.swipe), completionCriteria: .logicallyComplete) {
            change()
        } completion: {
            if slideToken == token { sliding = nil }
            done()
        }
        sliding = min(from, x)...max(from, x)
    }

    /// Takes the parent's entries. A tab that came, went or moved (the Mac's list changed):
    /// every chip slides to its new place on the swipe spring, a new chip grows in, a closed one
    /// fades, and the active chip stays centered. During a drag the chip under the finger keeps
    /// its place instead. Only a chip's title or kind changed: taken as it is.
    private func take(_ next: [StripEntry]) {
        guard shown != next else { return }
        let reordered = shown.map(\.viewID) != next.map(\.viewID)
        if let base = dragBase {
            // The chip nearest the finger stays put: the row shifts by as much as it moved.
            let before = paging
            let heldIndex = shown.isEmpty ? nil : min(shown.count - 1, max(0, Int(before.position(offset: x).rounded())))
            let held = heldIndex.map { shown[$0].viewID }
            shown = next
            if let heldIndex, let i = next.firstIndex(where: { $0.viewID == held }) {
                let moved = paging.offset(i) - before.offset(heldIndex)
                x += moved
                dragBase = base + moved
            }
            return
        }
        // Parked on the New Tab chip (a pick in its menu is making the tab): the chip stays,
        // and the parent rolls the row to the new tab when it opens.
        if reordered, activeID != Self.newTabID {
            slide {
                shown = next
                rest()
            }
        } else {
            shown = next
            rest()
        }
    }

    /// A tap on the strip, seen beside the hold and the drag: the chip under the finger. The hold
    /// (`scrub`) is live from touch-down, so as a high-priority gesture it won over the chips' own
    /// buttons, and over any tap chained after it, and a tap on a chip did nothing (Aziz's phone,
    /// DEV 40f58042: "Tapping a tab in the horizontal paged scroll doesn't give me a context
    /// menu"). A touch that lifts within `tapSlop` of where it went down, before a hold could open,
    /// is a tap. The chips' buttons keep VoiceOver's activate.
    private var chipTap: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($tapLive) { _, live, _ in live = true }
            .onChanged { v in
                guard tapStart == nil else { return }
                tapStart = v.time
                touches += 1
                touchNote = "down"
                let buttonTook = Date().timeIntervalSince(buttonActedAt) < Self.buttonHolds
                stripTouchAt = Date()
                // While the row follows a page swipe's settle (`follow`) no chip is the current tab's
                // yet: a tap on the tab the swipe left goes back to it, not to its menu.
                tapDown = stripIndex(at: v.startLocation.x)
                    .flatMap { shown.indices.contains($0) ? $0 : nil }
                    .map { ($0, shown[$0].id == activeID && follow == nil, buttonTook) }
            }
            .onEnded { v in
                let began = tapStart ?? v.time
                let held = v.time.timeIntervalSince(began)
                let down = tapDown
                tapStart = nil
                tapDown = nil
                stripTouchAt = Date()
                guard hypot(v.translation.width, v.translation.height) < Self.tapSlop else {
                    touchNote = "moved"
                    return
                }
                // A chip's button took this very touch before this gesture saw it begin (a busy main
                // thread can hand the touch to the button first) and paged the row: the chip under the
                // finger now is the next one over, and a tap on the neighbor paged two tabs (r12,
                // iPhone 16e and 17 Pro, 2026-12-04: "tap 2 from 0" for a tap on chip 1). This was
                // `lastChipTap < began` (cmux#74680): `Date()` against the touch's own clock, which
                // reads as 2001, so after the strip's first tap it dropped every tap after it, on any
                // chip, the "+" too, until the strip was built again (the tab grid, leaving the
                // workspace). cmux#74924 then let by a tap 1.5 s after the last one, and still
                // dropped the rest.
                // Aziz, 2026-12-04: "the + button at the top is sometimes unresponsive and does
                // nothing. sometimes it works and scrolls there then shows me the options while
                // other times it doesn't react to me".
                guard down?.buttonTook != true else {
                    touchNote = "a chip button took it"
                    return
                }
                guard held < (holdOpens ? Self.holdOpensAfter : Self.tapLongest) else {
                    trace = "tap ignored: held \(String(format: "%.2f", held)) s"
                    touchNote = "held \(String(format: "%.2f", held)) s"
                    return
                }
                // `paging` lays out `shown`, the chips on screen (they trail `entries` while a
                // change animates in).
                guard let down, shown.indices.contains(down.index) else {
                    touchNote = "on no chip"
                    return
                }
                touchNote = tapChip(shown[down.index], index: down.index, wasActive: down.wasActive, touchDown: began)
            }
    }

    /// The chip under `point` (points from the strip's leading edge): the held New Tab chip from
    /// just before its "+" on, where the chips sliding under it are gone (`newTabCut`), else the
    /// row's chip there.
    private func stripIndex(at point: CGFloat) -> Int? {
        let p = paging
        if let n = newTabIndex, let held = p.heldLastStart(offset: x, peek: Self.newTabPeek), point >= held + newTabCut {
            return n
        }
        return p.index(at: point, offset: x)
    }

    /// How far into the held New Tab chip the chips under it are gone, and its tap begins: just
    /// before its "+".
    private var newTabCut: CGFloat { theme.metrics.stripChipPadding - 4 }

    /// How far a tap may wander, in points (the hold's `maximumDistance` is 10).
    static let tapSlop: CGFloat = 10
    /// The hold's `minimumDuration`: a touch held this long opened the quick slide, not a chip.
    static let holdOpensAfter: TimeInterval = 0.3
    /// The longest touch that is still a tap when no hold opens anything.
    static let tapLongest: TimeInterval = 0.6

    /// The glass capsule under the chip in the middle, in the screen's coordinates.
    private var activeCapsule: CGRect {
        let p = paging
        let width = p.highlightWidth(position: p.position(offset: x)), height = theme.metrics.stripChipHeight
        return CGRect(x: frame.minX + p.anchor - width / 2, y: frame.midY - height / 2, width: width, height: height)
    }

    /// A chip's tap: the current tab's chip opens the tab's menu (the New Tab chip, its own menu);
    /// another chip pages to its tab, and a second tap then opens that tab's menu.
    ///
    /// From the strip's tap (`chipTap`): `wasActive`, whether the chip was the current tab's when
    /// the touch went down (a touch that began on a neighbor pages to it, never opens the menu of
    /// the tab it paged to), and `touchDown`, when it went down on the touches' clock. A touch that
    /// went down after the last drag lifted is a new tap and is taken, however soon after the lift:
    /// the row may still spring back from that drag, and the tap goes to its chip. Before, a tap
    /// within 0.25 s of a drag's lift was dropped, a new touch or not.
    ///
    /// From a chip's button (both nil): VoiceOver's activate, or a touch the strip's tap has not
    /// seen. A touch the strip's tap saw is the strip's; one within 0.25 s of a drag's lift is the
    /// drag's; one within `tapDebounce` of the last chip tap is that tap.
    ///
    /// Returns what it did (the strip's `touchNote`, for UI tests).
    @discardableResult
    private func tapChip(_ entry: StripEntry, index: Int, wasActive: Bool? = nil, touchDown: Date? = nil) -> String {
        guard dragBase == nil else { return "ignored: a drag is live" }
        if let touchDown {
            guard touchDown > dragEnded else { return "ignored: the touch of a drag" }
        } else {
            guard Date().timeIntervalSince(stripTouchAt) >= Self.stripTouchHolds else { return "the strip's touch" }
            guard Date().timeIntervalSince(dragEndedAt) > 0.25 else { return "ignored: within 0.25 s of a drag" }
            guard Date().timeIntervalSince(lastChipTap) > Self.tapDebounce else { return "ignored: within the debounce" }
            buttonActedAt = Date()
        }
        lastChipTap = Date()
        let menuOn = newTabMenu == nil ? "" : " (its menu on)"
        if wasActive ?? (entry.id == activeID) {
            if entry.isNewTab {
                if newTabMenu != nil { newTabMenuAgain += 1 }
                go(to: index)
                return "New Tab again\(menuOn)"
            }
            trace = "menu drawer"
            onActiveTap(activeCapsule)
            return "menu"
        }
        trace = "tap \(index) from \(activeIndex)"
        go(to: index)
        return "to \(entry.isNewTab ? "New Tab" : "\(index)")\(menuOn)"
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named(quickSlideSpace))
            .updating($dragLive) { _, live, _ in live = true }
            .onChanged { v in
                if dragPulls == nil {
                    // `drop`: a first move mostly downward is the drawer's pull, not a page.
                    let down = quickMode == .drop && v.translation.height > 0 && abs(v.translation.height) > abs(v.translation.width)
                    dragPulls = down
                    if down { quick?.state.begin(.dropping, hover: nil) }
                }
                if dragPulls == true, let q = quick { return pull(v.location, q) }
                let p = paging
                let base = dragBase ?? x
                if dragBase == nil { dragBase = base }
                // `fling` drags on out onto New Tab; otherwise the last tab is the end.
                let high = quickMode == .fling ? p.offset(shown.count - 1) : p.offset(lastDragPage)
                x = StripPaging.clamp(base - v.translation.width, low: 0, high: high)
                let at = p.position(offset: x)
                if quickMode == .fling, let q = quick {
                    if q.state.phase != .flinging { q.state.begin(.flinging, hover: activeIndex) }
                    q.state.flingPosition = at
                    q.state.setHover(Int(at.rounded()))
                }
                onMove(at)
            }
            .onEnded { v in
                let pulled = dragPulls == true
                dragPulls = nil
                if pulled, let q = quick { return pullEnded(v, q) }
                let p = paging
                let base = dragBase ?? x
                dragBase = nil
                dragEnded = v.time
                dragEndedAt = Date()
                let start = Int(p.position(offset: base).rounded())
                let page: Int
                if quickMode == .fling, let q = quick {
                    let newTab = shown.last?.id == Self.newTabID ? shown.count - 1 : nil
                    page = QuickSlideFling.target(
                        position: p.position(offset: x),
                        projected: p.position(offset: QuickSlideFling.projectedOffset(offset: x, predictedTravel: v.predictedEndTranslation.width - v.translation.width)),
                        velocity: -v.velocity.width, lastTab: lastTabPage, newTab: newTab)
                    q.state.end()
                    q.state.trace = "fling from \(start) v \(Int(-v.velocity.width)) -> \(page) of \(shown.count) ticks \(q.state.ticks)"
                    if abs(page - start) > 1 { q.state.didJump() }
                } else {
                    page = min(lastDragPage, p.target(start: start, projected: base - v.predictedEndTranslation.width, velocity: -v.velocity.width))
                }
                trace = "release from \(start) at \(Int(x)) v \(Int(-v.velocity.width)) -> \(page)"
                go(to: page)
            }
    }

    // MARK: Quick slide

    /// `scrub`: hold the strip still for a moment, then slide along it; lift on a tab.
    private var scrub: some Gesture {
        LongPressGesture(minimumDuration: Self.holdOpensAfter, maximumDistance: Self.tapSlop)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(quickSlideSpace)))
            .updating($scrubLive) { _, live, _ in live = true }
            .onChanged { value in
                guard let q = quick else { return }
                switch value {
                // The hold is done (a long press's own change fires at touch-down, so not there).
                case .second(true, nil):
                    openHold(q, finger: nil)
                case .second(true, let drag?):
                    openHold(q, finger: drag.location)
                    q.state.finger = drag.location
                    if q.mode == .dock {
                        // The fisheye follows the finger on a spring (Reduce Motion: it is the finger);
                        // at a screen edge a long row scrolls on.
                        q.state.dockFollow(drag.location.x, geometry: q.geometry)
                    } else {
                        q.state.setHover(q.geometry.scrubTrack.index(at: drag.location.x))
                    }
                default:
                    break
                }
            }
            .onEnded { value in
                guard let q = quick, q.state.phase == .scrubbing || q.state.phase == .docking else { return }
                q.state.edgeScroller.stop()
                let track = q.mode == .dock ? q.geometry.dockTrack : q.geometry.scrubTrack
                // The dock's track is scrolled under the finger (`QuickSlideState.dockScroll`).
                let scroll = q.mode == .dock ? q.state.dockScroll : 0
                let index: Int = if case .second(true, let drag?) = value {
                    track.index(at: drag.location.x + scroll)
                } else {
                    q.state.hover ?? activeIndex
                }
                if case .second(true, let drag?) = value { dragEnded = drag.time }
                dragEndedAt = Date()
                let frames = q.state.frames.stop()
                q.state.trace = "\(q.mode.rawValue) -> \(index) of \(shown.count) ticks \(q.state.ticks) detents \(q.state.detents) | \(frames)"
                    + (q.state.previews.map { " | \($0.summary) scroll \(Int(q.state.dockScroll))" } ?? "")
                if q.mode == .dock {
                    // The layer grows the preview into the page, then jumps (`QuickSlideLayer.land`),
                    // from the card's rect in the last frame drawn: where it is on the screen now.
                    q.state.didJump()
                    q.state.landFrom = q.state.landRecorder.docked
                    q.state.landingTarget = index
                    q.state.phase = .landing
                    return
                }
                q.state.end()
                if index != activeIndex {
                    q.state.didJump()
                    q.onJump(index)
                }
            }
    }

    /// The hold finished: the scrubber or the dock opens once, counting frames from here.
    private func openHold(_ q: QuickSlideContext, finger: CGPoint?) {
        let phase: QuickSlideState.Phase = q.mode == .dock ? .docking : .scrubbing
        guard q.state.phase != phase else { return }
        // A hold while the card lands takes over: the landing's later steps stop, and the card goes
        // back into the dock on the dock's spring from wherever it is (`QuickSlideLayer.land`).
        let interrupting = q.state.phase == .landing
        if interrupting { q.state.interruptLanding() }
        // The dock opens over a page at rest: its preview of that tab is the screen as it is now.
        if q.mode == .dock, q.state.phase == .idle { q.state.previews?.captureActive() }
        q.state.begin(phase, hover: activeIndex)
        q.state.frames.start()
        guard q.mode == .dock else { return }
        let lastTab = shown.lastIndex { !$0.isNewTab } ?? 0
        q.state.detentIndices = [0, lastTab, shown.count - 1]
        let fisheye = q.geometry.dockFisheye
        // A row longer than the screen opens scrolled to the tab the strip shows.
        let scroll = q.geometry.dockScroll.centered(on: activeIndex)
        var t = Transaction()
        t.disablesAnimations = true
        // It opens centered on the tab the strip shows, wherever the finger came down.
        withTransaction(t) {
            q.state.dockScroll = scroll
            q.state.dockFocus = fisheye.track.center(of: activeIndex) - scroll
            if !interrupting { q.state.landProgress = 0 }
            q.state.landingTarget = nil
            q.state.landFrom = nil
        }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 0.78)) {
            q.state.dockOpen = 1
            if interrupting { q.state.landProgress = 0 }
            if let finger { q.state.dockFocus = fisheye.focus(forFinger: finger.x + scroll) - scroll }
        }
    }

    /// `drop`: the finger pulled the strip down and slides over the drawer's tiles.
    private func pull(_ location: CGPoint, _ q: QuickSlideContext) {
        q.state.finger = location
        q.state.setHover(q.geometry.dropGrid.index(at: location))
    }

    /// The pull lifted: on a tile it jumps there; a short pull leaves the drawer open for taps;
    /// a long one that lifts on no tile closes it.
    private func pullEnded(_ v: DragGesture.Value, _ q: QuickSlideContext) {
        dragEnded = v.time
        dragEndedAt = Date()
        if let index = q.geometry.dropGrid.index(at: v.location) {
            q.state.trace = "drop -> \(index) of \(shown.count) ticks \(q.state.ticks)"
            q.state.end()
            q.state.didJump()
            q.onJump(index)
        } else if v.location.y < q.geometry.dropGrid.frame.minY {
            q.state.begin(.dropOpen, hover: nil)
            q.state.trace = "drop open"
        } else {
            q.state.end()
            q.state.trace = "drop cancelled"
        }
    }

    /// Springs the row to `index` and tells the parent, which springs the page with it. While the
    /// row follows a page swipe's settle (`follow`) the page carries it: the parent lands that
    /// swipe first when the tap is the New Tab chip's, and the row then glides on to the chip.
    private func go(to index: Int) {
        if follow == nil { slide { x = paging.offset(index) } }
        // The parent's index of that chip (the same one, unless the Mac's list just changed).
        let id = shown.indices.contains(index) ? shown[index].viewID : nil
        onRelease(entries.firstIndex { $0.viewID == id } ?? index)
    }

    /// VoiceOver's value for the chip at `index`: "Current tab", or how far left or right of it.
    private func position(of index: Int) -> LocalizedStringKey {
        let d = index - activeIndex
        if d == 0 { return "Current tab" }
        return d < 0 ? "\(abs(d)) to the left" : "\(d) to the right"
    }

    /// The last page a drag reaches: the New Tab chip after the last tab (`newTabIsPage`; Aziz,
    /// 2026-12-01: "the new tab functionality comes up after the last tab"), else the last tab.
    private var lastDragPage: Int {
        let last = shown.count - 1
        if !newTabIsPage, last > 0, case .newTab = shown[last] { return last - 1 }
        return max(0, last)
    }

    /// The last real tab's page (New Tab, a page or not, comes after it).
    private var lastTabPage: Int {
        let last = shown.count - 1
        if last > 0, case .newTab = shown[last] { return last - 1 }
        return max(0, last)
    }

    private var chipMaxWidth: CGFloat {
        StripPaging.chipMaxWidth(viewport: frame.width, gap: theme.metrics.stripChipGap, cap: theme.metrics.stripChipMaxWidth)
    }

    /// A chip's width, from its title's and its symbol's own metrics (no measuring pass: a chip
    /// off screen has its place before it is drawn, so nothing moves when it comes into view).
    /// A title too long for `chipMaxWidth` truncates.
    private func width(_ entry: StripEntry) -> CGFloat {
        let m = theme.metrics
        let (title, symbol, symbolSize, weight): (String, String, CGFloat, UIFont.Weight) = switch entry {
        case .tab(let tab): (tab.title.isEmpty ? "Untitled" : tab.title, tab.systemImage, m.stripChipFont - 1, .medium)
        case .newTab: ("New Tab", "plus", m.stripChipFont + 2, .regular)
        }
        let natural = 2 * m.stripChipPadding + ChipMetrics.symbolWidth(symbol, size: symbolSize, weight: weight)
            + m.stripChipIconGap + ChipMetrics.textWidth(title, size: m.stripChipFont) + ChipMetrics.slack
        return min(chipMaxWidth, natural.rounded(.up))
    }

    // MARK: Chips

    /// `titleFade`: the New Tab chip's title, shown only where the strip's end does not cut it
    /// (`NewTabTitleFade`); the "+" keeps its place either way.
    @ViewBuilder private func chip(_ entry: StripEntry, index: Int, width: CGFloat, emphasis: CGFloat,
                                   titleFade: NewTabTitleFade = .shown) -> some View {
        let m = theme.metrics
        let isActive = entry.id == activeID
        Button {
            tapChip(entry, index: index)
        } label: {
            HStack(spacing: m.stripChipIconGap) {
                switch entry {
                case .tab(let tab):
                    Image(systemName: tab.systemImage)
                        .font(.system(size: m.stripChipFont - 1, weight: .medium))
                        .opacity(0.75)
                    Text(tab.title.isEmpty ? "Untitled" : tab.title)
                        .font(.system(size: m.stripChipFont, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                case .newTab:
                    Image(systemName: "plus")
                        .font(.system(size: m.stripChipFont + 2, weight: .regular))
                    Text("New Tab")
                        .font(.system(size: m.stripChipFont, weight: .medium))
                        .lineLimit(1)
                        .modifier(titleFade)
                }
            }
            .foregroundStyle(theme.colors.label)
            .padding(.horizontal, m.stripChipPadding)
            .frame(width: width, height: m.stripChipHeight)
            .contentShape(.capsule)
        }
        .buttonStyle(GlassContentButtonStyle())
        // Every touch is the strip's tap's (`chipTap`), which picks the chip under the finger as the
        // row stood at touch-down (`stripIndex`); the button keeps VoiceOver's activate. With the
        // quick slide off (Release's default) no hold takes the touch, and the buttons acted on it
        // before the strip's tap saw it go down: the topmost button under the finger won, so a tap
        // on the chip showing beside the held New Tab chip opened New Tab ("tap 9 from 0",
        // PagedTabStripUITests.testChipTapQuickSlideOff and ChipTabMenuUITests'
        // testChipMenuQuickSlideOff, failing on feat-cmux-next since cmux#74680), and on a busy
        // simulator a button's page and the strip's tap could both act on one touch.
        .allowsHitTesting(false)
        // No glass of its own: the strip's one highlight sits under the chip in the middle. A chip's
        // title brightens as it nears the middle and dims as it leaves, active or not. The New Tab
        // chip always shows at the trailing edge, held there until the row brings it in (Aziz,
        // 2026-12-04: "the new tab chip is pretty unobvious to the user unless they scroll here"),
        // and never dimmed like a neighbor: a faint "+" read as a disabled control (2026-12-03).
        .opacity(isActive && hidesActive ? 0 : entry.isNewTab ? 0.85 + 0.15 * Double(emphasis) : 0.38 + 0.62 * Double(emphasis))
        .frame(width: width)
        .accessibilityIdentifier(entry.id == Self.newTabID ? Self.newTabID : "tabs.strip.chip.\(entry.id)")
        .accessibilityLabel(label(entry))
        // Where the chip sits from the current tab. It changes on every page, and that is what makes
        // iOS 27.2 refresh each chip's accessibility frame: a chip whose attributes stayed the same kept
        // the frame of where the row first rested, so VoiceOver (and taps by frame) hit the wrong chip.
        .accessibilityValue(Text(position(of: index)))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .modifier(NewTabChipMenu(isNewTab: entry.isNewTab, options: entry.isNewTab && isActive ? newTabMenu : nil,
                                 again: newTabMenuAgain, onPick: onNewTabPick, onDismiss: onNewTabMenuDismiss))
    }

    private func label(_ entry: StripEntry) -> String {
        switch entry {
        case .tab(let tab): tab.title.isEmpty ? "Untitled" : tab.title
        case .newTab: "New Tab"
        }
    }
}

/// The paged strip's row (`PagedTabStrip`): `width` wide, each subview's leading edge at its
/// `StripRowX` and its middle on the row's middle. A chip moved to a new x animates there with the
/// transaction that moved it.
struct StripRow: Layout {
    var width: CGFloat
    var height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            subview.place(at: CGPoint(x: bounds.minX + subview[StripRowX.self], y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(size))
        }
    }
}

/// A subview's leading edge in the strip's row (`StripRow`), in the row's coordinates.
struct StripRowX: LayoutValueKey {
    static let defaultValue: CGFloat = 0
}

/// A chip's text and symbol widths, measured once per title (a 40+ tab row asks for every chip's
/// width whenever the row changes).
@MainActor
enum ChipMetrics {
    /// Room past the measured content, so SwiftUI's own text layout never truncates a title that fits.
    static let slack: CGFloat = 4
    private static var texts: [String: CGFloat] = [:]
    private static var symbols: [String: CGFloat] = [:]

    static func textWidth(_ text: String, size: CGFloat) -> CGFloat {
        let key = "\(size)|\(text)"
        if let width = texts[key] { return width }
        if texts.count > 2000 { texts.removeAll() }
        let width = (text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: .medium)]).width
        texts[key] = width
        return width
    }

    static func symbolWidth(_ name: String, size: CGFloat, weight: UIFont.Weight) -> CGFloat {
        let key = "\(size)|\(weight.rawValue)|\(name)"
        if let width = symbols[key] { return width }
        let symbolWeight: UIImage.SymbolWeight = weight == .regular ? .regular : .medium
        let image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: symbolWeight))
        let width = image?.size.width ?? size * 1.2
        symbols[key] = width
        return width
    }
}

/// The New Tab chip's menu: a popover anchored to the chip, one row per new-tab kind (the rows
/// the New Tab page offered before it). Picking a row closes it and makes that tab; a tap outside closes it.
///
/// While the popover shows it takes every tap outside it, so a tap reaches the chip with its menu
/// still on only while the popover leaves: UIKit takes it off the screen at once but reports the
/// dismissal (the binding's `false`) when its animation ends, 0.3 to 0.6 s later on an iPhone 17 Pro
/// simulator, and until then the strip stays parked on the chip with its menu on. Such a tap
/// (`again`, bumped by the strip) opens the menu again once the dismissal ends, instead of doing
/// nothing (NewTabPlusTapUITests' `afterClose` taps).
///
/// Rows follow the system menu: the body text style at the person's text size, a title that wraps
/// instead of being cut ("New Agent Chat With…" lost "With…" to an ellipsis; Aziz, 2026-12-03), an
/// icon column that scales with the text, and a wider menu at the accessibility sizes. Too many rows
/// for the screen scroll.
struct NewTabChipMenu: ViewModifier {
    static let identifier = "tabs.newTabMenu"

    var isNewTab: Bool
    var options: [TabsKitNewTabOption]?
    /// Bumped by a tap on the chip while `options` is non-nil.
    var again = 0
    var onPick: (TabsKitNewTabOption) -> Void
    var onDismiss: () -> Void
    /// The menu has been on screen since `options` came: a tap then finds it leaving, not coming.
    @State private var shown = false
    /// A tap on the chip came while the menu was leaving: it opens again when the dismissal ends.
    @State private var reopen = false
    /// Off for the one update between a dismissal and the menu opening again.
    @State private var between = false
    /// The row rests on the chip (`PagedTabStrip.menuArrived`): it is not gliding to it.
    @Environment(\.tabsKitNewTabMenuArrived) private var arrived

    @Environment(\.tabsKitTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var iconColumn: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 48

    func body(content: Content) -> some View {
        if isNewTab {
            content.popover(isPresented: Binding(get: { options != nil && arrived && !between }, set: { if !$0 { dismissed() } }),
                            attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                menu.presentationCompactAdaptation(.popover)
                    .onAppear { shown = true }
            }
            .onChange(of: again) { _, _ in if shown, options != nil { reopen = true } }
            .onChange(of: options == nil) { _, closed in
                if closed { shown = false; reopen = false }
            }
        } else {
            content
        }
    }

    /// UIKit took the popover down. A tap on the chip while it left opens it again (the strip is
    /// still parked on the chip, its menu on); otherwise the parent closes the menu.
    private func dismissed() {
        shown = false
        guard reopen, options != nil else { return onDismiss() }
        reopen = false
        between = true
        DispatchQueue.main.async { between = false }
    }

    /// The menu's width: the system menu's at the standard sizes, wider at the accessibility sizes
    /// (a narrow phone's width less the popover's margins at most).
    static func width(accessibilitySize: Bool) -> CGFloat {
        accessibilitySize ? 343 : 270
    }

    private var menu: some View {
        ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: Self.width(accessibilitySize: typeSize.isAccessibilitySize))
        .onAppear { StripProbe.note { log, now in log.newTabMenuShown(keeping: StripProbe.shared?.keptID, at: now) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(Self.identifier)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(Array((options ?? []).enumerated()), id: \.element.id) { index, option in
                if index > 0 { Divider().padding(.leading, 16 + iconColumn + 14) }
                Button { onPick(option) } label: {
                    HStack(spacing: 14) {
                        Image(systemName: option.systemImage)
                            .font(.body)
                            .frame(width: iconColumn)
                        Text(option.title)
                            .font(.body)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(theme.colors.label)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .frame(minHeight: rowHeight)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(Self.identifier).\(option.id)")
            }
        }
        .padding(.vertical, 6)
    }
}

extension EnvironmentValues {
    /// The strip rests on the New Tab chip, not gliding to it after a quick slide let go on it: the
    /// chip's menu opens only then (`PagedTabStrip.menuArrived`).
    @Entry var tabsKitNewTabMenuArrived = true
}

/// The strip's ends fade out over `fade` points (the trailing end over `trailing`, when given), so
/// a chip slides out under Back and Tabs instead of being cut at the strip's edge.
struct StripEdgeFade: View {
    var width: CGFloat
    var fade: CGFloat
    var trailing: CGFloat? = nil

    var body: some View {
        let lead = width > 0 ? min(0.45, fade / width) : 0
        let trail = width > 0 ? min(0.45, (trailing ?? fade) / width) : 0
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: lead),
            .init(color: .black, location: 1 - trail),
            .init(color: .clear, location: 1),
        ], startPoint: .leading, endPoint: .trailing)
    }
}

/// The New Tab chip's title, faded frame by frame from the row's animatable offset as `NewTabHold`
/// places the chip (`StripPaging.lastTitleOpacity`): held or beside the current tab the chip is its
/// "+" alone, and the title fades in as the row brings the whole chip in.
/// Nonisolated: `Animatable` is a nonisolated protocol; only the body runs on the main actor.
nonisolated struct NewTabTitleFade: ViewModifier, Animatable {
    var paging: StripPaging
    var offset: CGFloat
    var peek: CGFloat
    var inset: CGFloat
    var edge: CGFloat
    var ramp: CGFloat

    /// Always shown (no row: `lastTitleOpacity` is 1).
    static let shown = NewTabTitleFade(paging: StripPaging(widths: [], gap: 0, anchor: 0, viewport: 0), offset: 0,
                                       peek: 0, inset: 0, edge: 0, ramp: 0)

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    @MainActor func body(content: Content) -> some View {
        content.opacity(paging.lastTitleOpacity(offset: offset, peek: peek, inset: inset, edge: edge, ramp: ramp))
    }
}

/// The New Tab chip held at the strip's trailing edge (`StripPaging.heldLastStart`), laid out
/// frame by frame: `offset` (the row's scroll offset) is animatable, so while the row springs to a
/// page the chip stays held, then rides in with the row exactly as the row moves.
/// `.chip` places its subview's leading edge there. `.cut` is the mask of the chips sliding under
/// it: its first subview covers the strip up to `fade` points before `inset` points into the held
/// chip, its second (a gradient to clear) those `fade` points.
struct NewTabHold: Layout {
    enum Part { case chip, cut }

    var part: Part
    var paging: StripPaging
    var offset: CGFloat
    var peek: CGFloat
    var inset: CGFloat = 0
    var fade: CGFloat = 0
    var height: CGFloat

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: paging.viewport, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let start = paging.heldLastStart(offset: offset, peek: peek) ?? bounds.width
        switch part {
        case .chip:
            for subview in subviews {
                subview.place(at: CGPoint(x: bounds.minX + start, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(subview.sizeThatFits(.unspecified)))
            }
        case .cut:
            let end = min(bounds.width, max(0, start + inset))
            let solid = max(0, end - fade)
            for (i, subview) in subviews.enumerated() {
                let (x, width) = i == 0 ? (CGFloat(0), solid) : (solid, end - solid)
                subview.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY), anchor: .topLeading,
                              proposal: ProposedViewSize(width: width, height: bounds.height))
            }
        }
    }
}
#endif
