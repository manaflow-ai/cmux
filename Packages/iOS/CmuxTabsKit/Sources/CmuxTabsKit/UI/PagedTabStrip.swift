#if os(iOS)
import SwiftUI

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
    /// its chip, and its measured width.
    var viewID: String {
        switch self {
        case .tab(let tab): tab.viewID
        case .newTab: PagedTabStrip.newTabID
        }
    }
}

/// Conductor's horizontal tabs (`TabsKitToolbarStyle.pagedTabs`): the active tab's pane's tabs as
/// glass chips in one row, the active chip centered on the screen. The row tracks the finger 1:1
/// (rubber-banding past either end), and a release pages it one chip at most (`StripPaging`) on
/// the toolbar's swipe spring. Its position, a fractional page, drives the page under it 1:1
/// while the finger is down (`onMove`); a release or a tapped chip hands the page it goes to to
/// the parent (`onRelease`), which runs the page on the same spring, so strip and page land
/// together. Its ends fade out before Back and Tabs (the soft scroll edge effect).
struct PagedTabStrip: View {
    static let newTabID = "tabs.strip.new"

    var entries: [StripEntry]
    var activeID: String?
    var restToken: Int = 0
    /// The strip's frame in the toolbar (screen points) and the screen width: the active chip is
    /// centered on the screen.
    var frame: CGRect
    var screenWidth: CGFloat
    /// The finger moved the strip: the page it shows, as a fractional index into `entries`.
    var onMove: (CGFloat) -> Void
    /// The strip is heading to `entries[index]` on the swipe spring (a release or a tapped chip);
    /// the active page itself when a drag springs back.
    var onRelease: (Int) -> Void
    /// The active chip was tapped and its native menu could not come up: the host's own menu.
    var onActiveTap: () -> Void
    /// The active tab's menu, opened natively from its chip by a tap (`ChipMenuAnchor`): the same
    /// menu for every tab kind, never the address field (Aziz, 2026-12-03). Empty: `onActiveTap`.
    var activeMenu: () -> [[TabsKitMenuItem]] = { [] }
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

    @Environment(\.tabsKitTheme) private var theme
    @State private var widths: [String: CGFloat] = [:]
    /// The row's scroll offset: page `i` is `paging.offset(i)`.
    @State private var x: CGFloat = 0
    /// The offset the finger's drag started from (nil: no drag).
    @State private var dragBase: CGFloat?
    /// What the strip last did, for UI tests (its accessibility value).
    @State private var trace = ""
    /// True while the drag gesture is live; SwiftUI resets it when the system cancels the drag (a
    /// navigation swipe that takes the touch), which never calls `onEnded`.
    @GestureState private var dragLive = false
    /// When the last drag ended: a chip's tap that lands with a drag's release is the drag's.
    @State private var dragEnded = Date.distantPast
    /// Bumped by each tap on the active chip: its menu anchor presents the tab's menu.
    @State private var menuRequest = 0
    /// When the touch `chipTap` is following went down (nil: none).
    @State private var tapStart: Date?
    /// The chip that touch went down on, as the row stood then, and whether it was the current
    /// tab's. With the quick slide off the chip's own button takes the same touch and pages the
    /// row before it ends; the chip under the finger at the end was then the next one over, and a
    /// tap on the neighbor paged two tabs (ChipTabMenuUITests, iPhone 17 Pro, 2026-12-04).
    @State private var tapDown: (index: Int, wasActive: Bool)?
    /// When the strip's tap last saw a touch: a chip button's action for that same touch is the
    /// strip's to handle, however late it comes on a busy main thread (VoiceOver's activate, which
    /// no touch precedes, still goes through the button).
    @State private var stripTouchAt = Date.distantPast
    /// When a chip last took a tap (`tapChip`).
    @State private var lastChipTap = Date.distantPast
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

    private var activeIndex: Int { entries.firstIndex { $0.id == activeID } ?? 0 }

    private var paging: StripPaging {
        let m = theme.metrics
        return StripPaging(widths: entries.map { widths[$0.viewID] ?? estimate($0) }, gap: m.stripChipGap,
                           anchor: screenWidth / 2 - frame.minX, viewport: frame.width)
    }

    var body: some View {
        let p = paging
        let at = p.position(offset: x)
        HStack(spacing: theme.metrics.stripChipGap) {
            ForEach(Array(entries.enumerated()), id: \.element.viewID) { index, entry in
                chip(entry, index: index, emphasis: max(0, 1 - abs(CGFloat(index) - at)))
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { w in
                        if widths[entry.viewID] != w { widths[entry.viewID] = w }
                    }
            }
        }
        .fixedSize()
        .offset(x: p.leadingPad - x)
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
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // The New Tab chip's menu waits until the row rests on the chip (`NewTabChipMenu`).
        .environment(\.tabsKitNewTabMenuArrived, menuArrived)
        .contentShape(.rect)
        .clipped()
        .mask(StripEdgeFade(width: frame.width, fade: theme.metrics.stripEdgeFade))
        // `scrub` and `dock`: a hold opens them; a drag that moves first pages as before.
        .highPriorityGesture(scrub.exclusively(before: drag), isEnabled: holdOpens)
        .highPriorityGesture(drag, isEnabled: !holdOpens)
        // A tap that is neither is the chip's (`chipTap`), beside those, never behind them.
        .simultaneousGesture(chipTap)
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
        .onChange(of: activeID) { old, new in
            guard dragBase == nil else { return }
            if new == Self.newTabID, abs(x - paging.offset(activeIndex)) > 0.5 {
                // Onto the New Tab chip from afar (a quick slide let go on it): the row glides to
                // the chip, and its menu waits until it is there, instead of the row snapping
                // under a menu already open.
                gliding = true
                withAnimation(theme.motion.resolve(Self.toNewTab)) { rest() } completion: { gliding = false }
                return
            }
            // Off the New Tab chip (its menu dismissed, or the tab it made opened): roll back on
            // the swipe spring rather than jump.
            // The tab a pick made sits where the New Tab chip was, so the row moves only by the
            // difference, on the page's own 240 ms step (`Motion.newTab`), beside its slide.
            if old == Self.newTabID { withAnimation(theme.motion.resolve(theme.motion.newTab)) { rest() } } else { rest() }
        }
        .onChange(of: p) { _, _ in if dragBase == nil { rest() } }
        .onChange(of: restToken) { _, _ in withAnimation(theme.motion.resolve(theme.motion.swipe)) { rest() } }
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
        .onAppear { rest() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tabs.strip")
        // The last drag or tap, and where the row rests: `centered` when its offset puts the active
        // chip in the middle of the screen (UI tests read it; chip frames can trail the row on iOS 27.2).
        .accessibilityValue("\(trace); \(abs(x - p.offset(activeIndex)) < 0.5 ? "centered" : "off") \(activeIndex)"
                            + (quick.map { "; quick \($0.mode.rawValue): \($0.state.trace)" } ?? ""))
    }

    /// The row rests on the active chip (not gliding to it, nor about to): the New Tab chip's menu
    /// opens only then. `x` is already the glide's end while it runs, so `gliding` covers that.
    private var menuArrived: Bool { !gliding && abs(x - paging.offset(activeIndex)) < 0.5 }

    /// Puts the active chip in the middle (no animation unless the caller animates).
    private func rest() { x = paging.offset(activeIndex) }

    /// A tap on the strip, seen beside the hold and the drag: the chip under the finger. The hold
    /// (`scrub`) is live from touch-down, so as a high-priority gesture it won over the chips' own
    /// buttons, and over any tap chained after it, and a tap on a chip did nothing (Aziz's phone,
    /// DEV 40f58042: "Tapping a tab in the horizontal paged scroll doesn't give me a context
    /// menu"). A touch that lifts within `tapSlop` of where it went down, before a hold could open,
    /// is a tap. The chips' buttons keep VoiceOver's activate.
    private var chipTap: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { v in
                guard tapStart == nil else { return }
                tapStart = v.time
                stripTouchAt = Date()
                tapDown = paging.index(at: v.startLocation.x, offset: x)
                    .flatMap { entries.indices.contains($0) ? ($0, entries[$0].id == activeID) : nil }
            }
            .onEnded { v in
                let held = v.time.timeIntervalSince(tapStart ?? v.time)
                let down = tapDown
                tapStart = nil
                tapDown = nil
                stripTouchAt = Date()
                guard hypot(v.translation.width, v.translation.height) < Self.tapSlop else { return }
                guard held < (holdOpens ? Self.holdOpensAfter : Self.tapLongest) else {
                    trace = "tap ignored: held \(String(format: "%.2f", held)) s"
                    return
                }
                guard let down, entries.indices.contains(down.index) else { return }
                tapChip(entries[down.index], index: down.index, wasActive: down.wasActive)
            }
    }

    /// How far a tap may wander, in points (the hold's `maximumDistance` is 10).
    static let tapSlop: CGFloat = 10
    /// The hold's `minimumDuration`: a touch held this long opened the quick slide, not a chip.
    static let holdOpensAfter: TimeInterval = 0.3
    /// The longest touch that is still a tap when no hold opens anything.
    static let tapLongest: TimeInterval = 0.6

    /// A chip's tap: the current tab's chip opens the tab's menu (the New Tab chip, its own menu);
    /// another chip pages to its tab, and a second tap then opens that tab's menu. A chip's button
    /// and the strip's `chipTap` can both see one touch: the second within `tapDebounce` is the same.
    /// `wasActive`: whether the chip was the current tab's when the touch went down (the strip's
    /// tap); a touch that began on a neighbor pages to it, never opens the menu of the tab it
    /// paged to.
    private func tapChip(_ entry: StripEntry, index: Int, wasActive: Bool? = nil) {
        // The chip's button (`wasActive` nil) for a touch the strip's tap is handling.
        if wasActive == nil, Date().timeIntervalSince(stripTouchAt) < Self.stripTouchHolds { return }
        guard dragBase == nil, Date().timeIntervalSince(dragEnded) > 0.25,
              Date().timeIntervalSince(lastChipTap) > Self.tapDebounce else { return }
        lastChipTap = Date()
        if wasActive ?? (entry.id == activeID) {
            if entry.isNewTab { go(to: index) } else { trace = "menu tap"; menuRequest += 1 }
        } else {
            trace = "tap \(index) from \(activeIndex)"
            go(to: index)
        }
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
                let high = quickMode == .fling ? p.offset(entries.count - 1) : p.offset(lastDragPage)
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
                dragEnded = Date()
                let start = Int(p.position(offset: base).rounded())
                let page: Int
                if quickMode == .fling, let q = quick {
                    let newTab = entries.last?.id == Self.newTabID ? entries.count - 1 : nil
                    page = QuickSlideFling.target(
                        position: p.position(offset: x),
                        projected: p.position(offset: QuickSlideFling.projectedOffset(offset: x, predictedTravel: v.predictedEndTranslation.width - v.translation.width)),
                        velocity: -v.velocity.width, lastTab: lastTabPage, newTab: newTab)
                    q.state.end()
                    q.state.trace = "fling from \(start) v \(Int(-v.velocity.width)) -> \(page) of \(entries.count) ticks \(q.state.ticks)"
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
                dragEnded = Date()
                let frames = q.state.frames.stop()
                q.state.trace = "\(q.mode.rawValue) -> \(index) of \(entries.count) ticks \(q.state.ticks) detents \(q.state.detents) | \(frames)"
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
        q.state.begin(phase, hover: activeIndex)
        q.state.frames.start()
        guard q.mode == .dock else { return }
        let lastTab = entries.lastIndex { !$0.isNewTab } ?? 0
        q.state.detentIndices = [0, lastTab, entries.count - 1]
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
        dragEnded = Date()
        if let index = q.geometry.dropGrid.index(at: v.location) {
            q.state.trace = "drop -> \(index) of \(entries.count) ticks \(q.state.ticks)"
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

    /// Springs the row to `index` and tells the parent, which springs the page with it.
    private func go(to index: Int) {
        withAnimation(theme.motion.resolve(theme.motion.swipe)) {
            x = paging.offset(index)
        }
        onRelease(index)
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
        let last = entries.count - 1
        if !newTabIsPage, last > 0, case .newTab = entries[last] { return last - 1 }
        return max(0, last)
    }

    /// The last real tab's page (New Tab, a page or not, comes after it).
    private var lastTabPage: Int {
        let last = entries.count - 1
        if last > 0, case .newTab = entries[last] { return last - 1 }
        return max(0, last)
    }

    private var chipMaxWidth: CGFloat {
        StripPaging.chipMaxWidth(viewport: frame.width, gap: theme.metrics.stripChipGap, cap: theme.metrics.stripChipMaxWidth)
    }

    private func estimate(_ entry: StripEntry) -> CGFloat {
        let m = theme.metrics
        let title: String = if case .tab(let tab) = entry { tab.title } else { "New Tab" }
        let text = CGFloat(title.count) * m.stripChipFont * 0.55
        return min(chipMaxWidth, 2 * m.stripChipPadding + 16 + m.stripChipIconGap + text)
    }

    // MARK: Chips

    @ViewBuilder private func chip(_ entry: StripEntry, index: Int, emphasis: CGFloat) -> some View {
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
                }
            }
            .foregroundStyle(theme.colors.label)
            .padding(.horizontal, m.stripChipPadding)
            .frame(height: m.stripChipHeight)
            .frame(maxWidth: chipMaxWidth)
            .contentShape(.capsule)
        }
        .buttonStyle(GlassContentButtonStyle())
        // No glass of its own: the strip's one highlight sits under the chip in the middle. A chip's
        // title brightens as it nears the middle and dims as it leaves, active or not. The New Tab
        // chip shows only as the row comes to it: dimmed beside the last tab it was a lone faint
        // "+" by the Tabs button, clipped by the edge fade, that read as a disabled control
        // (Aziz, 2026-12-03). A swipe past the last tab still brings it in, and VoiceOver lists it.
        .opacity(entry.isNewTab ? Double(emphasis) : 0.38 + 0.62 * Double(emphasis))
        .allowsHitTesting(!entry.isNewTab || emphasis > 0.1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: chipMaxWidth)
        .frameProbeMarker("chip.\(entry.viewID)")
        .accessibilityIdentifier(entry.id == Self.newTabID ? Self.newTabID : "tabs.strip.chip.\(entry.id)")
        .accessibilityLabel(label(entry))
        // Where the chip sits from the current tab. It changes on every page, and that is what makes
        // iOS 27.2 refresh each chip's accessibility frame: a chip whose attributes stayed the same kept
        // the frame of where the row first rested, so VoiceOver (and taps by frame) hit the wrong chip.
        .accessibilityValue(Text(position(of: index)))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        // After the chip's accessibility, which it would otherwise take as a second element.
        .background {
            if isActive, !entry.isNewTab {
                // Under the chip; it takes no touch (the strip's tap asks it to present).
                ChipMenuAnchor(request: menuRequest, groups: activeMenu) { native in
                    trace = native ? "menu native" : "menu fallback"
                    if !native { onActiveTap() }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .modifier(NewTabChipMenu(isNewTab: entry.isNewTab, options: entry.isNewTab && isActive ? newTabMenu : nil,
                                 onPick: onNewTabPick, onDismiss: onNewTabMenuDismiss))
    }

    private func label(_ entry: StripEntry) -> String {
        switch entry {
        case .tab(let tab): tab.title.isEmpty ? "Untitled" : tab.title
        case .newTab: "New Tab"
        }
    }
}

/// The New Tab chip's menu: a popover anchored to the chip, one row per new-tab kind (the rows
/// the New Tab page offered before it). Picking a row closes it and makes that tab; a tap outside closes it.
///
/// Rows follow the system menu: the body text style at the person's text size, a title that wraps
/// instead of being cut ("New Agent Chat With…" lost "With…" to an ellipsis; Aziz, 2026-12-03), an
/// icon column that scales with the text, and a wider menu at the accessibility sizes. Too many rows
/// for the screen scroll.
struct NewTabChipMenu: ViewModifier {
    static let identifier = "tabs.newTabMenu"

    var isNewTab: Bool
    var options: [TabsKitNewTabOption]?
    var onPick: (TabsKitNewTabOption) -> Void
    var onDismiss: () -> Void
    /// The row rests on the chip (`PagedTabStrip.menuArrived`): it is not gliding to it.
    @Environment(\.tabsKitNewTabMenuArrived) private var arrived

    @Environment(\.tabsKitTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var iconColumn: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 48

    func body(content: Content) -> some View {
        if isNewTab {
            content.popover(isPresented: Binding(get: { options != nil && arrived }, set: { if !$0 { onDismiss() } }),
                            attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                menu.presentationCompactAdaptation(.popover)
            }
        } else {
            content
        }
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
                            .modifier(MenuTitleFitProbe(title: option.title))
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
                .modifier(MenuTitleFitValue(title: option.title))
            }
        }
        .padding(.vertical, 6)
    }
}

/// DEBUG probe (`-cmux-strip-probe`): whether each menu title is drawn whole. The title's height is
/// compared with the height it needs at its width; a title cut short reads `truncated` as its row's
/// accessibility value (`NewTabMenuLabelUITests`).
@MainActor
@Observable
final class MenuTitleFit {
    static let shared: MenuTitleFit? = StripProbe.shared != nil ? MenuTitleFit() : nil
    /// Each title's drawn height and the height it needs, as last measured.
    @ObservationIgnored private var shown: [String: CGFloat] = [:]
    @ObservationIgnored private var needed: [String: CGFloat] = [:]
    /// Titles with both heights known, and those drawn shorter than they need.
    private(set) var judged: Set<String> = []
    private(set) var cut: Set<String> = []

    func drawn(_ title: String, height: CGFloat) {
        shown[title] = height
        judge(title)
    }

    func needs(_ title: String, height: CGFloat) {
        needed[title] = height
        judge(title)
    }

    /// The title's value: `fits` once both heights are known and the drawn one holds the
    /// needed one, `truncated` when it is shorter, `measuring` before both are known.
    func value(_ title: String) -> String {
        cut.contains(title) ? "truncated" : (judged.contains(title) ? "fits" : "measuring")
    }

    private func judge(_ title: String) {
        guard let shown = shown[title], let needed = needed[title] else { return }
        let isCut = needed > shown + 0.5
        if isCut != cut.contains(title) {
            if isCut { cut.insert(title) } else { cut.remove(title) }
        }
        if !judged.contains(title) { judged.insert(title) }
    }
}

private struct MenuTitleFitProbe: ViewModifier {
    let title: String

    func body(content: Content) -> some View {
        if let fit = MenuTitleFit.shared {
            content
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { fit.drawn(title, height: $0) }
                .overlay(alignment: .topLeading) {
                    // The title at the same width with all the height it asks for.
                    Text(title).font(.body).fixedSize(horizontal: false, vertical: true).hidden()
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { fit.needs(title, height: $0) }
                }
        } else {
            content
        }
    }
}

private struct MenuTitleFitValue: ViewModifier {
    let title: String

    func body(content: Content) -> some View {
        if let fit = MenuTitleFit.shared {
            content.accessibilityValue(fit.value(title))
        } else {
            content
        }
    }
}

extension EnvironmentValues {
    /// The strip rests on the New Tab chip, not gliding to it after a quick slide let go on it: the
    /// chip's menu opens only then (`PagedTabStrip.menuArrived`).
    @Entry var tabsKitNewTabMenuArrived = true
}

/// The strip's ends fade out over `fade` points, so a chip slides out under Back and Tabs
/// instead of being cut at the strip's edge.
struct StripEdgeFade: View {
    var width: CGFloat
    var fade: CGFloat

    var body: some View {
        let f = width > 0 ? min(0.45, fade / width) : 0
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: f),
            .init(color: .black, location: 1 - f),
            .init(color: .clear, location: 1),
        ], startPoint: .leading, endPoint: .trailing)
    }
}
#endif
