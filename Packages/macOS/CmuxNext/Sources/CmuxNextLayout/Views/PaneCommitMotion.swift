import AppKit
import CmuxNextDesign

/// The panes' move at a layout change that is one commit, for one screen.
///
/// A split, a close, a zoom or an unzoom shows in one commit: the frame that shows it has each pane and its content
/// at the place and size of the layout after it, and no later frame lays a pane out
/// (`ScreenContentView+SnapFrame`). This object makes that frame the start of a move: each pane host whose rect
/// changed gets animations of its layer's `position` and `bounds.size` that add to the layer's value, from where the
/// pane showed to zero, so the pane's clip goes from its old rect to its new one on the render server, over content
/// that is already final. The move puts no view into another parent and changes no frame. It makes no view, but
/// for the one that shows an unzoom's last frame.
///
/// - A pane that comes starts with no room on the edge of its rect that is away from the pane that gave it its room,
///   so the two panes' edges go together.
/// - A pane that gets smaller shows its own ground beside its content until its edge is there (`PaneCommitMotion+Layers`).
/// - A pane's ring and the dividers get the same move.
/// - A pane that a close took out, or that a zoom covers, does not move: it stays as it shows, under the panes that
///   take its room, and hides in the frame that ends the motion (``keepsDeparted(on:)``).
/// - An unzoom's pane closes from its screen's size to its place over the panes that come back, which do not move.
///   Its last frame shows at its old size under its moving clip (`PaneCommitMotion+Unzoom`); with no last frame
///   and no picture of its own the unzoom shows in one frame.
/// - A second act while the panes move adds its own move: each pane goes on from where it shows, with no jump.
/// - Only content that rides moves (`NSView.paneRidesCommitMotion`): an act that changes a pane with another kind
///   of content shows in one frame, whole.
/// - A content that keeps its own old picture while its pane gets smaller (``PaneCommitMotionHolding``) hears the
///   start of its hold before a pane hears a size, and its end in the frame that ends the motion.
/// - No content is offset against its pane: a content's top leading corner is on its pane's in each frame.
///
/// The moves run on the render server. This object counts their time in the layout's frame ticks (``step(_:)``): it
/// has no timer, and the tick in which the time is spent takes the moves away. The screen's ``PaneZoomDim`` owns
/// one and tells it what happens; it keeps no strong reference to the screen.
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
    private struct Armed {
        var act: Act?
        let panes: Set<PaneID>
        let zoomed: Bool
        /// Each shown subview's layer frame (the pane hosts and the dividers).
        let frames: [ObjectIdentifier: CGRect]
        /// ``cancel()`` came while this change waited: `frames` are not where the panes show now, so no change that
        /// comes before the pass moves from them.
        var still = false
    }

    /// The frame clock ends the motion when this part of the spring's way is left: where the spring's animation ends
    /// too (`Motion.springAnimation`), so the count cuts no animation before its own end.
    static let rest = 0.002

    private var armed: Armed?
    /// Seconds of frame time left in the motion.
    var remaining: TimeInterval = 0
    /// The frame ticks that a motion whose time is spent stayed for the pass of a change that waits (``step(_:)``).
    private var overtime = 0
    /// One number for each act, in the keys of its animations.
    var serial = 0
    /// Each animation in flight.
    var moved: [(layer: CALayer, key: String)] = []
    /// The clips that a mask rounds while they move (`PaneCommitMotion+ClipMask`).
    var clipMasks: [CALayer] = []
    /// The pane hosts that show ground strips, and the largest size each showed in this motion.
    var grounds: [ObjectIdentifier: (layer: CALayer, extent: CGSize)] = [:]
    /// The contents that keep their own old picture until the motion's end (``PaneCommitMotionHolding``), by pane host,
    /// each with that host: the content's view can leave its pane before the end (a tab that closes), the host stays.
    var holds: [ObjectIdentifier: (host: PaneHostView, holder: any PaneCommitMotionHolding)] = [:]
    /// The hosts of the panes that a close took out, under every other pane until the motion's end, each with the
    /// `zPosition` that its layer had.
    var under: [(host: PaneHostView, z: CGFloat)] = []
    /// The last frame of an unzoom's pane, from the turn that gives the sizes to the pass that shows the unzoom.
    var taken: Taken?
    /// The view that shows an unzoom's last frame over its pane's content.
    var lastFrame: NSView?
    /// The host that an unzoom put above the other panes, with the `zPosition` that its layer had.
    var raised: (host: PaneHostView, z: CGFloat)?
    /// The hosts under other panes that show only outside them until the motion's end (`PaneCommitMotion+Cut`).
    var cuts: [ObjectIdentifier: PaneHostView] = [:]
    /// The contents of the moving panes that heard the move begin (``PaneCommitMotionRiding/paneCommitMotionDidBegin()``),
    /// by view: each hears its end in ``finish()``, once, also when its pane left the screen meanwhile.
    var riding: [ObjectIdentifier: any PaneCommitMotionRiding] = [:]
    /// The layer moves of the split that this turn showed, until the turn's commit (`PaneCommitMotion+Arrive`).
    var arrival: (serial: Int, moves: @MainActor (MotionSpring) -> Void)?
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

    /// `screen` is about to apply `layout` (`zoomed`: as one zoomed pane); it still has the layout before. `still`:
    /// nothing can move (the root runs no frames, a canvas, a page that has the whole window). A change that came
    /// before the last one showed keeps what the screen showed before both. A zoom moves its pane when it is the only
    /// change that waits and one pane of the layout before takes the screen; an unzoom moves the pane that had the
    /// screen when it is the only change that waits and each pane that showed stays.
    func layoutWillChange(on screen: ScreenContentView, to layout: ScreenLayout, zoomed: Bool, structural: Bool, still: Bool) {
        guard structural || screen.zoomed != zoomed, still || !renamesOnly(on: screen, to: layout, zoomed: zoomed) else { return }
        let alone = armed == nil
        var next = armed ?? Armed(act: nil, panes: Set(screen.layout.panes), zoomed: screen.zoomed, frames: Self.shown(screen.subviews))
        let panes = Set(layout.panes)
        if !structural || still || next.still {
            next.act = nil
        } else if next.zoomed {
            next.act = alone && !zoomed && next.panes.count == 1 && panes.isStrictSuperset(of: next.panes) ? .unzoom : nil
        } else if zoomed {
            next.act = alone && panes.count == 1 && next.panes.isStrictSuperset(of: panes) ? .zoom : nil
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

    /// `screen` is about to give its panes the sizes of the change that waits for its frame: no pane heard a size yet.
    /// Each pane that stays and gets smaller in a change that can move, and whose content keeps its own picture, starts
    /// its hold. A content that holds from an act before goes on: its hold ends with the last motion. An unzoom's
    /// pane that holds no picture of its own gives its last frame here, one time (`PaneCommitMotion+Unzoom`).
    func sizesWillChange(on screen: ScreenContentView) {
        guard let armed, let act = armed.act, moves(on: screen) else { return }
        for pane in armed.panes {
            guard let host = screen.context.hosts[pane], let old = armed.frames[ObjectIdentifier(host)], holds[ObjectIdentifier(host)] == nil,
                  let new = screen.paneFrames[pane]?.targetRect, new.width < old.width - 0.5 || new.height < old.height - 0.5,
                  let holder = host.content.paneCommitMotionHolder, holder.paneCommitMotionHoldKind == .ownPicture else { continue }
            holds[ObjectIdentifier(host)] = (host: host, holder: holder)
            holder.beginPaneCommitMotionHold()
        }
        guard act == .unzoom, taken == nil, let host = armed.panes.first.flatMap({ screen.context.hosts[$0] }) else { return }
        if holds[ObjectIdentifier(host)] == nil { taken = Self.takeLastFrame(of: host) }
    }

    /// The pass that shows `screen`'s change begins, before it places the panes. Whether the panes that the change
    /// took out stay on the screen: at a close and at a zoom that can move they do, as they show, so the panes that
    /// take their room grow over them and not over the window's backdrop. ``finish()`` hides them: at the motion's
    /// end, or in this same pass when the change shows in one frame after all. A zoom's panes are not torn down: the
    /// screen keeps them for the unzoom (`LayoutViewContext.Retirement.zoom`).
    func keepsDeparted(on screen: ScreenContentView) -> Bool {
        guard let act = armed?.act, act == .close || act == .zoom, moves(on: screen) else { return false }
        passBegan = true
        departs = { [weak screen] in
            guard let screen, screen.context.hideRetiredShown(of: screen.screenID) else { return }
            screen.context.afterCommit { [weak screen] in screen?.releaseDeparted() }
        }
        return true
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
    func panesPlaced(on screen: ScreenContentView) -> (act: Act, change: Change)? {
        guard let armed else { retimeArrival(on: screen); return nil }
        self.armed = nil
        overtime = 0
        passBegan = false
        let last = taken
        taken = nil
        guard let act = armed.act, moves(on: screen) else {
            // An act gets a note, and so does a motion in flight that a change of no act ends: any other change of no act
            // is not a move that did not come, and a record has few places.
            if let act = armed.act {
                MotionTrace.note("layout.commit: \(act) in one frame (the panes move at a commit: false)")
            } else if inFlight {
                MotionTrace.note("layout.commit: the motion ends early, a structural change with no act (remaining: \(remaining))")
            }
            finish()
            return nil
        }
        var staying: [Change] = [], coming: [PaneHostView] = []
        for pane in screen.paneFrames.keys.sorted() { // one order on every run: a pick among the panes never rests on a hash
            guard let host = screen.context.hosts[pane], host.superview === screen, !host.isHidden, let layer = host.layer else { continue }
            if let old = armed.frames[ObjectIdentifier(host)] {
                staying.append(Change(host: host, old: old, new: layer.frame))
            } else {
                coming.append(host)
            }
        }
        let changed = staying.filter { $0.old != $0.new }
        // A close's pane whose content does not ride (a page drawn in its own window) and that only grows where it is
        // shows at its new rect from this frame, with no move. The room it takes was the closed pane's, which stays under
        // it to the motion's end: no hole opens, and it covers no pane that moves. The other panes still move; before,
        // one such pane showed the whole close in one frame.
        let stayed = act == .close ? changed.filter { !$0.host.content.paneRidesCommitMotion && $0.new.contains($0.old) }.map(\.host) : []
        var changes = changed.filter { change in !stayed.contains { $0 === change.host } }
        var riders = changes.map(\.host)
        // An unzoom's other panes show at their places from this frame, with no move: they need not ride.
        for host in act == .unzoom ? [] : coming {
            riders.append(host)
            // A floating pane shows at its place at once: it has no move of its own.
            guard screen.baseGeometry.floatingCards[host.pane] == nil, let new = host.layer?.frame else { continue }
            changes.append(Change(host: host, old: start(of: host, in: new, among: staying), new: new, comes: true))
        }
        // A camera that moves in this pass (the strip's or a row column's reveal of a new column or row past the screen's
        // edge) moves on the `scroll` spring. A split's panes then take that spring too: the camera and the panes are one
        // motion on one curve that lands in one frame, not two motions that part on the way.
        let spring = act == .split && Self.cameraMoves(on: screen) ? MotionSpring.scroll : act.spring
        let time = Motion.panes.spring(spring).settlingTime(within: Self.rest)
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
                + "closes: \(closes), \(Self.ride(of: riders + stayed)))")
            finish()
            return nil
        }
        if MotionTrace.isEnabled {
            MotionTrace.note("layout.commit: \(act) moves \(changes.count) panes for \(time) s (spring: \(spring), at their place: \(stayed.count); "
                + changes.map { "\($0.host.pane.rawValue)\($0.comes ? Self.arrivalNote(of: $0.host) : "") \(Self.rectNote($0.old)) -> \(Self.rectNote($0.new))" }
                    .joined(separator: "; ") + ")")
        }
        serial += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropLastFrame() // a second act in an unzoom's time: no old picture shows over a new layout
        keepUnder(leaving)
        // The panes under others show only where no pane over them is (`+Cut`): a close's panes taken out (and, in a
        // split, those of a close before that still show), under every other pane; a zoom's covered panes and an
        // unzoom's others, under its one pane. Each hole goes with its pane's moves, of this act and of acts before. Cut
        // before the moves: a pane that an act before cut and that moves now loses that cut first, so its clip's rounded
        // mask (`PaneCommitMotion+ClipMask`) can go on.
        // A zoom's or an unzoom's one pane is the hole at every pane count: another change (a floating pane's) is no
        // second hole, and `changes` is in pane id order, not the zoomed pane first. A see-through pane hides nothing under it.
        let single = act == .zoom ? screen.layout.panes.first : act == .unzoom ? armed.panes.first : nil
        let mover = changes.first(where: { $0.host.pane == single }) ?? changes[0]
        let others = act == .unzoom ? coming + staying.map(\.host).filter { $0 !== mover.host } : leaving
        let one = act == .zoom || act == .unzoom, layered = act == .close || (one && (changes.count == 1 || mover.host.pane == single))
        cut(layered ? others : [], by: one ? [mover] : changes, still: !one, spring) // the panes' spring: a camera's, at a split
        for change in changes {
            // Before its layers move: a terminal keeps its last whole picture from this frame to the motion's end.
            guard let rider = change.host.content.paneCommitMotionRider else { continue }
            // Only a zoom or an unzoom asks for the last whole picture: its one pane covers the others, and a
            // full-screen program that repaints the whole screen shows a blank on the way. A split's or a close's
            // panes show their new picture at once, as the design asks: a grower's final picture is only uncovered.
            rider.paneCommitMotionKeepsLastPicture(act == .zoom || act == .unzoom)
            if riding[ObjectIdentifier(rider)] == nil {
                riding[ObjectIdentifier(rider)] = rider
                rider.paneCommitMotionDidBegin()
            }
        }
        let moves = layerMoves(changes, lines: Self.lines(on: screen, from: armed.frames, changes: changes), unzooms: act == .unzoom ? last?.host : nil)
        moves(spring)
        if act == .unzoom {
            // The others: the panes that come back, or, in a zoom's move, the panes that it still kept under.
            closeOver(changes[0], last: last, others: others, act.spring)
        }
        if act == .split, spring != .scroll {
            // A camera that starts later in the turn takes the holes (`+Cut`) onto its spring too, and hides the panes
            // that a close left under (their holes would lag the camera): cut again before the moves.
            let lower = layered ? others : [], cutters = one ? [mover] : changes
            keepArrival({ [weak self] spring in self?.cut(lower, by: cutters, still: !one, spring); moves(spring) }, on: screen)
        }
        CATransaction.commit()
        remaining = max(remaining, time)
        screen.context.requestFrames()
        return act == .zoom || act == .unzoom ? (act: act, change: mover) : nil
    }

    /// One frame tick of the motion's time. The tick in which the time is spent takes the moves away, but not under a
    /// change that waits for its frame: the pass that shows that change ends the motion or adds to it
    /// (``panesPlaced(on:)``). The frame clock steps before that pass, and a change can wait for its panes' surfaces,
    /// so without this the first act's panes would show at rest for those ticks: a zoom's covered panes with no dim
    /// and each ring. The motion stays as long as a change can wait (`ScreenContentView.commitBound` ticks and the tick
    /// that shows it), then its time ends it: a change whose pass never comes keeps no motion.
    func step(_ dt: Double) {
        // A frame tick comes after the turn's commit: a split's spring is on screen now. A tick inside the turn would drop
        // the kept moves early, and a camera that starts later in that turn would leave the split on its own spring.
        arrival = nil
        guard remaining > 0 else { return }
        // A probe's count while `debug.motion` records: one sample for each frame tick with a move in flight (the
        // layout's springs give none in a move: no pane is on one), its value the animations on the layers.
        if MotionTrace.isEnabled { MotionTrace.sample("layout.commit", Double(moved.count)); traceFrames() }
        if armed != nil, remaining - dt <= PaneZoomDim.spent, overtime <= ScreenContentView.commitBound {
            overtime += 1
            return
        }
        remaining -= dt
        if remaining <= PaneZoomDim.spent { MotionTrace.note("layout.commit: the motion settled"); finish() }
    }

    /// No change that waits for its frame moves from here, and the motion ends now (``finish()``): the screen's size
    /// changed, the screen goes out of sight or away, or panes stopped animating. What the screen showed before the
    /// change is not where its panes show now, so a change that comes before that one's pass does not move either.
    func cancel() {
        if let act = armed?.act { MotionTrace.note("layout.commit: \(act) in one frame (cancelled before its frame)") }
        armed?.act = nil
        armed?.still = true
        taken = nil
        finish()
    }

    /// Ends the motion now: each pane, ring and divider shows at its place, the ground strips and an unzoom's last
    /// frame go, and the panes that a close took out hide. The motion's time is spent, or a change that shows in one
    /// frame shows.
    func finish() {
        remaining = 0
        overtime = 0
        let held = Array(holds.values)
        holds = [:]
        for hold in held { endHold(hold.holder, of: hold.host) }
        let rode = Array(riding.values)
        riding = [:]
        for rider in rode { rider.paneCommitMotionDidEnd() }
        // Between the begin of a close's pass and its panes' placement, what it took out shows.
        let departs = passBegan ? nil : self.departs
        if departs != nil { self.departs = nil }
        if !moved.isEmpty || !clipMasks.isEmpty || !grounds.isEmpty || !under.isEmpty || !cuts.isEmpty || lastFrame != nil || raised != nil || departs != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // The panes taken out hide first, in this transaction: a pane put back at its own `zPosition` while it still
            // shows is over the panes that took its room when it is stacked above them (the docked Home beside a zoomed
            // page). The tick's first layer change opens this transaction, so its commit goes to the render server
            // before the rest of the tick: a hide after it showed that pane over the others for a frame.
            departs?()
            for (layer, key) in moved { layer.removeAnimation(forKey: key) }
            moved = []
            unmaskClips()
            for ground in grounds.values { Self.strips(of: ground.layer).forEach { $0.removeFromSuperlayer() } }
            grounds = [:]
            for (host, z) in under { host.layer?.zPosition = z }
            under = []
            uncutAll()
            dropLastFrame()
            lower()
            CATransaction.commit()
        }
    }
}
