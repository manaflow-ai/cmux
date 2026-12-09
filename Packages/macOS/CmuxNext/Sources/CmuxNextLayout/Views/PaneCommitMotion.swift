import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// The panes' move at a layout change that is one commit, for one screen.
///
/// A split, a close, a zoom or an unzoom shows in one commit (`ScreenContentView+SnapFrame`): each pane host whose
/// rect changed gets additive Core Animation `position` and `bounds.size` springs from where it showed to zero, while
/// content is already final. Completion opacity steps (`endOpacityKey`) are render-server timed in the same
/// transaction so a main-thread stall never leaves stale panes or unzoom snapshots visible; `finish()` cleans up state.
///
/// - Coming panes collapse at the edge away from their giver, or at the abutting edge when end-appended/prepended.
/// - Shrinking opaque panes show ground strips below their clip (`PaneCommitMotion+Layers`); translucent ones show none.
/// - Leaving/covered/returning panes are cut against all overlapping moving panes (`PaneCommitMotion+Under`).
/// - Unzoom hides the last-frame giver's live layer (`opacity = 0`) under `PaneLastFrameView` and masks returning chrome.
/// - All in-window views ride by default (`NSView.paneRidesCommitMotion`); only own-window or `< 1 pt` views opt out.
/// - Owned by the screen's ``PaneZoomDim``; keeps no strong reference to the screen.
@MainActor
final class PaneCommitMotion {
    /// A change whose panes move.
    enum Act {
        /// Panes came and none left.
        case split
        /// Panes left and none came.
        case close
        /// One pane takes its screen: it grows over the panes that it covers, which stay as they show under it.
        case zoom
        /// The pane that had its screen closes to its place over the panes that come back, which show at their places.
        case unzoom

        var spring: MotionSpring {
            switch self {
            case .split: .split
            case .close: .paneClose
            case .zoom: .zoom
            case .unzoom: .unzoom
            }
        }

        /// The act that takes a screen from the panes `old` to the panes `new`; nil: the change shows in one frame.
        init?(from old: Set<PaneID>, to new: Set<PaneID>) {
            if new.isStrictSuperset(of: old) { self = .split } else if old.isStrictSuperset(of: new) { self = .close } else { return nil }
        }
    }

    /// One pane host in an act: where its layer showed before the act, and where the act's layout puts it.
    struct Change {
        let host: PaneHostView
        let old: CGRect
        let new: CGRect
        /// The act brought the pane: `old` is where it starts, with no room.
        var comes = false

        /// How far the layer's origin is from its place when the move starts, and how much larger it is.
        var origin: CGPoint { CGPoint(x: old.minX - new.minX, y: old.minY - new.minY) }
        var size: CGSize { CGSize(width: old.width - new.width, height: old.height - new.height) }
    }

    /// What the screen showed when a change came, kept until the pass that shows the change.
    struct Armed {
        var act: Act?
        let panes: Set<PaneID>
        let zoomed: Bool
        let frames: [ObjectIdentifier: CGRect]
        let scrollBases: [PaneID: ScrollBasis]
        var still = false
        var roundTrip = false
    }

    /// The frame clock ends the motion when this part of the spring's way is left: where the spring's animation ends
    /// too (`Motion.springAnimation`), so the count cuts no animation before its own end.
    static let rest = 0.002

    private var armed: Armed?
    /// Seconds of frame time left in the motion.
    private var remaining: TimeInterval = 0
    /// The frame ticks that a motion whose time is spent stayed for the pass of a change that waits (``step(_:)``).
    private var overtime = 0
    /// One number for each act, in the keys of its animations.
    var serial = 0
    /// Each animation in flight.
    var moved: [(layer: CALayer, key: String)] = []
    /// The media time at which the moves of the act being placed begin (``begin(_:on:)``); nil: with their commit.
    var begins: CFTimeInterval?
    /// Clips temporarily rounded with direct `cornerRadius` + `masksToBounds` during motion (no offscreen mask pass).
    var roundedClips: [ObjectIdentifier: (host: PaneHostView, layer: CALayer, radius: CGFloat, curve: CALayerCornerCurve, masksToBounds: Bool)] = [:]
    /// The pane hosts that show ground strips, and the largest size each showed in this motion.
    var grounds: [ObjectIdentifier: (layer: CALayer, extent: CGSize)] = [:]
    /// The contents that keep their own old picture until the motion's end (``PaneCommitMotionHolding``), by pane host,
    /// each with that host: the content's view can leave its pane before the end (a tab that closes), the host stays.
    var holds: [ObjectIdentifier: (host: PaneHostView, holder: any PaneCommitMotionHolding)] = [:]; var armedHoldIDs: Set<ObjectIdentifier> = []
    /// The hosts of the panes that a close or zoom took out, under every other pane until the motion's end.
    var under: [UnderEntry] = []
    /// The last frame of an unzoom's pane, from the turn that gives the sizes to the pass that shows the unzoom.
    var taken: Taken?
    /// The view that shows an unzoom's last frame over its pane's content.
    var lastFrame: NSView?
    /// Live last-frame giver layer hidden (`opacity = 0`) beneath ``lastFrame`` during unzoom to avoid double-draw.
    var hiddenUnzoomContent: (layer: CALayer, opacity: Float)?
    /// The host that an unzoom put above the other panes, with the `zPosition` that its layer had.
    var raised: (host: PaneHostView, z: CGFloat)?
    /// The hosts under moving panes that show only outside them until the motion's end (`PaneCommitMotion+Under`).
    var cuts: [ObjectIdentifier: PaneHostView] = [:]
    /// Overlay chrome hosts masked under the unzoom cutout until the motion's end (`PaneCommitMotion+Under`).
    var chromeCuts: [ObjectIdentifier: PaneHostView] = [:]
    private enum MotionActivity {
        case idle
        case active(holdID: UUID?)
    }

    /// Called with `true` when commit motion starts and `false` when ``finish()`` drains it.
    var onMotionActiveChanged: ((Bool) -> Void)?
    private var motionActivity: MotionActivity = .idle
    /// The contents of the moving panes that heard the move begin (``PaneCommitMotionRiding/paneCommitMotionDidBegin()``),
    /// by view: each hears its end in ``finish()``, once, also when its pane left the screen meanwhile.
    var riding: [ObjectIdentifier: any PaneCommitMotionRiding] = [:]
    /// Hides the panes that a close took out (``keepsDeparted(on:)``); ``finish()`` runs it.
    private var departs: (@MainActor () -> Void)?
    /// The pass that shows a close began and did not place its panes yet: what the close took out still shows.
    private var passBegan = false

    /// A pane still moves: the frames go on until the motion's time is spent.
    var inFlight: Bool { remaining > 0 }

    /// Whether a change of `screen` moves its panes now.
    private func moves(on screen: ScreenContentView) -> Bool {
        screen.context.movesPanesAtCommit && screen.window != nil && !screen.isHiddenOrHasHiddenAncestor
    }

    /// `screen` is about to apply `layout` (`zoomed`: single zoomed pane); `still`: nothing can move.
    func layoutWillChange(on screen: ScreenContentView, to layout: ScreenLayout, zoomed: Bool, structural: Bool, still: Bool) {
        guard structural || screen.zoomed != zoomed else { return }
        // A daemon echo that only replaces synthetic provisional ColumnID/RowID values while preserving the exact
        // pane sets in every structural slot keeps any in-flight motion running untouched.
        if structural, screen.zoomed == zoomed, screen.layout.hasSamePaneSlots(as: layout) { return }
        var next = armed ?? Armed(act: nil, panes: Set(screen.layout.panes), zoomed: screen.zoomed,
                                  frames: Self.shown(screen.subviews), scrollBases: Self.scrollBases(on: screen))
        let panes = Set(layout.panes)
        next.roundTrip = false
        if !structural || still || next.still {
            next.act = nil
        } else if next.zoomed == zoomed, next.panes == panes {
            next.act = nil; next.roundTrip = true
        } else if next.zoomed {
            next.act = !zoomed && next.panes.count == 1 && panes.isStrictSuperset(of: next.panes) ? .unzoom : nil
        } else if zoomed {
            next.act = panes.count == 1 && next.panes.isStrictSuperset(of: panes) ? .zoom : nil
        } else {
            next.act = Act(from: next.panes, to: panes)
        }
        armed = next
    }

    /// The change that waits for its frame is a zoom that can move its pane.
    var zooms: Bool { armed?.act == .zoom }
    /// The change that waits for its frame is an unzoom that can move its pane.
    var unzooms: Bool { armed?.act == .unzoom }
    /// The change that waits for its frame is an act (a split, a close, a zoom or an unzoom), with the move on or off.
    var acts: Bool { armed?.act != nil }

    /// Starts own-picture holds and captures unzoom's last frame before sizes change.
    /// Terminal riding starts in ``panesPlaced(on:)`` after `place(_:anchor:)` updates `wanted`, so a stale
    /// pre-motion `inFlight` resize is never stamped with the new commit-motion generation.
    func sizesWillChange(on screen: ScreenContentView) {
        guard let armed, let act = armed.act, moves(on: screen) else { return }
        for pane in armed.panes {
            guard let host = screen.context.hosts[pane], let old = armed.frames[ObjectIdentifier(host)], holds[ObjectIdentifier(host)] == nil,
                  let new = screen.paneFrames[pane]?.targetRect, new.width < old.width - 0.5 || new.height < old.height - 0.5,
                  let holder = host.content.paneCommitMotionHolder, holder.paneCommitMotionHoldKind == .ownPicture else { continue }
            holds[ObjectIdentifier(host)] = (host: host, holder: holder)
            armedHoldIDs.insert(ObjectIdentifier(host))
            holder.beginPaneCommitMotionHold()
        }
        if act == .unzoom, taken == nil, let host = armed.panes.first.flatMap({ screen.context.hosts[$0] }), holds[ObjectIdentifier(host)] == nil {
            taken = Self.takeLastFrame(of: host)
        }
    }

    /// `host`'s content hears its move begin, once a motion; `zooms`: the move is a zoom, which it hears first.
    private func beginRiding(_ host: PaneHostView, zooms: Bool) {
        guard let rider = host.content.paneCommitMotionRider, riding[ObjectIdentifier(rider)] == nil else { return }
        riding[ObjectIdentifier(rider)] = rider
        if zooms { rider.paneCommitMotionWillZoom() }
        rider.paneCommitMotionDidBegin()
    }

    /// Whether departed panes stay shown under moving panes until ``finish()`` hides them (close and zoom).
    func keepsDeparted(on screen: ScreenContentView) -> Bool {
        let keep = armed?.act == .close || armed?.act == .zoom || (armed?.roundTrip == true && inFlight && !under.isEmpty)
        guard keep, moves(on: screen) else { return false }
        passBegan = true
        departs = { [weak screen] in
            guard let screen, screen.context.hideRetiredShown(of: screen.screenID) else { return }
            screen.context.afterCommit { [weak screen] in screen?.releaseDeparted() }
        }
        return true
    }

    /// For a probe's note: that each of `riders` rides, or the opt-out reason for each one that does not.
    private static func ride(of riders: [PaneHostView]) -> String {
        let reasons = Set(riders.compactMap(\.content.paneCommitMotionOptOutReason))
        return reasons.isEmpty
            ? "each rides: true"
            : "each rides: false, the top view that does not ride: \(reasons.sorted().joined(separator: ", "))"
    }

    private static func shown(_ views: [NSView]) -> [ObjectIdentifier: CGRect] {
        var frames: [ObjectIdentifier: CGRect] = [:]
        for view in views where !view.isHidden && view.alphaValue > 0 {
            if let layer = view.layer { frames[ObjectIdentifier(view)] = layer.frame }
        }
        return frames
    }

    /// A pass of `screen` placed the panes and the dividers. The pass that shows a change starts its move, or, for a
    /// change that shows in one frame, ends a motion in flight: its panes are at their places in that frame.
    /// Returns the pane that a zoom or an unzoom moves from this pass on, for the dim; nil: no such move starts here.
    @discardableResult
    func panesPlaced(on screen: ScreenContentView) -> Placement {
        guard let armed else { return .none }
        self.armed = nil
        let batchHolds = armedHoldIDs
        armedHoldIDs = []
        overtime = 0
        passBegan = false
        let last = taken
        taken = nil
        if isRoundTrip(armed, batchHolds: batchHolds, on: screen) { return .roundTrip }
        guard let act = armed.act, moves(on: screen) else {
            // Only an act gets a note: a change of no act is not a move that did not come, and a record has few places.
            if let act = armed.act { MotionTrace.note("layout.commit: \(act) in one frame (the panes move at a commit: false)") }
            finish()
            return .none
        }
        var staying: [Change] = [], coming: [PaneHostView] = []
        for pane in screen.paneFrames.keys {
            guard let host = screen.context.hosts[pane], host.superview === screen, !host.isHidden, let layer = host.layer else { continue }
            if let old = armed.frames[ObjectIdentifier(host)] {
                staying.append(Change(host: host, old: old, new: layer.frame))
            } else {
                coming.append(host)
            }
        }
        var changes = staying.filter { $0.old != $0.new }
        var riders = changes.map(\.host)
        // An unzoom's other panes show at their places from this frame, with no move: they need not ride.
        for host in act == .unzoom ? [] : coming {
            riders.append(host)
            let isFloating = screen.baseGeometry.floatingCards[host.pane] != nil
            guard !isFloating, let new = host.layer?.frame, let old = Self.start(of: new, among: staying) else { continue }
            changes.append(Change(host: host, old: old, new: new, comes: true))
        }
        let time = Motion.panes.spring(act.spring).settlingTime(within: Self.rest)
        // A close moves when each pane that it took out still shows on this screen: a pane that went to another screen
        // would leave the window's backdrop where its neighbours grow. A zoom moves when the panes that still show
        // are the tiled panes that it covers and no other: a floating pane that goes with the zoom goes in one frame.
        let leaving = act == .split || act == .unzoom ? [] : screen.subviews.compactMap { $0 as? PaneHostView }.filter { $0.isLeaving && !$0.isHidden }
        let gone = armed.panes.subtracting(screen.layout.panes), kept = Set(leaving.map(\.pane))
        let covered = act == .split || act == .unzoom || (act == .close ? kept.isSuperset(of: gone) : kept == gone)
        // An unzoom moves when its one pane has its old picture for the room that its clip still shows (its last frame,
        // or its own hold), and its screen has no floating pane: the pane goes above each other pane of its screen.
        let closes = act != .unzoom || (changes.count == 1 && screen.baseGeometry.floatingCards.isEmpty
            && (last?.host === changes[0].host || changes[0].host.holdsContentForMove))
        guard !changes.isEmpty, time > 0, covered, closes, riders.allSatisfy({ $0.content.paneRidesCommitMotion }) else {
            MotionTrace.note("layout.commit: \(act) in one frame (panes that change: \(changes.count), time: \(time), covered: \(covered), "
                + "closes: \(closes), \(Self.ride(of: riders)))")
            finish()
            return .none
        }
        let lead = Self.startLead(of: act, on: screen)
        let endTime = max(remaining, time + lead)
        MotionTrace.note("layout.commit: \(act) moves \(changes.count) panes for \(time) s")
        serial += 1
        begins = lead > 0 ? CACurrentMediaTime() + lead : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropLastFrame() // a second act in an unzoom's time: no old picture shows over a new layout
        if act != .unzoom { uncutChrome(); lower() }
        keepUnder(leaving, on: screen, scrollBases: armed.scrollBases, duration: endTime)
        // Cut still-leaving `under` hosts (across all interrupting acts) plus unzoom returning panes against all
        // moving panes so translucent mode never bleeds through.
        let returning = act == .unzoom ? coming + staying.map(\.host).filter { $0 !== changes[0].host } : []
        var cutTargets = under.map(\.host)
        if !returning.isEmpty {
            let seen = Set(cutTargets.map(ObjectIdentifier.init))
            cutTargets.append(contentsOf: returning.filter { !seen.contains(ObjectIdentifier($0)) })
        }
        cut(cutTargets, by: changes, act.spring)
        for change in changes {
            beginRiding(change.host, zooms: act == .zoom)
            guard let layer = change.host.layer else { continue }
            move(layer, act.spring, origin: change.origin, size: change.size)
            moveRing(of: change, act.spring)
            moveClip(of: change, act.spring, showsOldPicture: act == .unzoom && last?.host === change.host)
            showGround(beside: change, duration: endTime)
        }
        if act == .unzoom {
            closeOver(changes[0], last: last, others: returning, act.spring, duration: endTime)
        }
        for view in screen.dividerViews.values where !view.isHidden {
            guard let layer = view.layer else { continue }
            let new = layer.frame
            if let old = armed.frames[ObjectIdentifier(view)] {
                guard old != new else { continue }
                move(layer, act.spring, origin: CGPoint(x: old.minX - new.minX, y: old.minY - new.minY),
                     size: CGSize(width: old.width - new.width, height: old.height - new.height))
            } else if let edge = changes.lazy.compactMap({ Self.edge(of: $0, at: new) }).first {
                move(layer, act.spring, origin: edge, size: .zero)
            }
        }
        CATransaction.commit()
        begins = nil
        remaining = endTime
        if case .idle = motionActivity, remaining > 0 {
            let holdID = MainFrameBudget.beginLiveMotionHold(reason: "pane.commit.\(act)")
            motionActivity = .active(holdID: holdID)
            onMotionActiveChanged?(true)
        }
        screen.context.requestFrames()
        return act == .zoom || act == .unzoom ? .started(act: act, change: changes[0]) : .none
    }

    /// The seconds a split's moves begin after the pass that adds them: one refresh of the window's display.
    ///
    /// A move that begins with its commit is on its way before a frame shows it: the render server shows a commit
    /// some refreshes after the pass that made it, and a split's spring is short, so the new pane was first seen well
    /// away from the edge that it comes from. A move that begins one refresh later has where the panes showed until
    /// then (``begin(_:on:)``): the frame that first shows the split shows the new pane nearer that edge, and the rest
    /// of its way follows in the spring's own steps. The frame clock counts the same lead (`endTime`), so ``finish()``
    /// cuts no spring before its end. A close, a zoom and an unzoom begin with their commit: a zoom's dim steps on the
    /// frame clock beside its pane's move.
    static func startLead(of act: Act, on screen: ScreenContentView) -> TimeInterval {
        guard act == .split, let window = screen.window else { return 0 }
        return MotionClock.forWindow(window).nextFrameInterval
    }

    /// Where a pane that comes into `rect` starts: with no room on the edge away from the pane that gave it its room,
    /// or, for an end-appended/prepended column or row with zero overlap, collapsed at the edge abutting its neighbour.
    private static func start(of rect: CGRect, among staying: [Change]) -> CGRect? {
        var giver: Change?
        var most: CGFloat = 0
        for change in staying {
            let shared = change.old.intersection(rect)
            let area = shared.isNull ? 0 : shared.width * shared.height
            if area > most { (giver, most) = (change, area) }
        }
        guard let now = giver?.new else { return endAppendStart(of: rect, among: staying) }
        if now.maxX <= rect.minX + 1 { return CGRect(x: rect.maxX, y: rect.minY, width: 0, height: rect.height) }
        if now.minX >= rect.maxX - 1 { return CGRect(x: rect.minX, y: rect.minY, width: 0, height: rect.height) }
        if now.maxY <= rect.minY + 1 { return CGRect(x: rect.minX, y: rect.maxY, width: rect.width, height: 0) }
        if now.minY >= rect.maxY - 1 { return CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 0) }
        return nil
    }

    /// Steps motion time by `dt` (deferring finish up to `commitBound` while a new change waits for its pass).
    func step(_ dt: Double) {
        guard remaining > 0 else { return }
        // A probe's count while `debug.motion` records: one sample for each frame tick with a move in flight (the
        // layout's springs give none in a move: no pane is on one), its value the animations on the layers.
        if MotionTrace.isEnabled { MotionTrace.sample("layout.commit", Double(moved.count)) }
        if armed != nil, remaining - dt <= PaneZoomDim.spent, overtime <= ScreenContentView.commitBound {
            overtime += 1
            return
        }
        remaining -= dt
        if remaining <= PaneZoomDim.spent { finish() }
    }

    /// Cancels any waiting change and ends the active motion immediately (``finish()``).
    func cancel() {
        if let act = armed?.act { MotionTrace.note("layout.commit: \(act) in one frame (cancelled before its frame)") }
        armed?.act = nil
        armed?.roundTrip = false
        armed?.still = true
        armedHoldIDs = []
        taken = nil
        finish()
    }

    /// Ends the motion now, clearing moves, clips, ground strips, cutouts, last frame, and departed hosts.
    func finish() {
        remaining = 0
        overtime = 0
        let held = Array(holds.values)
        holds = [:]
        armedHoldIDs = []
        for hold in held { endHold(hold.holder, of: hold.host) }
        let rode = Array(riding.values)
        riding = [:]
        for rider in rode { rider.paneCommitMotionDidEnd() }
        // Between the begin of a close's pass and its panes' placement, what it took out shows.
        let departs = passBegan ? nil : self.departs
        if departs != nil { self.departs = nil }
        if !moved.isEmpty || !roundedClips.isEmpty || !grounds.isEmpty || !under.isEmpty || !cuts.isEmpty || !chromeCuts.isEmpty
            || lastFrame != nil || hiddenUnzoomContent != nil || raised != nil || departs != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            departs?()
            for (layer, key) in moved { layer.removeAnimation(forKey: key) }
            moved = []
            restoreRoundedClips()
            for ground in grounds.values { Self.strips(of: ground.layer).forEach { $0.removeFromSuperlayer() } }
            grounds = [:]
            for entry in under {
                entry.host.layer?.removeAnimation(forKey: Self.endOpacityKey)
                entry.host.layer?.zPosition = entry.z
            }
            under = []
            uncutAll()
            dropLastFrame()
            lower()
            CATransaction.commit()
        }
        if case .active(let holdID) = motionActivity {
            motionActivity = .idle
            onMotionActiveChanged?(false)
            MainFrameBudget.endLiveMotionHold(holdID)
        }
    }
}
