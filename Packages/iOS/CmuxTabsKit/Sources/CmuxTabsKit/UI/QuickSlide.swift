#if os(iOS)
import SwiftUI

/// The coordinate space of the tabs screen (its top-left corner, `TabsScreenSpace`): the strip's
/// quick-slide gestures report finger locations in it, and the layer draws in it.
let quickSlideSpace = TabsScreenSpace.name

/// What a quick slide is doing right now, shared by the strip (whose gestures start the scrub,
/// the drop and the fling) and the layer over the page (which draws them).
@MainActor @Observable final class QuickSlideState {
    enum Phase: Equatable {
        case idle
        /// The finger is on the edge rail.
        case railing
        /// The strip was held and turned into a scrubber.
        case scrubbing
        /// The strip was pulled down: the drawer follows the finger.
        case dropping
        /// The drawer stays open for taps (a short pull lifted on no tile).
        case dropOpen
        /// The strip is being dragged or thrown in `fling` mode.
        case flinging
        /// The strip was held and opened into the fisheye dock (`dock`).
        case docking
        /// The dock let go on an entry: its preview grows into the page (`landingTarget`).
        case landing
    }

    var phase: Phase = .idle
    /// The entry under the finger (an index into the strip's entries).
    private(set) var hover: Int?
    /// The finger, in `quickSlideSpace`.
    var finger: CGPoint = .zero
    /// The strip's row position while flinging, as a fractional page.
    var flingPosition: CGFloat = 0
    /// Bumped on every entry the finger crosses (the selection haptic's trigger).
    private(set) var ticks = 0
    /// Bumped on a jump (the impact haptic's trigger).
    private(set) var jumps = 0
    /// Bumped when the finger reaches an end of the row (the first tab, the last tab, New Tab):
    /// the soft detent haptic, in place of the tick.
    private(set) var detents = 0
    /// The entries that are detents (set when a dock opens).
    var detentIndices: Set<Int> = []
    /// The dock: where its fisheye is centered (spring-animated toward the finger), how open it is
    /// (0 closed into the strip, 1 open), and how far the release's preview has grown into the
    /// page (0 the preview card, 1 the whole screen).
    /// `dockFocus` is in screen points; the fisheye runs on the track at `dockFocus + dockScroll`.
    var dockFocus: CGFloat = 0
    /// How far the dock's row is scrolled along its track (0 unless its tabs overflow the screen).
    var dockScroll: CGFloat = 0
    var dockOpen: CGFloat = 0
    var landProgress: CGFloat = 0
    /// The entry the dock released on.
    var landingTarget: Int?
    /// Frame timing while a scrub or the dock runs (the fleet's 120 Hz evidence).
    let frames = QuickSlideFrameProbe()
    /// Scrolls the dock while the finger rests at a screen edge (`QuickSlideEdgeScroll`).
    let edgeScroller = QuickSlideEdgeScroller()
    /// The dock's frozen previews (their count and memory go in the trace).
    @ObservationIgnored weak var previews: QuickSlidePreviewStore?
    /// What the last gesture did, for UI tests (the quick slide's accessibility value).
    var trace = "idle"

    func setHover(_ index: Int?) {
        guard index != hover else { return }
        hover = index
        guard let index else { return }
        if detentIndices.contains(index) { detents += 1 } else { ticks += 1 }
    }

    func begin(_ phase: Phase, hover: Int?) {
        self.phase = phase
        self.hover = hover
        ticks = 0
        detents = 0
    }

    func end() {
        edgeScroller.stop()
        phase = .idle
        hover = nil
    }

    /// The dock's finger moved to screen `x`: the entry under it, the fisheye's focus on its spring
    /// (Reduce Motion: at once), and edge scrolling while it rests at a screen edge.
    func dockFollow(_ x: CGFloat, geometry g: QuickSlideGeometry) {
        let scroll = dockScroll
        setHover(g.dockTrack.index(at: x + scroll))
        let focus = g.dockFisheye.focus(forFinger: x + scroll) - scroll
        if UIAccessibility.isReduceMotionEnabled {
            dockFocus = focus
        } else {
            withAnimation(.interactiveSpring(response: 0.2, dampingFraction: 0.8)) { dockFocus = focus }
        }
        edgeScroller.follow(finger: x, geometry: g, state: self)
    }

    /// One edge-scroll step: the row moved to `scroll`; the finger, still, is over another entry.
    fileprivate func edgeScrolled(to scroll: CGFloat, geometry g: QuickSlideGeometry) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            dockScroll = scroll
            dockFocus = g.dockFisheye.focus(forFinger: finger.x + scroll) - scroll
        }
        setHover(g.dockTrack.index(at: finger.x + scroll))
    }

    func didJump() { jumps += 1 }
}

/// Counts display frames while a quick slide runs, asking the display for up to 120 Hz
/// (ProMotion; the simulator's display gives what it has). One `CADisplayLink`, alive only
/// between `start` and `stop`.
/// Also measures the main thread: a run-loop observer adds up the time the main run loop is awake
/// (not waiting for events) between display frames, which is the main-thread work each frame
/// pays; and views count their body evaluations (`count(_:)`) while it runs.
@MainActor final class QuickSlideFrameProbe: NSObject {
    private var link: CADisplayLink?
    private var observer: CFRunLoopObserver?
    private var last: CFTimeInterval = 0
    private var awakeSince: CFTimeInterval = 0
    private var busy: CFTimeInterval = 0
    private var running = false
    private(set) var stats = QuickSlideFrameStats()

    func start() {
        stop()
        stats = QuickSlideFrameStats()
        last = 0
        busy = 0
        awakeSince = CACurrentMediaTime()
        running = true
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.runLoop(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    /// Stops counting and returns the summary.
    @discardableResult func stop() -> String {
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        running = false
        return stats.summary
    }

    /// A view body ran (`name`: `layer`, `row`, `card`), counted only while the probe runs.
    func count(_ name: String) {
        guard running else { return }
        stats.bodies[name, default: 0] += 1
    }

    private func runLoop(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .afterWaiting {
            awakeSince = now
        } else if awakeSince > 0 {
            busy += now - awakeSince
            awakeSince = 0
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        // The frame's main-thread time: what was busy since the last tick, up to now.
        let now = CACurrentMediaTime()
        if awakeSince > 0 { busy += now - awakeSince; awakeSince = now }
        if last > 0 {
            stats.add(link.timestamp - last, budget: link.targetTimestamp - link.timestamp)
            stats.addBusy(busy)
        }
        busy = 0
        last = link.timestamp
    }
}

/// Drives `QuickSlideState.dockScroll` from a display link while the dock's finger rests in an edge
/// zone (`QuickSlideEdgeScroll`): faster the deeper and the longer it stays, stopping at either end.
/// Alive only while the finger is in a zone of a row that can scroll that way.
@MainActor final class QuickSlideEdgeScroller: NSObject {
    private weak var state: QuickSlideState?
    private var link: CADisplayLink?
    private var geometry: QuickSlideGeometry?
    private var depth: CGFloat = 0
    /// When the finger entered the zone it is in (the ramp's clock), and the last frame.
    private var since: CFTimeInterval = 0
    private var last: CFTimeInterval = 0

    var isScrolling: Bool { link != nil }

    func follow(finger x: CGFloat, geometry g: QuickSlideGeometry, state: QuickSlideState) {
        self.state = state
        let d = QuickSlideEdgeScroll.depth(finger: x, width: g.size.width)
        let scroll = g.dockScroll
        let room = d < 0 ? state.dockScroll > 0 : state.dockScroll < scroll.maxScroll
        guard d != 0, scroll.maxScroll > 0, room else { return stop() }
        if link == nil || (d < 0) != (depth < 0) { since = CACurrentMediaTime() }
        depth = d
        geometry = g
        guard link == nil else { return }
        last = 0
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        depth = 0
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let g = geometry, let state, state.phase == .docking else { return stop() }
        let dt = last > 0 ? min(link.timestamp - last, 0.05) : link.targetTimestamp - link.timestamp
        last = link.timestamp
        let v = QuickSlideEdgeScroll.velocity(depth: depth, held: CACurrentMediaTime() - since)
        let range = g.dockScroll
        let next = range.clamp(state.dockScroll + v * CGFloat(dt))
        if next != state.dockScroll { state.edgeScrolled(to: next, geometry: g) }
        // At the end: nothing more to scroll that way.
        if next <= 0 || next >= range.maxScroll { stop() }
    }
}

/// Where each quick slide sits on the screen (`quickSlideSpace` points).
struct QuickSlideGeometry: Equatable {
    var size: CGSize
    /// The paged strip's frame in the top bar.
    var strip: CGRect
    /// The strip's entries (tabs, then New Tab).
    var count: Int
    /// The lowest point the rail reaches (above the composer or the keyboard).
    var railBottom: CGFloat
    /// The lowest point the drawer reaches.
    var dropBottom: CGFloat

    /// The scrubber spans the strip, inset so the first and the last tick clear Back and Tabs.
    var scrubTrack: QuickSlideTrack {
        QuickSlideTrack(count: count, start: strip.minX + 10, length: max(1, strip.width - 20))
    }

    var railFrame: CGRect {
        let top = strip.maxY + 40
        return CGRect(x: size.width - QuickSlideGeometry.railWidth, y: top, width: QuickSlideGeometry.railWidth,
                      height: max(120, railBottom - top))
    }

    var railTrack: QuickSlideTrack {
        QuickSlideTrack(count: count, start: railFrame.minY + 8, length: max(1, railFrame.height - 16))
    }

    var dropGrid: QuickSlideGrid {
        let top = strip.maxY + 12
        return QuickSlideGrid(count: count, columns: count <= 4 ? 2 : 3,
                              frame: CGRect(x: 12, y: top, width: size.width - 24, height: max(120, dropBottom - top)),
                              gap: 8, maxTile: 58)
    }

    static let railWidth: CGFloat = 28

    /// The dock runs across the screen under the bar, 16 points in from each edge; with more tabs
    /// than fit there at `QuickSlideDockScroll.minCell` each, its track runs on past the screen and
    /// the row scrolls (`QuickSlideState.dockScroll`; finger at screen `x` is track `x + scroll`).
    var dockScroll: QuickSlideDockScroll {
        QuickSlideDockScroll(start: 16, viewport: max(1, size.width - 32), count: count)
    }

    var dockTrack: QuickSlideTrack { dockScroll.track }

    var dockFisheye: QuickSlideFisheye {
        let scroll = dockScroll
        return QuickSlideFisheye.make(count: count, start: scroll.start, length: scroll.track.length, viewport: scroll.viewport)
    }

    /// The preview card's size over the dock (its frozen previews are drawn at this size).
    var dockCardSize: CGSize { Self.dockCardSize(screen: size) }

    static func dockCardSize(screen size: CGSize) -> CGSize {
        let w = min(190, size.width * 0.46)
        return CGSize(width: w, height: (w * min(2.1, size.height / max(1, size.width))).rounded())
    }

    /// The dock row's top: just under the strip.
    var dockTop: CGFloat { strip.maxY + 10 }
}

/// The strip's link to the quick slide: the mode, its shared state, where it is and what a jump does.
struct QuickSlideContext {
    var mode: TabsKitQuickSlide
    var state: QuickSlideState
    var geometry: QuickSlideGeometry
    /// Make `entries[index]` the active tab (New Tab makes one).
    var onJump: (Int) -> Void
}

/// The quick slide's own views over the page: the rail, the scrubber and its magnified preview,
/// the drawer, the fling's counter; and its VoiceOver element (adjustable: swipe up or down to
/// step a tab, actions for the first tab, the last tab and New Tab).
struct QuickSlideLayer: View {
    var context: QuickSlideContext
    var entries: [StripEntry]
    var activeIndex: Int
    /// A small live preview of `entries[i]` (nil: New Tab).
    var preview: (Int) -> AnyView?
    /// The dock's frozen previews, kept warm by the tabs screen (`dock` only).
    var stills: QuickSlidePreviewStore? = nil

    @Environment(\.tabsKitTheme) private var theme
    @GestureState private var railLive = false

    private var state: QuickSlideState { context.state }
    private var g: QuickSlideGeometry { context.geometry }
    private var lastTab: Int { entries.lastIndex { if case .tab = $0 { true } else { false } } ?? 0 }
    private var newTab: Int? { entries.lastIndex { $0.id == PagedTabStrip.newTabID } }

    var body: some View {
        let _ = state.frames.count("layer")
        return ZStack(alignment: .topLeading) {
            switch context.mode {
            case .off: EmptyView()
            case .rail: rail
            case .scrub: if state.phase == .scrubbing { scrubber }
            case .drop: if state.phase == .dropping || state.phase == .dropOpen { drawer }
            case .fling: if state.phase == .flinging { flingCounter }
            case .dock: if state.phase == .docking || state.phase == .landing { dock }
            }
            accessibilityControl
        }
        .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
        .sensoryFeedback(.selection, trigger: state.ticks)
        .sensoryFeedback(.impact(weight: .medium), trigger: state.jumps)
        // The soft detent at the first tab, the last tab and New Tab.
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.6), trigger: state.detents)
        .animation(theme.motion.resolve(.spring(response: 0.28, dampingFraction: 0.86)), value: state.phase)
        .onChange(of: state.phase) { old, new in
            if new == .landing { land() }
        }
    }

    // MARK: Dock (fisheye, `dock`)

    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    /// The dock, drawn by `DockStage`: the layer itself reads none of the dock's per-frame values
    /// (focus, open, landing), so a finger move re-evaluates only the stage, never this layer.
    private var dock: some View {
        DockStage(state: state, geometry: g, entries: entries, activeIndex: activeIndex, preview: preview, stills: stills,
                  reduceMotion: reduceMotion, colors: theme.colors)
    }

    /// The release: the preview card grows into the page on a spring (Reduce Motion: it fades in
    /// place), then the tab is made active under it and the dock fades away.
    private func land() {
        guard let target = state.landingTarget else { return state.end() }
        if entries.indices.contains(target), entries[target].isNewTab {
            // New Tab is a chip with a menu over the tab on screen (paged tabs, 2026-12-02): no page
            // to grow into. The dock folds back into the strip while the strip glides to the chip at
            // its end (`PagedTabStrip.toNewTab`, the same 240 ms), and the chip's menu opens once the
            // strip is there (Aziz, 2026-12-03: "nicely (but quickly) transition to the end of the
            // scroll pages and show the menu, instead of a sudden snap").
            context.onJump(target)
            withAnimation(reduceMotion ? .easeOut(duration: 0.15) : PagedTabStrip.toNewTab) {
                state.dockOpen = 0
            } completion: {
                state.landingTarget = nil
                if state.phase == .landing { state.end() }
            }
            return
        }
        let grow: Animation = reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.36, dampingFraction: 0.9)
        withAnimation(grow) {
            state.landProgress = 1
        } completion: {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { context.onJump(target) }
            withAnimation(.easeOut(duration: 0.14)) {
                state.dockOpen = 0
            } completion: {
                state.landingTarget = nil
                state.landProgress = 0
                if state.phase == .landing { state.end() }
            }
        }
    }

    private func jump(_ index: Int, via: String) {
        guard entries.indices.contains(index) else { return }
        state.trace = "\(via) -> \(index) of \(entries.count) ticks \(state.ticks)"
        state.didJump()
        context.onJump(index)
    }

    // MARK: Rail (Contacts' section index)

    private var rail: some View {
        let f = g.railFrame, track = g.railTrack
        let live = state.phase == .railing
        let shown = Set(track.labeled(spacing: 15))
        // At rest a slim pill of dots, one per tab and the current one lit, on the page's own
        // ground so it reads over a black terminal in light mode and never sits on its text
        // (fleet shots, 2026-12-03); under the finger the full rail with each tab's glyph.
        let width: CGFloat = live ? f.width - 4 : 12
        return ZStack(alignment: .topLeading) {
            // A neutral gray reads on a black terminal and on a white page alike (the page's own
            // ground did not: fleet shots, 2026-12-03); glass only while the finger is on it.
            Group {
                if live {
                    Capsule().fill(theme.colors.pageBackground.opacity(0.9)).glassEffect(.regular, in: .capsule)
                } else {
                    Capsule().fill(Color(white: 0.5, opacity: 0.38))
                }
            }
            .frame(width: width, height: f.height)
            .offset(x: f.width - width - 2)
            ForEach(Array(entries.enumerated()), id: \.element.id) { pair in
                let i = pair.offset
                let hovered = live && state.hover == i
                Group {
                    if live && (shown.contains(i) || hovered) {
                        glyph(i, size: hovered ? 13 : 9)
                    } else {
                        Circle().frame(width: i == activeIndex ? 5 : 3, height: i == activeIndex ? 5 : 3)
                    }
                }
                .foregroundStyle(i == activeIndex ? theme.colors.accent : (live ? theme.colors.label : Color.white))
                .opacity(live || i == activeIndex ? 1 : 0.85)
                .position(x: f.width - 2 - width / 2, y: track.center(of: i) - f.minY)
            }
        }
        .frame(width: f.width, height: f.height)
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(quickSlideSpace))
            .updating($railLive) { _, live, _ in live = true }
            .onChanged { v in
                if state.phase != .railing { state.begin(.railing, hover: nil) }
                state.finger = v.location
                state.setHover(track.index(at: v.location.y))
            }
            .onEnded { v in
                let index = track.index(at: v.location.y)
                state.end()
                jump(index, via: "rail")
            })
        .onChange(of: railLive) { _, live in
            // A touch the system took (a navigation swipe) ends with no `onEnded`.
            if !live, state.phase == .railing { state.end() }
        }
        .position(x: f.midX, y: f.midY)
        .overlay(alignment: .topLeading) {
            if live, let hover = state.hover {
                let y = min(max(track.center(of: hover), f.minY + 50), f.maxY - 50)
                callout(hover, compact: false)
                    .position(x: f.minX - 12 - Self.calloutWidth / 2, y: y)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: Scrubber (hold the strip)

    private var scrubber: some View {
        let s = g.strip, track = g.scrubTrack
        let shown = Set(track.labeled(spacing: 13))
        return ZStack(alignment: .topLeading) {
            Capsule()
                .fill(theme.colors.pageBackground.opacity(0.92))
                .glassEffect(.regular, in: .capsule)
                .frame(width: s.width, height: s.height)
                .position(x: s.midX, y: s.midY)
            ForEach(Array(entries.enumerated()), id: \.element.id) { pair in
                let i = pair.offset
                let x = track.center(of: i)
                // The Dock's magnification: ticks swell as the finger nears them.
                let near = max(0, 1 - abs(x - state.finger.x) / 44)
                Group {
                    if shown.contains(i) || state.hover == i {
                        glyph(i, size: 10 + 9 * near)
                    } else {
                        Circle().frame(width: 3 + 3 * near, height: 3 + 3 * near)
                    }
                }
                .foregroundStyle(state.hover == i ? theme.colors.accent : theme.colors.label.opacity(i == activeIndex ? 1 : 0.6))
                .position(x: x, y: s.midY - 6 * near)
            }
            if let hover = state.hover {
                callout(hover, compact: false)
                    .position(x: min(max(track.center(of: hover), Self.calloutWidth / 2 + 10), g.size.width - Self.calloutWidth / 2 - 10),
                              y: s.maxY + 14 + Self.calloutHeight / 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transition(.opacity)
    }

    // MARK: Drawer (pull the strip down)

    private var drawer: some View {
        let grid = g.dropGrid
        let open = state.phase == .dropOpen
        return ZStack(alignment: .topLeading) {
            // Dims the page; a tap on it closes an open drawer.
            Color.black.opacity(0.18)
                .frame(width: g.size.width, height: g.size.height)
                .contentShape(.rect)
                .onTapGesture { state.end(); state.trace = "drop closed" }
                .allowsHitTesting(open)
                .accessibilityHidden(true)
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(.clear)
                .glassEffect(.regular, in: .rect(cornerRadius: 26))
                .frame(width: grid.frame.width, height: grid.height)
                .position(x: grid.frame.midX, y: grid.frame.minY + grid.height / 2)
            ForEach(Array(entries.enumerated()), id: \.element.id) { pair in
                let i = pair.offset
                let r = grid.tile(i)
                tile(i, height: r.height, hovered: state.hover == i)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .allowsHitTesting(open)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tabs.quickSlide.drawer")
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
    }

    private func tile(_ i: Int, height: CGFloat, hovered: Bool) -> some View {
        Button {
            state.end()
            jump(i, via: "drop tap")
        } label: {
            HStack(spacing: 6) {
                glyph(i, size: 13)
                Text(title(i))
                    .font(.system(size: height < 40 ? 12 : 13, weight: .medium))
                    .lineLimit(height < 40 ? 1 : 2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .foregroundStyle(hovered ? Color.white : theme.colors.label)
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hovered ? theme.colors.accent : theme.colors.label.opacity(i == activeIndex ? 0.14 : 0.06))
            }
            .overlay {
                if i == activeIndex {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.colors.accent, lineWidth: 1.5)
                }
            }
            .scaleEffect(hovered ? 1.05 : 1)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tabs.quickSlide.tile.\(entries[i].id)")
        .accessibilityLabel(title(i))
    }

    // MARK: Fling counter

    private var flingCounter: some View {
        let index = min(max(Int(state.flingPosition.rounded()), 0), max(0, entries.count - 1))
        return Text("\(index + 1) of \(entries.count) · \(title(index))")
            .font(.system(size: 13, weight: .semibold).monospacedDigit())
            .lineLimit(1)
            .foregroundStyle(theme.colors.label)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .glassEffect(.regular, in: .capsule)
            .frame(maxWidth: g.size.width - 80)
            .position(x: g.size.width / 2, y: g.strip.maxY + 22)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
    }

    // MARK: Callout (the magnified tab under the finger)

    static let calloutWidth: CGFloat = 168
    static let calloutHeight: CGFloat = 150

    private func callout(_ i: Int, compact: Bool) -> some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.colors.pageBackground)
                if let page = preview(i) {
                    page.clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Image(systemName: "plus").font(.system(size: 28, weight: .regular)).foregroundStyle(theme.colors.label)
                }
            }
            .frame(width: Self.calloutWidth - 16, height: Self.calloutHeight - 52)
            HStack(spacing: 5) {
                glyph(i, size: 11)
                Text(title(i)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(theme.colors.label)
            Text("\(i + 1) of \(entries.count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(theme.colors.secondaryLabel)
        }
        .padding(8)
        .frame(width: Self.calloutWidth, height: Self.calloutHeight)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityHidden(true)
    }

    // MARK: VoiceOver

    /// One adjustable element: the Contacts index reads as "Table index, adjustable"; this one
    /// reads the tab it is on and steps a tab per swipe, jumping as it goes.
    private var accessibilityControl: some View {
        let f = context.mode == .rail ? g.railFrame : CGRect(x: g.strip.minX, y: g.strip.maxY, width: g.strip.width, height: 6)
        return Color.clear
            .frame(width: f.width, height: f.height)
            .position(x: f.midX, y: f.midY)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityIdentifier("tabs.quickSlide")
            .accessibilityLabel("Quick tab slider")
            .accessibilityValue("\(title(activeIndex)), \(activeIndex + 1) of \(entries.count)")
            .accessibilityHint("Swipe up or down to jump between tabs.")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: jump(min(activeIndex + 1, entries.count - 1), via: "voiceover")
                case .decrement: jump(max(activeIndex - 1, 0), via: "voiceover")
                @unknown default: break
                }
            }
            .accessibilityAction(named: "First tab") { jump(0, via: "voiceover") }
            .accessibilityAction(named: "Last tab") { jump(lastTab, via: "voiceover") }
            .accessibilityAction(named: "New Tab") { if let newTab { jump(newTab, via: "voiceover") } }
    }

    // MARK: Pieces

    private func title(_ i: Int) -> String {
        guard entries.indices.contains(i) else { return "" }
        switch entries[i] {
        case .tab(let tab): return tab.title.isEmpty ? "Untitled" : tab.title
        case .newTab: return "New Tab"
        }
    }

    @ViewBuilder private func glyph(_ i: Int, size: CGFloat) -> some View {
        if entries.indices.contains(i), case .tab(let tab) = entries[i] {
            Image(systemName: tab.systemImage).font(.system(size: size, weight: .semibold))
        } else {
            Image(systemName: "plus").font(.system(size: size + 1, weight: .bold))
        }
    }
}

// MARK: Dock pieces

/// The dock: a dimmed page, a glass shelf under the bar, the pane's tabs magnified around the
/// finger, and the preview card riding above the tab under it. Everything is placed from the
/// animated focus, open and landing values: one function of three numbers, so it never reflows.
///
/// What runs on the main thread per frame is kept to the row's one `Canvas` and the card's
/// placement. The shelf (glass) redraws only while the dock opens; the preview card's page
/// re-renders only when the tab under the finger changes (`DockPreviewCard` is equatable on it).
private struct DockStage: View {
    /// The tab whose live page the card shows: the tab under the finger once the finger has rested
    /// on it for `settle`, so a sweep across many tabs mounts no page for each tab it passes.
    @State private var settled: Int?
    static let settle: Duration = .milliseconds(110)

    var state: QuickSlideState
    var geometry: QuickSlideGeometry
    var entries: [StripEntry]
    var activeIndex: Int
    var preview: (Int) -> AnyView?
    var stills: QuickSlidePreviewStore?
    var reduceMotion: Bool
    var colors: TabsKitTheme.Colors

    var body: some View {
        let g = geometry
        let fisheye = g.dockFisheye
        let previewEntry = state.landingTarget ?? state.hover ?? activeIndex
        // The card shows the frozen still of the tab the finger rests on (`settle`), or its live
        // card where it has none yet; while the finger sweeps on, the last one stays. A
        // still per tab crossed was a 2-3 MB texture upload and a pop in every frame of a fast
        // sweep (12 tabs: 11 hitches, fleet run 4fa95662). The release shows its tab's live page
        // at once (it grows into the page).
        let pageEntry = state.landingTarget ?? settled ?? activeIndex
        let still = state.landingTarget == nil ? stills?.stills[Self.id(entries, pageEntry)] : nil
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.22)
                .frame(width: g.size.width, height: g.size.height)
                .modifier(DockFade(open: state.dockOpen, land: state.landProgress))
                .allowsHitTesting(false)
            DockShelf(height: fisheye.baseTile + 16, top: g.dockTop, width: g.size.width,
                      open: state.dockOpen, land: state.landProgress)
                .allowsHitTesting(false)
            DockRow(fisheye: fisheye, glyphs: entries.map(Self.symbol), activeIndex: activeIndex, hover: state.hover,
                    top: g.dockTop, width: g.size.width, scroll: state.dockScroll, focus: state.dockFocus, open: state.dockOpen,
                    land: state.landProgress, colors: colors, probe: state.frames)
                .allowsHitTesting(false)
            DockPreviewCard(entry: previewEntry, pageEntry: pageEntry, count: entries.count, title: Self.title(entries, previewEntry),
                            symbol: entries.indices.contains(previewEntry) ? Self.symbol(entries[previewEntry]) : "plus",
                            still: still, preview: preview, reduceMotion: reduceMotion, colors: colors, probe: state.frames)
                .equatable()
                .modifier(DockPreviewPlacement(fisheye: fisheye, entry: previewEntry, top: g.dockTop, size: g.size,
                                               cardSize: g.dockCardSize, scroll: state.dockScroll, focus: state.dockFocus, open: state.dockOpen, land: state.landProgress,
                                               reduceMotion: reduceMotion))
                .allowsHitTesting(false)
        }
        .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
        .accessibilityHidden(true)
        .task(id: previewEntry) {
            guard settled != nil else { settled = previewEntry; return }
            try? await Task.sleep(for: Self.settle)
            if !Task.isCancelled { settled = previewEntry }
        }
    }

    static func id(_ entries: [StripEntry], _ i: Int) -> String {
        entries.indices.contains(i) ? entries[i].id : ""
    }

    static func symbol(_ entry: StripEntry) -> String {
        if case .tab(let tab) = entry { tab.systemImage } else { "plus" }
    }

    static func title(_ entries: [StripEntry], _ i: Int) -> String {
        guard entries.indices.contains(i) else { return "" }
        switch entries[i] {
        case .tab(let tab): return tab.title.isEmpty ? "Untitled" : tab.title
        case .newTab: return "New Tab"
        }
    }
}

/// The dock's glass shelf. Its own view, animatable only on open and landing, so the glass is
/// not redrawn while the finger moves the fisheye.
private nonisolated struct DockShelf: View, Animatable {
    var height: CGFloat
    var top: CGFloat
    var width: CGFloat
    var open: CGFloat
    var land: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(open, land) }
        set { open = newValue.first; land = newValue.second }
    }

    @MainActor var body: some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(.clear)
            .glassEffect(.regular, in: .rect(cornerRadius: height / 2))
            .frame(width: width - 16, height: height)
            .position(x: width / 2, y: top + height / 2 + (1 - open) * -16)
            .frame(width: width, height: top + height + 20, alignment: .topLeading)
            .opacity(Double(open) * Double(1 - land))
    }
}

/// The dim behind the dock: in with the dock, out as the preview becomes the page.
/// Nonisolated: `Animatable` is a nonisolated protocol; only the body runs on the main actor.
private nonisolated struct DockFade: ViewModifier, Animatable {
    var open: CGFloat
    var land: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(open, land) }
        set { open = newValue.first; land = newValue.second }
    }
    @MainActor func body(content: Content) -> some View { content.opacity(Double(open * (1 - land))) }
}

/// The dock's row: one tile per entry, each placed and sized by the fisheye from the animated
/// focus. Animatable, so a spring on the focus redraws it every display frame; drawn as one
/// `Canvas` (rounded squares and resolved glyphs), not 41 views to diff and lay out per frame.
private nonisolated struct DockRow: View, Animatable {
    var fisheye: QuickSlideFisheye
    /// Each entry's SF Symbol.
    var glyphs: [String]
    var activeIndex: Int
    var hover: Int?
    var top: CGFloat
    var width: CGFloat
    /// How far the row is scrolled along its track: drawn at track point minus `scroll`. Set per
    /// display frame by the edge scroll, never animated.
    var scroll: CGFloat
    /// The focus in screen points (the track's is `focus + scroll`).
    var focus: CGFloat
    var open: CGFloat
    var land: CGFloat
    var colors: TabsKitTheme.Colors
    var probe: QuickSlideFrameProbe

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(focus, AnimatablePair(open, land)) }
        set { focus = newValue.first; open = newValue.second.first; land = newValue.second.second }
    }

    @MainActor var body: some View {
        let _ = probe.count("row")
        // Closed, the row sits flat in the strip; open, it drops into the shelf and magnifies.
        let lift = (1 - open) * -16
        let effective = QuickSlideFisheye(track: fisheye.track, magnification: 1 + (fisheye.magnification - 1) * open,
                                          radius: fisheye.radius)
        let scroll = scroll, width = width
        let glyphs = glyphs, hover = hover, activeIndex = activeIndex, focus = focus + scroll, top = top, colors = colors
        Canvas(rendersAsynchronously: false) { context, _ in
            var resolved: [String: GraphicsContext.ResolvedImage] = [:]
            // Small tiles first, so the magnified ones draw over their neighbours.
            let order = glyphs.indices.map { ($0, effective.item($0, focus: focus)) }.sorted { $0.1.size < $1.1.size }
            for (i, item) in order {
                let size = item.size
                let x = item.center - scroll
                // Off screen (a scrolled row of many tabs): nothing to draw.
                guard x + size / 2 >= 0, x - size / 2 <= width else { continue }
                // Anchored at the shelf's top edge, growing downward (the Dock grows up from its edge).
                let rect = CGRect(x: x - size / 2, y: top + 8 + lift, width: size, height: size)
                let shape = Path(roundedRect: rect, cornerRadius: size * 0.28, style: .continuous)
                let hovered = hover == i
                context.fill(shape, with: .color(hovered ? colors.accent : colors.label.opacity(0.12)))
                if i == activeIndex {
                    let w = max(1, size * 0.05)
                    context.stroke(Path(roundedRect: rect.insetBy(dx: w / 2, dy: w / 2), cornerRadius: size * 0.28 - w / 2,
                                        style: .continuous), with: .color(colors.accent), lineWidth: w)
                }
                // Under 12 points a tile is a dot (40 tabs on a phone's width).
                guard size >= 12 else { continue }
                let key = glyphs[i]
                if resolved[key] == nil {
                    resolved[key] = context.resolve(Image(systemName: key).renderingMode(.template))
                }
                guard var image = resolved[key] else { continue }
                image.shading = .color(hovered ? .white : colors.label)
                let natural = image.size
                let side = size * 0.5
                let scale = side / max(natural.width, natural.height, 1)
                let w = natural.width * scale, h = natural.height * scale
                context.draw(image, in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
            }
        }
        .frame(width: width, height: top + 140)
        .opacity(Double(open) * Double(1 - land))
    }
}

/// The live preview of the tab under the finger: its page, scaled down, and its title. A change of
/// tab morphs: the new page scales up out of the old one as it fades in (Reduce Motion: a plain
/// crossfade). Held still while the dock moves: only `DockPreviewPlacement` changes per frame.
/// Nonisolated like the other dock pieces, so its `Equatable` conformance is not main-actor isolated.
private nonisolated struct DockPreviewCard: View, Equatable {
    /// The tab under the finger: the label's.
    var entry: Int
    /// The tab whose page shows (`DockStage.settled`).
    var pageEntry: Int
    var count: Int
    var title: String
    var symbol: String
    /// The tab's frozen still (`QuickSlidePreviewStore`), drawn in place of its live card.
    var still: UIImage?
    /// Called only when the page's body runs, which `Equatable` keeps to a change of `pageEntry`.
    var preview: (Int) -> AnyView?
    var reduceMotion: Bool
    var colors: TabsKitTheme.Colors
    var probe: QuickSlideFrameProbe

    static func == (a: Self, b: Self) -> Bool {
        a.entry == b.entry && a.pageEntry == b.pageEntry && a.count == b.count && a.title == b.title
            && a.symbol == b.symbol && a.still === b.still && a.reduceMotion == b.reduceMotion
    }

    @MainActor var body: some View {
        ZStack(alignment: .bottom) {
            DockPreviewPage(entry: pageEntry, still: still, preview: preview, reduceMotion: reduceMotion, colors: colors, probe: probe)
                .equatable()
                // Still on the last tab's page while the finger moves on: dimmed until it settles.
                .opacity(pageEntry == entry ? 1 : 0.55)
                .animation(.easeOut(duration: 0.12), value: pageEntry == entry)
            DockPreviewLabel(symbol: symbol, title: title, entry: entry, count: count, colors: colors)
                // Inset from the card's edges by the design system's `space.3` (12 pt) on every side
                // it is near: it sat on the card's bottom edge with 8 pt below and its ends touching
                // the card's sides (Aziz, 2026-12-03: "looks too close to the rect").
                .padding(.horizontal, DockPreviewLabel.inset)
                .padding(.bottom, DockPreviewLabel.inset)
        }
    }
}

/// The preview card's label: the tab's glyph, title and "N of M" in a glass capsule. Its text follows
/// Dynamic Type up to xxxLarge (the card is 190 points wide: past that the title would be all
/// ellipsis), and the capsule grows with it rather than clipping at a fixed height.
private struct DockPreviewLabel: View {
    var symbol: String
    var title: String
    var entry: Int
    var count: Int
    var colors: TabsKitTheme.Colors

    /// `space.3` of the design system's 4-point grid.
    static let inset: CGFloat = 12

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.footnote.weight(.semibold))
            Text(title).font(.footnote.weight(.semibold)).lineLimit(1)
            Text("\(entry + 1) of \(count)").font(.caption2.weight(.medium).monospacedDigit()).opacity(0.7).fixedSize()
        }
        .foregroundStyle(colors.label)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(minHeight: 26)
        .glassEffect(.regular, in: .capsule)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

/// The card's live page: mounted again only when `entry` changes (`Equatable`).
private nonisolated struct DockPreviewPage: View, Equatable {
    var entry: Int
    var still: UIImage?
    var preview: (Int) -> AnyView?
    var reduceMotion: Bool
    var colors: TabsKitTheme.Colors
    var probe: QuickSlideFrameProbe

    static func == (a: Self, b: Self) -> Bool { a.entry == b.entry && a.still === b.still && a.reduceMotion == b.reduceMotion }

    @MainActor var body: some View {
        let _ = probe.count("card")
        return ZStack {
            // Opaque under the page colour: the theme's page colour can be clear (the terminal
            // draws its own ground), and a see-through card let the page behind show through
            // the preview and the grown page (fleet run f5525c1e, 2026-12-03).
            Color(uiColor: .systemBackground)
            colors.pageBackground
            // The tab's live card stays mounted under its still, as it was before stills: the
            // release only takes the still away, and the card grows into the page with nothing to
            // mount. Swapping the still for a card mounted at the release put a 25 ms main-thread
            // frame on every slow slide's lift (fleet runs e6e498e0, 1af9d7cd: 3 and 4 hitches to
            // the base's 2 and 2).
            if let page = preview(entry) {
                page
            } else {
                Image(systemName: "plus").font(.system(size: 34, weight: .regular)).foregroundStyle(colors.label)
            }
            if let still {
                // The page at its full size, drawn ahead into exactly this card's size.
                Image(uiImage: still).resizable().interpolation(.high)
            }
        }
        // One live page at a time: a new tab swaps in place and pops (0.95 to 1) on a spring.
        .phaseAnimator(reduceMotion ? [1.0] : [0.95, 1.0], trigger: entry) { page, scale in
            page.scaleEffect(scale)
        } animation: { _ in .spring(response: 0.22, dampingFraction: 0.8) }
    }
}

/// Where the preview card is: above the tab under the finger, following the focus on its spring,
/// and as `land` goes to 1 the whole screen (the card becomes the page, its corners squaring off).
private nonisolated struct DockPreviewPlacement: ViewModifier, Animatable {
    var fisheye: QuickSlideFisheye
    var entry: Int
    var top: CGFloat
    var size: CGSize
    var cardSize: CGSize
    var scroll: CGFloat
    var focus: CGFloat
    var open: CGFloat
    var land: CGFloat
    var reduceMotion: Bool

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(focus, AnimatablePair(open, land)) }
        set { focus = newValue.first; open = newValue.second.first; land = newValue.second.second }
    }

    @MainActor func body(content: Content) -> some View {
        let cardW = cardSize.width, cardH = cardSize.height
        let x = fisheye.item(entry, focus: focus + scroll).center - scroll
        let cx = min(max(x, cardW / 2 + 12), size.width - cardW / 2 - 12)
        let card = CGRect(x: cx - cardW / 2, y: top + fisheye.baseTile * fisheye.magnification + 34, width: cardW, height: cardH)
        let full = CGRect(origin: .zero, size: size)
        // Reduce Motion: the card stays where it is and the page fades in over it instead.
        let t = reduceMotion ? 0 : land
        let r = CGRect(x: card.minX + (full.minX - card.minX) * t, y: card.minY + (full.minY - card.minY) * t,
                       width: card.width + (full.width - card.width) * t, height: card.height + (full.height - card.height) * t)
        content
            .frame(width: r.width, height: r.height)
            .clipShape(RoundedRectangle(cornerRadius: 18 * (1 - t) + 2, style: .continuous))
            // A hairline instead of a blurred shadow: the card moves every frame, and a shadow
            // that moves is re-blurred every frame.
            .overlay {
                RoundedRectangle(cornerRadius: 18 * (1 - t) + 2, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18 * Double(1 - t)), lineWidth: 1)
            }
            .scaleEffect(0.86 + 0.14 * open, anchor: .top)
            .opacity(Double(open) * (reduceMotion ? Double(1 - land) : 1))
            .position(x: r.midX, y: r.midY)
    }
}
#endif
