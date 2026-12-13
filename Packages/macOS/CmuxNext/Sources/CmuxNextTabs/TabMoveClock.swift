import AppKit
import CmuxNextCompat
import CmuxNextDesign
import QuartzCore

/// Starts a strip's moves at the commit that first shows them, not at the sync that made them.
///
/// A strip move's animations begin at the media time of their sync (`TabStripMove.begin`: explicit, so `MotionPath`
/// sums the moves in flight exactly). The sync runs where the model changes, early in its main-thread turn; Core
/// Animation commits at the turn's end, after everything else the change does (a new tab's terminal, its pane's
/// layout). On a busy Mac that is 20 to 40 ms, so the first frame a close or an open showed was 21 to 34 % into its
/// curve: the tab jumped, then moved (frame traces of the base Release app, 2026-12-07; Aziz: "the most ideal
/// scenario is the top tab animation starts immediately"). Chrome's tab strip steps an animation from the frame that
/// first draws it.
///
/// Each strip owns its clock (`TabStripView.moveClock`). The clock's one-shot run-loop observer runs after AppKit's
/// layout and display of the turn and right before Core Animation's commit. For a strip that was still when the turn
/// began, it moves the begin of every move the turn made to then,
/// all by the same time, so they keep the times they had to each other and the first frame is the curve's first step.
/// The parts that follow a tab's width (`TabCell.retimeInner`) and the occlusion masks are laid out again on the new
/// path. A turn that gives a new target to moves already on screen is left as it is: those start from what the tabs
/// showed at the sync, and a later begin for the new ones alone would part neighbours.
@MainActor
final class TabMoveClock {
    /// The moves its strip began in one turn of the main run loop.
    private struct Turn {
        /// No move was in flight when the turn's first began.
        let fresh: Bool
        /// The canary's z in this turn (`isCommitted`).
        let marker: CGFloat
        var generations: Set<Int> = []
    }

    /// A begin less than this late stays: moving it costs the turn as much.
    static let least: CFTimeInterval = 0.004
    private static let canaryName = "tab.move.clock"
    /// `CMUX_NEXT_TAB_MOVE_CLOCK=0` leaves every move at its sync's time, as before: one build measures both.
    private static let isOn = ProcessInfo.processInfo.environment["CMUX_NEXT_TAB_MOVE_CLOCK"] != "0"
    /// This turn's moves until the commit that shows them, and whether the observer of that commit is set.
    private var turn: Turn?, armed = false
    /// The strip's last new tab's open, and whether new tabs come in a run (held Cmd-T): `TabOpenBurst`.
    var openBurst = TabOpenBurst()

    /// `move` is in flight in `strip`, this clock's, from now (`TabStripView.applyFrames`, inside its transaction).
    func began(_ move: TabStripMove, in strip: TabStripView) {
        defer { strip.movesInFlight.insert(move.generation) }
        // In no window nothing commits (a test places the clock itself: `restart`).
        guard Self.isOn, strip.window != nil else { return }
        if let shown = turn, Self.isCommitted(shown, in: strip) { turn = nil }
        if turn == nil {
            let marker = CGFloat(move.generation)
            Self.canary(of: strip)?.zPosition = marker
            turn = Turn(fresh: strip.movesInFlight.isEmpty, marker: marker)
        }
        turn?.generations.insert(move.generation)
        arm(for: strip)
    }

    /// Gives the moves of this turn their begin now, if `strip` was still before them.
    func commit(in strip: TabStripView, at time: CFTimeInterval = CACurrentMediaTime()) {
        guard let pending = turn else { return }
        turn = nil
        guard pending.fresh, !Self.isCommitted(pending, in: strip) else {
            MotionTrace.note("tabs.clock kept fresh=\(pending.fresh) moves=\(pending.generations.sorted())")
            return
        }
        Self.restart(pending.generations, of: strip, at: time)
    }

    /// Moves the begin of every animation of the moves `generations` in `strip` later by one time, so that the last of
    /// them begins at `time`, and lays out again what follows their paths. Nothing when that is under `least`.
    static func restart(_ generations: Set<Int>, of strip: TabStripView, at time: CFTimeInterval) {
        guard let root = strip.layer else { return }
        var moves: [(layer: CALayer, key: String, animation: CAAnimation, begin: CFTimeInterval)] = []
        func collect(_ layer: CALayer) {
            for key in layer.animationKeys() ?? [] where key.hasPrefix(TabStripMove.keyPrefix) {
                let number = key.dropFirst(TabStripMove.keyPrefix.count).prefix { $0 != "." }
                guard let generation = Int(number), generations.contains(generation), let animation = layer.animation(forKey: key) else { continue }
                moves.append((layer, key, animation, layer.convertTime(animation.beginTime, to: nil)))
            }
            if let mask = layer.mask { collect(mask) }
            for sublayer in layer.sublayers ?? [] { collect(sublayer) }
        }
        collect(root)
        guard let last = moves.map({ $0.begin }).max() else { return }
        let late = time - last
        guard late >= least else {
            MotionTrace.note("tabs.clock kept late_ms=\(Int((late * 1000).rounded())) moves=\(generations.sorted())")
            return
        }
        MotionTrace.note("tabs.clock late_ms=\(Int((late * 1000).rounded())) animations=\(moves.count) moves=\(generations.sorted())")
        // The moves end later now: one more move carries their end (`TabStripView.moveEnded`); theirs come back at
        // once, with nothing due yet.
        strip.moveGeneration += 1
        let generation = strip.moveGeneration
        strip.movesInFlight.insert(generation)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setMainCompletion { [weak strip] in strip?.moveEnded(generation) }
        for move in moves {
            guard let copy = move.animation.copy() as? CAAnimation else { continue }
            copy.beginTime = move.layer.convertTime(move.begin + late, from: nil)
            move.layer.add(copy, forKey: move.key)
        }
        for id in strip.dying { strip.goesAt[id] = strip.goesAt[id].map { $0 + late } }
        // What follows a tab's width path and the pills' paths is sampled from them: once more, from the new ones.
        for cell in strip.cells.values where cell.innerPath != nil { cell.layoutLayers() }
        strip.updateOcclusion()
        CATransaction.commit()
    }

    /// Whether a commit has shown `turn`'s moves already (a flush in the middle of the turn, or an observer that came a
    /// turn late: one added during a before-waiting pass). A presentation layer is its layer as of the transaction's
    /// start, so the canary shows this turn's z only after a commit.
    private static func isCommitted(_ turn: Turn, in strip: TabStripView) -> Bool {
        canary(of: strip)?.presentation()?.zPosition == turn.marker
    }

    /// A layer of `strip` that draws nothing: its z is the turn's marker.
    private static func canary(of strip: TabStripView) -> CALayer? {
        guard let host = strip.tabsClip.layer else { return nil }
        if let canary = host.sublayers?.first(where: { $0.name == canaryName }) { return canary }
        let canary = CALayer()
        canary.name = canaryName
        canary.actions = ["zPosition": NSNull()]
        canary.isHidden = true
        host.addSublayer(canary)
        return canary
    }

    private func arm(for strip: TabStripView) {
        guard !armed else { return }
        armed = true
        // After AppKit's layout and display of the turn (order 1,999,000), before Core Animation's commit (2,000,000).
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities, false, 1_999_999) { [weak self, weak strip] _, _ in
            MainActor.assumeIsolated { // main-proof: the observer is added to the main run loop only (below)
                self?.armed = false
                if let strip { self?.commit(in: strip) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode.commonModes)
    }
}
