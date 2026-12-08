import AppKit
import CmuxNextWakeups

/// Pointer-stop settle state for ``HoverCardCoordinator`` (#38872): opens a pending default-delay
/// card once the pointer stops (`HoverCardTiming.settleQuiet`) or slows below `settleSpeed`.
@MainActor
struct HoverCardSettleState {
    let timer: DemandTimer
    let elapsed: () -> Duration
    var lastMove: (point: CGPoint, at: Duration)?

    init(clock: any Clock<Duration>) {
        timer = DemandTimer(owner: "HoverCards.settle", clock: clock)
        elapsed = Self.stopwatch(clock)
    }

    private static func stopwatch<C: Clock<Duration>>(_ clock: C) -> () -> Duration {
        let start = clock.now
        return { start.duration(to: clock.now) }
    }
}

extension HoverCardCoordinator {
    /// A pending card at the default delay opens once the pointer stops on its target
    /// (`HoverCardTiming.settleQuiet` and friends): this move slow enough after the last one opens it
    /// now, else it opens if no move follows within the quiet window. Content moving under a still
    /// pointer sends no move, so it still waits the whole delay.
    func settle(at point: CGPoint) {
        // The same point again is the same move reported twice (crossing between strips, one event is
        // the exit of one and the entry of the next, review F1 of #38872): not a sample, or it reads
        // as a pointer at rest and opens the card it is passing over.
        if let lastMove = settleState.lastMove, lastMove.point == point { return }
        let at = settleState.elapsed()
        let last = settleState.lastMove
        settleState.lastMove = (point, at)
        guard case .pending(let target, let token) = machine.phase, target.delay == HoverCardTiming.showDelay,
              target.settles ?? delaySettles() else {
            settleState.timer.cancel()
            return
        }
        if let last, at > last.at, at - last.at <= HoverCardTiming.settleSample {
            let distance = Double(hypot(point.x - last.point.x, point.y - last.point.y))
            if distance / (at - last.at).hoverCardSeconds <= HoverCardTiming.settleSpeed {
                settled(token)
                return
            }
        }
        settleState.timer.schedule(after: HoverCardTiming.settleQuiet) { @MainActor [weak self] in
            self?.settled(token)
        }
    }

    /// The pointer stopped on the target `token`'s card waits for: it shows now, as at its deadline.
    func settled(_ token: Int) {
        settleState.timer.cancel()
        guard case .pending(_, let armed) = machine.phase, armed == token else { return }
        timer.cancel()
        send(.deadline(token: token))
    }

    /// `point` is between the shown target's own frame and its card, beside the card (a sidebar
    /// row's card stands at the sidebar's edge, past the row's end): only a pointer heading
    /// into the card keeps it there.
    func besideTarget(_ point: CGPoint, card: CGRect) -> Bool {
        guard let id = machine.shownTarget?.id,
              let target = owners[id]?.source?.hoverCardTargetFrame(for: id),
              point.y >= card.minY, point.y < card.maxY, !target.contains(point) else { return false }
        return card.minX >= target.maxX ? point.x >= target.maxX && point.x < card.minX
            : point.x < target.minX && point.x >= card.maxX
    }
}
