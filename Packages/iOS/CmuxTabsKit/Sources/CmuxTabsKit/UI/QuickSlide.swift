#if os(iOS)
import SwiftUI

/// The coordinate space of the tabs screen (its top-left corner, `TabsScreenSpace`): the strip's
/// quick-slide gestures report finger locations in it, and the layer draws in it.
let quickSlideSpace = TabsScreenSpace.name

/// What a quick slide is doing right now, shared by the strip (whose gestures start the scrub,
/// the drop and the fling) and the layer over the page (which draws them).
@MainActor @Observable final class QuickSlideState {
    /// Its phases, and which view ends each (`QuickSlidePhase.endedBy`).
    typealias Phase = QuickSlidePhase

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
    /// Whether the docked card is moving on an animation (its glide under the finger, the dock
    /// opening): a pop of the card's page stays up until it stops (`DockPagePop`).
    private(set) var cardMoves = false
    @ObservationIgnored private var cardMotion = 0
    var landProgress: CGFloat = 0
    /// The entry the dock released on.
    var landingTarget: Int?
    /// Where the landing starts: the preview card's rect in the last frame drawn before the lift
    /// (`landRecorder`). Set at the lift; the landing grows it into the screen.
    var landFrom: CGRect?
    /// The card's rect frame by frame, and each landing's frames (the UI tests' trace).
    let landRecorder = QuickSlideLandRecorder()
    /// Bumped by every landing and by a dock opened again: a landing's later steps run only while
    /// it is still the current one, so a hold that interrupts it takes over from where it is.
    @ObservationIgnored private(set) var landGeneration = 0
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

    /// The view that would end this quick slide went before it did (`StripGestureHosts`): it
    /// closes where it is, with no jump and no animation (nothing draws it now), and nothing of it
    /// is left for the next one. A landing in flight stops: none of its later steps runs.
    func close() {
        let closed = phase
        interruptLanding()
        frames.stop()
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            dockOpen = 0
            landProgress = 0
            landingTarget = nil
            landFrom = nil
        }
        trace = "\(closed) closed: its view went"
        end()
    }

    /// The dock's finger moved to screen `x`: the entry under it, the fisheye's focus on its spring
    /// (Reduce Motion: at once), and edge scrolling while it rests at a screen edge.
    func dockFollow(_ x: CGFloat, geometry g: QuickSlideGeometry) {
        let scroll = dockScroll
        setHover(g.dockTrack.index(at: x + scroll))
        let focus = g.dockFisheye.focus(forFinger: x + scroll) - scroll
        if UIAccessibility.isReduceMotionEnabled {
            dockFocus = focus
        } else if focus != dockFocus {
            moveCard(.interactiveSpring(response: 0.2, dampingFraction: 0.8)) { dockFocus = focus }
        }
        edgeScroller.follow(finger: x, geometry: g, state: self)
    }

    /// Moves the docked card on `animation` (`change` sets its focus, or how open the dock is), with
    /// `cardMoves` set until the last motion started is over (its animation removed).
    func moveCard(_ animation: Animation, _ change: () -> Void) {
        cardMotion += 1
        let motion = cardMotion
        if !cardMoves { cardMoves = true }
        withAnimation(animation, completionCriteria: .removed, change) { [weak self] in
            guard let self, self.cardMotion == motion else { return }
            self.cardMoves = false
        }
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

    /// A landing starts: its number, which its later steps check (`isLanding`).
    func beginLanding() -> Int {
        landGeneration += 1
        return landGeneration
    }

    /// Whether landing `generation` is still running (no hold took over, nothing ended it).
    func isLanding(_ generation: Int) -> Bool { phase == .landing && landGeneration == generation }

    /// The dock opens again (a hold, maybe during a landing): any landing in flight stops here, and
    /// its trace with it (the next lift starts a new one).
    func interruptLanding() {
        landGeneration += 1
        landRecorder.finish()
    }
}

/// The dock's preview card frame by frame (`DockPreviewPlacement` reports each frame it draws):
/// the last docked rect is where a landing starts, and a landing's frames are its trace
/// (`QuickSlideLandTrace`), which the UI tests read from the strip's accessibility value.
@MainActor final class QuickSlideLandRecorder {
    /// The card's rect in the last docked frame drawn.
    private(set) var docked: CGRect = .zero
    private(set) var trace: QuickSlideLandTrace?
    /// When the first landing frame was drawn (the lift).
    private var lift: CFTimeInterval?
    /// Landing frames drawn before `start` (the frame drawn at the lift itself comes before the
    /// landing's code runs): they open its trace.
    private var early: [QuickSlideLandTrace.Frame] = []
    /// The last finished landing's trace.
    private(set) var last: QuickSlideLandTrace?

    func dockedFrame(_ rect: CGRect) {
        docked = rect
        lift = nil
        if !early.isEmpty { early.removeAll() }
    }

    func start(_ variant: String, from: CGRect, to: CGRect) {
        var t = QuickSlideLandTrace(variant: variant, from: from, to: to)
        t.frames = early
        early.removeAll()
        trace = t
        if lift == nil { lift = CACurrentMediaTime() }
    }

    /// A landing frame drawn. A body can run more than once in a display frame: a frame that
    /// repeats the last one is kept once.
    func landingFrame(progress: CGFloat, rect: CGRect, radius: CGFloat, opacity: CGFloat) {
        let now = CACurrentMediaTime()
        if lift == nil { lift = now }
        let frame = QuickSlideLandTrace.Frame(t: now - (lift ?? now), progress: progress, rect: rect, radius: radius, opacity: opacity)
        guard trace != nil else {
            if early.last.map({ $0.rect != rect || $0.opacity != opacity }) ?? true { early.append(frame) }
            return
        }
        if let last = trace?.frames.last, last.rect == rect, last.opacity == opacity, last.radius == radius { return }
        trace?.frames.append(frame)
    }

    @discardableResult func finish() -> QuickSlideLandTrace? {
        last = trace
        trace = nil
        lift = nil
        early.removeAll()
        return last
    }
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
        let d = QuickSlideEdgeScroll.depth(finger: x, width: g.size.width, leading: g.safeLeading, trailing: g.safeTrailing)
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
    /// The screen's side safe-area insets (0 on iPhones without a side bar): the rail, the dock
    /// and the drawer stay between them, each side its own.
    var safeLeading: CGFloat = 0
    var safeTrailing: CGFloat = 0

    /// The dock's card is the page's band, as the grid's cards are (`OverviewLayout.wholePageCards`:
    /// iPhone Duo's inner display, an iPad); else the whole page.
    var bandCards = false
    /// The page's leading points an opaque column covers (`OverviewLayout.coveredLeading`): the
    /// landing grows the card into what is seen of the page (`seenRect`), as the zoom does.
    var coveredLeading: CGFloat = 0
    /// What is seen of the page: past `coveredLeading`, to its trailing edge.
    var seenRect: CGRect { CGRect(x: coveredLeading, y: 0, width: max(0, size.width - coveredLeading), height: size.height) }

    /// The band between the side insets.
    var bandMinX: CGFloat { safeLeading }
    var bandMaxX: CGFloat { max(safeLeading, size.width - safeTrailing) }
    var bandWidth: CGFloat { bandMaxX - bandMinX }

    /// The page's points the dock's card shows across: the band with `bandCards`, else the whole width.
    var shownMinX: CGFloat { bandCards ? bandMinX : 0 }
    var shownWidth: CGFloat { bandCards ? bandWidth : size.width }

    /// The scrubber spans the strip, inset so the first and the last tick clear Back and Tabs.
    var scrubTrack: QuickSlideTrack {
        QuickSlideTrack(count: count, start: strip.minX + 10, length: max(1, strip.width - 20))
    }

    var railFrame: CGRect {
        let top = strip.maxY + 40
        return CGRect(x: bandMaxX - QuickSlideGeometry.railWidth, y: top, width: QuickSlideGeometry.railWidth,
                      height: max(120, railBottom - top))
    }

    var railTrack: QuickSlideTrack {
        QuickSlideTrack(count: count, start: railFrame.minY + 8, length: max(1, railFrame.height - 16))
    }

    var dropGrid: QuickSlideGrid {
        let top = strip.maxY + 12
        return QuickSlideGrid(count: count, columns: count <= 4 ? 2 : 3,
                              frame: CGRect(x: bandMinX + 12, y: top, width: bandWidth - 24, height: max(120, dropBottom - top)),
                              gap: 8, maxTile: 58)
    }

    static let railWidth: CGFloat = 28

    /// The dock runs across the screen under the bar, 16 points in from each edge (inside the side
    /// insets); with more tabs than fit there at `QuickSlideDockScroll.minCell` each, its track runs
    /// on past the screen and the row scrolls (`QuickSlideState.dockScroll`; finger at screen `x` is
    /// track `x + scroll`).
    var dockScroll: QuickSlideDockScroll {
        QuickSlideDockScroll(start: bandMinX + 16, viewport: max(1, bandWidth - 32), count: count)
    }

    var dockTrack: QuickSlideTrack { dockScroll.track }

    var dockFisheye: QuickSlideFisheye {
        let scroll = dockScroll
        return QuickSlideFisheye.make(count: count, start: scroll.start, length: scroll.track.length, viewport: scroll.viewport)
    }

    /// The preview card's size over the dock: the page's proportions at 46% of the screen's width
    /// (at most 190 points), so the card is the page scaled down and grows into it by scaling alone;
    /// with `bandCards` the band's proportions at 46% of the band's width, so beside the Workspaces
    /// list it has the terminal's shape, not the screen's. The card shows as much of its height as
    /// fits above the screen's bottom.
    var dockCardSize: CGSize { QuickSlideLanding.cardSize(screen: CGSize(width: shownWidth, height: size.height)) }

    /// The size its frozen previews are drawn at (`QuickSlidePreviewStore`): the whole page at the
    /// card's scale, the card itself unless the card shows the band (`bandCards`: the landing widens
    /// what it shows to the whole page).
    var dockStillSize: CGSize {
        let card = dockCardSize
        guard bandCards, shownWidth > 0 else { return card }
        return CGSize(width: card.width * size.width / shownWidth, height: card.height)
    }

    /// The dock row's top: just under the strip.
    var dockTop: CGFloat { strip.maxY + 10 }

    /// The preview card's top: under the row's magnified tiles.
    var dockCardTop: CGFloat {
        let fisheye = dockFisheye
        return dockTop + fisheye.baseTile * fisheye.magnification + 34
    }
}

/// The strip's link to the quick slide: the mode, its shared state, where it is and what a jump does.
struct QuickSlideContext {
    var mode: TabsKitQuickSlide
    var state: QuickSlideState
    var geometry: QuickSlideGeometry
    /// Make `entries[index]` the active tab (New Tab makes one).
    var onJump: (Int) -> Void
    /// How the dock's card becomes the page at the lift.
    var landing: TabsKitQuickSlideLanding = .snapshot
    /// The screen's corner radius: the growing card's corners end on it.
    var screenRadius: CGFloat = 55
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
        // Another tab opened while the card lands (a tap on the strip): the landing gives way to it.
        .onChange(of: activeIndex) { _, new in
            guard state.phase == .landing, let target = state.landingTarget, new != target else { return }
            abandonLanding()
        }
        // The layer going (a zoom to the grid started) closes a landing in flight, and every other
        // phase this layer ends: the tabs screen does it, which outlives the layer
        // (`StripGestureHosts`), so a dock let go after the layer went is closed too.
    }

    // MARK: Dock (fisheye, `dock`)

    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    /// The dock, drawn by `DockStage`: the layer itself reads none of the dock's per-frame values
    /// (focus, open, landing), so a finger move re-evaluates only the stage, never this layer.
    private var dock: some View {
        DockStage(state: state, geometry: g, entries: entries, activeIndex: activeIndex, preview: preview, stills: stills,
                  reduceMotion: reduceMotion, colors: theme.colors, landing: context.landing, screenRadius: context.screenRadius)
    }

    /// The lift: the preview card grows from its rect at the lift into the page on one curve with no
    /// bounce (`QuickSlideLanding.curve`), the dock fading as it goes; the tab opens under it (at the end,
    /// or at the lift with `early`) and the card fades into the live page. Reduce Motion: the tab
    /// opens at once under the card, which fades out where it is. A hold during the landing
    /// interrupts it (`QuickSlideState.interruptLanding`): no later step of it runs.
    private func land() {
        guard let target = state.landingTarget else { return state.end() }
        let generation = state.beginLanding()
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
                finishLanding(generation)
            }
            return
        }
        let variant = reduceMotion ? "fade" : context.landing.rawValue
        let from = state.landFrom ?? state.landRecorder.docked
        state.landRecorder.start(variant, from: from, to: g.seenRect)
        state.frames.start()
        var instant = Transaction()
        instant.disablesAnimations = true
        if reduceMotion {
            // A cross-fade: the tab opens under the card, which fades out where it is.
            withTransaction(instant) { context.onJump(target) }
            withAnimation(.easeOut(duration: 0.2)) { state.dockOpen = 0 } completion: { finishLanding(generation) }
            return
        }
        if context.landing == .early { withTransaction(instant) { context.onJump(target) } }
        withAnimation(QuickSlideLayer.landingCurve) {
            state.landProgress = 1
        } completion: {
            guard state.isLanding(generation) else { return }
            if context.landing != .early { withTransaction(instant) { context.onJump(target) } }
            // The page is under the card now, at the card's frame: the card fades into it on the
            // next turn, once the page has been laid out under it.
            DispatchQueue.main.async {
                guard state.isLanding(generation) else { return }
                withAnimation(.easeOut(duration: 0.16)) { state.dockOpen = 0 } completion: { finishLanding(generation) }
            }
        }
    }

    /// The landing's one motion: the no-bounce spring's shape on a curve that ends on the page in
    /// 400 ms (`QuickSlideLanding.curve`), so no edge passes the page's and its last frame is the
    /// page, not a snap after the spring's undrawn tail.
    static let landingCurve: Animation = .timingCurve(QuickSlideLanding.curve.x1, QuickSlideLanding.curve.y1,
                                                      QuickSlideLanding.curve.x2, QuickSlideLanding.curve.y2,
                                                      duration: QuickSlideLanding.duration)

    /// The landing stops where it is (another tab opened): no later step of it
    /// runs, and the dock fades out without opening its tab.
    private func abandonLanding() {
        state.interruptLanding()
        state.frames.stop()
        let generation = state.landGeneration
        withAnimation(.easeOut(duration: 0.12)) { state.dockOpen = 0 } completion: {
            guard state.phase == .landing, state.landGeneration == generation else { return }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                state.landingTarget = nil
                state.landProgress = 0
                state.landFrom = nil
            }
            state.end()
        }
    }

    /// The landing is over (and still the current one): the dock goes, and the trace is kept.
    private func finishLanding(_ generation: Int) {
        guard state.isLanding(generation) else { return }
        let frames = state.frames.stop()
        if let trace = state.landRecorder.finish() {
            state.trace += " | \(trace.summary) | \(frames) | trace \(trace.encoded)"
        }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            state.landingTarget = nil
            state.landProgress = 0
            state.landFrom = nil
        }
        state.end()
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
                    .position(x: min(max(track.center(of: hover), g.bandMinX + Self.calloutWidth / 2 + 10),
                                     g.bandMaxX - Self.calloutWidth / 2 - 10),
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
            .frame(maxWidth: g.bandWidth - 80)
            .position(x: g.bandMinX + g.bandWidth / 2, y: g.strip.maxY + 22)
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
/// finger, and the preview card riding above the finger. Everything is placed from the animated
/// focus, open and landing values: one function of three numbers, so it never reflows.
///
/// What runs on the main thread per frame is kept to the row's one `Canvas` and the card's
/// placement. The shelf (glass) redraws only while the dock opens; the preview card's page
/// re-renders only when the tab it shows changes (`DockPreviewPage` is equatable on it).
private struct DockStage: View {
    /// The tab whose page the card shows: the tab under the finger once the finger has rested
    /// on it for `settle` (a fast sweep keeps the last page, dimmed, and swaps none per tab).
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
    var landing: TabsKitQuickSlideLanding
    var screenRadius: CGFloat

    var body: some View {
        let g = geometry
        let fisheye = g.dockFisheye
        let target = state.landingTarget
        let previewEntry = target ?? state.hover ?? activeIndex
        // The card shows the frozen still of the tab the finger rests on (`settle`), or its live
        // card where it has none yet; while the finger sweeps on, the last one stays. A still per
        // tab crossed was a 2-3 MB texture upload and a pop in every frame of a fast sweep (12
        // tabs: 11 hitches, fleet run 4fa95662). At the lift it shows the tab it lands on at once,
        // by its still where there is one, so what grows is the page it grows into (it dropped the
        // still and mounted the live card at the lift: a blank frame and a jump, Aziz 2026-12-03).
        let pageEntry = target ?? settled ?? activeIndex
        let liveCard = target != nil && landing == .live
        let still = liveCard ? nil : stills?.stills[Self.id(entries, pageEntry)]
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.22)
                .frame(width: g.size.width, height: g.size.height)
                .modifier(DockFade(open: state.dockOpen, land: state.landProgress))
                .allowsHitTesting(false)
            DockShelf(height: fisheye.baseTile + 16, top: g.dockTop, leading: g.bandMinX, width: g.bandWidth,
                      open: state.dockOpen, land: state.landProgress)
                .allowsHitTesting(false)
            DockRow(fisheye: fisheye, glyphs: entries.map(Self.symbol), activeIndex: activeIndex, hover: state.hover,
                    top: g.dockTop, width: g.size.width, scroll: state.dockScroll, focus: state.dockFocus, open: state.dockOpen,
                    land: state.landProgress, colors: colors, probe: state.frames)
                .allowsHitTesting(false)
            let shownMidX = g.size.width > 0 ? (g.shownMinX + g.shownWidth / 2) / g.size.width : 0.5
            // One page at a time: a new tab swaps in place and pops (0.95 to 1 and back), not
            // while the card lands.
            DockPagePop(entry: pageEntry, pops: !reduceMotion && target == nil, cardMoves: state.cardMoves) { pop in
                DockPreviewPage(entry: pageEntry, dimmed: pageEntry != previewEntry, still: still, preview: preview,
                                colors: colors, probe: state.frames, shownMidX: shownMidX)
                    .equatable()
                    .modifier(DockPreviewPlacement(
                        label: DockPreviewLabel(symbol: entries.indices.contains(previewEntry) ? Self.symbol(entries[previewEntry]) : "plus",
                                                title: Self.title(entries, previewEntry), entry: previewEntry, count: entries.count,
                                                colors: colors),
                        top: g.dockCardTop, size: g.size, safeLeading: g.safeLeading, safeTrailing: g.safeTrailing,
                        shownMinX: g.shownMinX, shownWidth: g.shownWidth, seenMinX: g.coveredLeading,
                        cardSize: g.dockCardSize, pop: pop, focus: state.dockFocus, open: state.dockOpen,
                        land: state.landProgress, landFrom: state.landFrom, reduceMotion: reduceMotion,
                        screenRadius: screenRadius, recorder: state.landRecorder))
            }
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
    /// The band it spans: from `leading`, `width` wide (the screen between its side insets).
    var leading: CGFloat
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
            .position(x: leading + width / 2, y: top + height / 2 + (1 - open) * -16)
            .frame(width: leading + width, height: top + height + 20, alignment: .topLeading)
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

/// The preview card's label: the tab's glyph, title and "N of M" in a glass capsule. Its text follows
/// Dynamic Type up to xxxLarge (the card is 190 points wide: past that the title would be all
/// ellipsis), and the capsule grows with it rather than clipping at a fixed height.
private struct DockPreviewLabel: View {
    var symbol: String
    var title: String
    var entry: Int
    var count: Int
    var colors: TabsKitTheme.Colors

    /// `space.3` of the design system's 4-point grid: the label's inset from the card's edges (it sat
    /// on the card's bottom edge with 8 pt below and its ends touching the card's sides; Aziz,
    /// 2026-12-03: "looks too close to the rect").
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

/// The card's page: the tab's frozen still (or its live card where it has none yet), laid out as
/// the page is and scaled with the card's width only, its top on the card's top, so at every size
/// the card is the page at that scale (a still stretched to the card's own proportions put the
/// page's rows in the wrong place as the card grew). Rendered again only when the tab or its
/// still changes (`Equatable`).
private nonisolated struct DockPreviewPage: View, Equatable {
    var entry: Int
    /// The finger moved on to another tab: this page stays, dimmed, until the next one settles.
    var dimmed: Bool
    var still: UIImage?
    var preview: (Int) -> AnyView?
    var colors: TabsKitTheme.Colors
    var probe: QuickSlideFrameProbe
    /// The middle of what the docked card shows, as a share of the page's width (0.5; the band's
    /// middle on iPhone Duo's inner display): where New Tab's plus sits.
    var shownMidX: CGFloat = 0.5

    static func == (a: Self, b: Self) -> Bool {
        a.entry == b.entry && a.dimmed == b.dimmed && a.still === b.still && a.shownMidX == b.shownMidX
    }

    @MainActor var body: some View {
        let _ = probe.count("card")
        return ZStack(alignment: .top) {
            // Opaque under the page colour: the theme's page colour can be clear (the terminal
            // draws its own ground), and a see-through card let the page behind show through
            // the preview and the grown page (fleet run f5525c1e, 2026-12-03).
            Color(uiColor: .systemBackground)
            colors.pageBackground
            if let still {
                // The whole page, drawn ahead at the card's width: filled across, top on top.
                Image(uiImage: still).resizable().interpolation(.high).scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .clipped()
            } else if let page = preview(entry) {
                page
            } else {
                GeometryReader { geo in
                    Image(systemName: "plus").font(.system(size: 34, weight: .regular)).foregroundStyle(colors.label)
                        .position(x: geo.size.width * shownMidX, y: geo.size.height / 2)
                }
            }
        }
        .opacity(dimmed ? 0.55 : 1)
        .animation(.easeOut(duration: 0.12), value: dimmed)
    }
}

/// The card page's scale, handed to `content` (the placed card, which scales its page by it about
/// the middle of what the card shows): the `phaseAnimator([0.95, 1.0], trigger: entry)` it replaces,
/// drawn frame by frame. The page rests at 0.95; when another tab's page swaps in
/// (`entry` changes) it springs to 1, and back to rest once its spring has run and the card has
/// stopped moving (`cardMoves`); a swap while it is up sends it back to rest. That is what the phase
/// animator did under the moving card: it moved to its next phase only once the card's glide was
/// over (a probe app on the iPhone Duo simulator: 0.001-0.03 s after the glide's animation was
/// removed; iPhone, base 1a74b198: back 0.49-0.83 s after the swap), and a trigger at its upper
/// phase took it down.
///
/// Drawn by a `TimelineView` from the leg's spring (`DockPagePopCurve.Leg`), only while a leg moves.
/// The phase animator's scale was an animation of its own under the moving card: while it ran the
/// page kept its place on screen as the card moved on, cut at the card's old edge with the dim
/// beside it (iPhone Duo, 40 frames of one slide, by up to 59 points; the iPhone too), and the probe
/// pinned the page with any animated effect there, the scale or the opacity. A `keyframeAnimator`
/// followed the card, but a run it started as the card's glide ended (the way back) drew no frame
/// between 1 and 0.95: the page jumped (iPhone, 3 runs at 8e0c5600; the probe, every such turn);
/// its runs started during the glide or with nothing moving were drawn. No pop (Reduce Motion, the
/// landing): 1.
///
/// The scale goes to the placement, not onto the page here: on iPhone Duo's inner display the card
/// shows the page's band, and the page is cut to the band before it is scaled, so at 0.95 the card
/// shows the band inset as the iPhone's card shows its page, not 2.5 % more page each side from
/// under the Workspaces list or the side strip (27de267c: 11-23 page points). The band is the
/// placement's span, which it animates.
private struct DockPagePop<Content: View>: View {
    var entry: Int
    /// Pops at all (no Reduce Motion, not while the card lands).
    var pops: Bool
    var cardMoves: Bool
    @ViewBuilder var content: (CGFloat) -> Content
    @State private var up = false
    @State private var poppedAt = ContinuousClock.now
    @State private var leg = DockPagePopCurve.Leg.resting
    /// The timeline ticks while `leg` moves.
    @State private var drawing = false

    private struct Turn: Equatable {
        var up: Bool
        var cardMoves: Bool
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !drawing)) { context in
            content(pops ? leg.value(at: context.date) : 1)
        }
        .onChange(of: entry) {
            up.toggle()
            if up { poppedAt = .now }
            spring(to: up ? 1 : DockPagePopCurve.rest)
        }
        .task(id: Turn(up: up, cardMoves: cardMoves)) {
            guard up, let hold = DockPagePopCurve.hold(after: poppedAt.duration(to: .now), cardMoves: cardMoves) else { return }
            if hold > .zero { try? await Task.sleep(for: hold) }
            guard !Task.isCancelled else { return }
            up = false
            spring(to: DockPagePopCurve.rest)
        }
        .task(id: leg) {
            // Past its settling, so the last frame drawn is the leg's end.
            try? await Task.sleep(for: .seconds(DockPagePopCurve.spring.settlingDuration + 0.05))
            if !Task.isCancelled { drawing = false }
        }
    }

    /// A new leg from where the page is now, keeping its speed.
    private func spring(to target: CGFloat) {
        leg = leg.next(to: target, at: .now)
        drawing = true
    }
}

/// The card page's pop on the phase animator's spring: up to 1 at a swap, back to rest after.
enum DockPagePopCurve {
    static let rest: CGFloat = 0.95
    static let spring = Spring(response: 0.22, dampingRatio: 0.8)

    /// One leg of the pop: from `from` (moving at `velocity`) to `to` on `spring`, from `start`.
    struct Leg: Equatable {
        var from: CGFloat
        var to: CGFloat
        var velocity: CGFloat = 0
        var start: Date

        static let resting = Leg(from: rest, to: rest, start: .distantPast)

        func value(at date: Date) -> CGFloat {
            let t = date.timeIntervalSince(start)
            guard t < DockPagePopCurve.spring.settlingDuration else { return to }
            return from + DockPagePopCurve.spring.value(target: to - from, initialVelocity: velocity, time: max(0, t))
        }

        func speed(at date: Date) -> CGFloat {
            let t = date.timeIntervalSince(start)
            guard t > 0, t < DockPagePopCurve.spring.settlingDuration else { return 0 }
            return DockPagePopCurve.spring.velocity(target: to - from, initialVelocity: velocity, time: t)
        }

        /// The leg to `target` from where this one is at `date`.
        func next(to target: CGFloat, at date: Date) -> Leg {
            Leg(from: value(at: date), to: target, velocity: speed(at: date), start: date)
        }
    }

    /// How much longer a pop `elapsed` after its swap stays up: the rest of its spring's duration
    /// (0.22 s), or nil while the card moves (it turns back once the card has stopped).
    static func hold(after elapsed: Duration, cardMoves: Bool) -> Duration? {
        guard !cardMoves else { return nil }
        return max(.zero, .seconds(spring.duration) - elapsed)
    }
}

/// Where the preview card is. Docked: under the shelf, centered on the dock's focus (the point
/// under the finger, behind its spring), so it moves with the magnified tile under the finger
/// rather than hopping from tile to tile. Landing (`landFrom` set): from the rect it had in the
/// last frame before the lift straight into the screen (`QuickSlideLanding`), its corners
/// rounding toward the screen's, its label and hairline fading. Each frame it draws is reported to
/// `recorder` (where a landing starts, and the landing's trace). The page in it spans the band
/// docked (`shownMinX`, `shownWidth`: iPhone Duo's inner display) and what is seen of the page
/// landed (from `seenMinX`: past the Workspaces list, square where it meets the list), straight in
/// between as the zoom's (`OverviewLayout.pageSpan`), so the band lands on its own place. The page is
/// scaled by `pop` (`DockPagePop`) about the span's middle, cut to the span first where the span is
/// not the whole page.
private nonisolated struct DockPreviewPlacement<Label: View>: ViewModifier, Animatable {
    var label: Label
    var top: CGFloat
    var size: CGSize
    var safeLeading: CGFloat
    var safeTrailing: CGFloat
    var shownMinX: CGFloat
    var shownWidth: CGFloat
    var seenMinX: CGFloat
    var cardSize: CGSize
    /// The page's scale in the card (`DockPagePop`): 0.95 at rest, 1 at a pop's peak and landing.
    var pop: CGFloat
    var focus: CGFloat
    var open: CGFloat
    var land: CGFloat
    var landFrom: CGRect?
    var reduceMotion: Bool
    var screenRadius: CGFloat
    var recorder: QuickSlideLandRecorder

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(focus, AnimatablePair(open, land)) }
        set { focus = newValue.first; open = newValue.second.first; land = newValue.second.second }
    }

    @MainActor func body(content: Content) -> some View {
        let full = CGRect(x: seenMinX, y: 0, width: max(0, size.width - seenMinX), height: size.height)
        // Reduce Motion: the card stays where it is and fades into the page (`QuickSlideLayer.land`).
        let p = landFrom != nil && !reduceMotion ? min(max(land, 0), 1) : 0
        let r: CGRect, radius: CGFloat, toPage: CGFloat
        // Its leading corners round toward the screen's, or square where the page meets the list.
        let screenLeading = seenMinX > 0 ? 0 : screenRadius
        let leadingRadius: CGFloat
        if let landFrom {
            r = QuickSlideLanding.rect(from: landFrom, to: full, progress: p)
            radius = QuickSlideLanding.radius(from: QuickSlideLanding.cardRadius, to: screenRadius, progress: p)
            leadingRadius = QuickSlideLanding.radius(from: QuickSlideLanding.cardRadius, to: screenLeading, progress: p)
            toPage = p
            recorder.landingFrame(progress: p, rect: r, radius: radius, opacity: open)
        } else {
            let docked = QuickSlideLanding.dockedCard(focus: focus, top: top, card: cardSize, screenWidth: size.width,
                                                      bottom: size.height - 16, open: open,
                                                      safeLeading: safeLeading, safeTrailing: safeTrailing)
            // A hold that interrupted a landing: the card goes back from where it was into the dock.
            let back = reduceMotion ? 0 : min(max(land, 0), 1)
            r = back > 0 ? QuickSlideLanding.rect(from: docked, to: full, progress: back) : docked
            radius = QuickSlideLanding.radius(from: QuickSlideLanding.cardRadius, to: screenRadius, progress: back)
            leadingRadius = QuickSlideLanding.radius(from: QuickSlideLanding.cardRadius, to: screenLeading, progress: back)
            toPage = back
            recorder.dockedFrame(docked)
        }
        // The page is laid out across the span's width at the rect's scale and slid left by the
        // span's start; the clip below keeps the span (the whole page off iPhone Duo's inner display).
        let span = OverviewLayout.pageSpan(seenMinX: seenMinX, shownMinX: shownMinX, shownWidth: shownWidth,
                                           pageWidth: size.width, cardward: 1 - toPage)
        let k = span.width > 0 ? r.width / span.width : 1
        let page = content.frame(width: max(1, size.width * k), height: max(1, r.height))
        // The span's middle, the pop's anchor: the page's middle on iPhone.
        let anchor = UnitPoint(x: size.width > 0 ? (span.minX + span.width / 2) / size.width : 0.5, y: 0.5)
        let card = Group {
            // Banded (iPhone Duo's inner display; fixed for the layout, so the page keeps its identity
            // through a landing): the page cut to the span, then scaled, so the band is inset at rest.
            if shownMinX > 0 || shownWidth < size.width {
                page.mask(alignment: .topLeading) {
                    Rectangle().frame(width: max(1, span.width * k), height: max(1, r.height)).offset(x: span.minX * k)
                }
            } else {
                page
            }
        }
            .scaleEffect(pop, anchor: anchor)
            .offset(x: -span.minX * k)
            .frame(width: max(1, r.width), height: max(1, r.height), alignment: .topLeading)
            .overlay(alignment: .bottom) {
                label
                    .padding(.horizontal, DockPreviewLabel.inset)
                    .padding(.bottom, DockPreviewLabel.inset)
                    .opacity(Double(1 - QuickSlideLanding.smoothstep(0, 0.25, p)))
            }
        // A hairline instead of a blurred shadow: the card moves every frame, and a shadow that
        // moves is re-blurred every frame.
        let hairline = Color.white.opacity(0.18 * Double(1 - p))
        return Group {
            if seenMinX > 0 {
                let corners = RectangleCornerRadii(topLeading: leadingRadius, bottomLeading: leadingRadius,
                                                   bottomTrailing: radius, topTrailing: radius)
                card.clipShape(UnevenRoundedRectangle(cornerRadii: corners, style: .continuous))
                    .overlay { UnevenRoundedRectangle(cornerRadii: corners, style: .continuous).strokeBorder(hairline, lineWidth: 1) }
            } else {
                card.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(hairline, lineWidth: 1) }
            }
        }
        .opacity(Double(open))
        .position(x: r.midX, y: r.midY)
    }
}
#endif
