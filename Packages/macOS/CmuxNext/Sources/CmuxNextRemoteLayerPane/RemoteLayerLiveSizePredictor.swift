import CmuxRemoteLayerWire
import Foundation

/// Predictive sizes in a live resize of the window (a measuring switch, `debug.remote_layer resize {live_predict: true}`
/// in DEV builds; off by default). AppKit takes about two resize steps a display refresh, and the screen shows only the
/// last one before each vsync: the helper's picture of the first step is never seen, and its picture of the second has
/// only what is left of the frame to arrive. A helper that draws the first step's size and then the second's often
/// shows the first one's at the vsync, a step behind the pane.
///
/// So at a step that is not the last before the vsync (another one is due before cmux's frame must commit), the helper
/// gets the size the pane will have at the last step before the vsync, extrapolated from the drag's recent steps, and
/// draws it while the drag is still between steps. When that step comes at the predicted size (a hit), the picture is
/// already there; when it comes at another size (a miss), the pane's own size goes at once, as without prediction,
/// fenced when ``fencesCorrections`` is on. A step that is the last before the vsync always sends the pane's own size:
/// nothing is ever held back, so the picture never trails the pane by more than it does without prediction.
///
/// ``lead`` (a comparison) extrapolates every growing side further by that time, so the helper's view is at least the
/// pane's size at the vsync even when it is a frame late: the pane's edges clip it instead of showing the canvas
/// beyond it.
@MainActor
final class RemoteLayerLiveSizePredictor {
    typealias Geometry = RemoteLayerMessage.Geometry

    /// What one resize step sends: a geometry, and whether it corrects a prediction the step missed.
    struct Plan: Equatable {
        var geometry: Geometry
        var correction: Bool
        /// Steps predicted ahead (0: the pane's own size).
        var ahead: Int
    }

    var predicts = false
    /// A correction (a step that missed the prediction for its vsync) goes with a fence, though the window is in a live
    /// resize.
    var fencesCorrections = false
    /// How long cmux takes from a resize step to its commit reaching the window server: a step due later than the
    /// deadline less this is not in that vsync's frame (nanoseconds).
    var commitMargin: UInt64 = 2_000_000
    /// Extrapolates growing sides this much further (nanoseconds); 0: to the vsync's last step only.
    var lead: UInt64 = 0
    /// At most this many steps ahead.
    var maxAhead = 2

    private struct Step {
        var time: UInt64
        var width: Double
        var height: Double
    }

    private struct Pending {
        var width: Double
        var height: Double
        var deadline: UInt64
    }

    private var steps: [Step] = []
    private var pending: Pending?

    /// Steps that sent a predicted size, steps that came at the predicted size, steps that missed it, and predictions
    /// whose vsync passed with no step at their size (`remoteLayer.state`).
    private(set) var predictions = 0
    private(set) var hits = 0
    private(set) var corrections = 0
    private(set) var expired = 0

    /// The step's geometry to send (`actual` is the pane's), or nil when the helper already has it (`sent`). `deadline`:
    /// when cmux's frame must commit to make the next vsync (``RemoteLayerPaneFences/vsyncDeadline(now:last:period:)``);
    /// `period`: the screen's refresh (nanoseconds).
    func plan(_ actual: Geometry, sent: Geometry?, now: UInt64, deadline: UInt64, period: UInt64) -> Plan? {
        if let last = steps.last, now < last.time || now - last.time > 50_000_000 { steps.removeAll() }
        steps.append(Step(time: now, width: actual.width, height: actual.height))
        if steps.count > 5 { steps.removeFirst(steps.count - 5) }
        var missed = false
        if let pending {
            if !Self.sameVsync(pending.deadline, deadline, period: period) {
                // That vsync passed with no step at the predicted size: the picture was ahead of the pane in its frame.
                expired += 1
                self.pending = nil
            } else if Self.same(pending.width, actual.width), Self.same(pending.height, actual.height) {
                hits += 1
                self.pending = nil
            } else {
                missed = true
            }
        }
        var target = (width: actual.width, height: actual.height)
        let ahead = stepsAhead(now: now, deadline: deadline)
        if let motion = motion() {
            let scale = max(actual.scale, 1)
            func extrapolate(_ value: Double, _ velocity: Double) -> Double {
                var time = Double(ahead) * motion.interval
                if velocity > 0 { time += Double(lead) }
                return ((value + velocity * time) * scale).rounded() / scale
            }
            if ahead > 0 || lead > 0 {
                target = (extrapolate(actual.width, motion.width), extrapolate(actual.height, motion.height))
            }
        }
        target = (max(target.width, 1), max(target.height, 1))
        let predicted = !Self.same(target.width, actual.width) || !Self.same(target.height, actual.height)
        var correction = false
        if predicted, ahead > 0 {
            pending = Pending(width: target.width, height: target.height, deadline: deadline)
        } else if missed {
            correction = true
            pending = nil
        }
        var geometry = actual.unfenced
        geometry.width = target.width
        geometry.height = target.height
        // The pane's top left stays where it is: only the size is predicted.
        geometry.screenY = actual.screenY + actual.height - target.height
        if let sent, sent.unfenced == geometry { return nil }
        if predicted { predictions += 1 }
        if correction, !predicted || ahead == 0 { corrections += 1 }
        return Plan(geometry: geometry, correction: correction, ahead: predicted ? ahead : 0)
    }

    /// The live resize ended: the drag's history goes.
    func ended() {
        steps.removeAll()
        pending = nil
    }

    /// How many more resize steps come before cmux's frame for the next vsync commits, by the drag's step interval.
    private func stepsAhead(now: UInt64, deadline: UInt64) -> Int {
        guard let motion = motion(), motion.interval > 0, deadline > now + commitMargin else { return 0 }
        let left = Double(deadline - now - commitMargin)
        return min(maxAhead, Int((left / motion.interval).rounded(.down)))
    }

    /// The drag's recent step interval and velocity (points a nanosecond), from at least three steps a steady drag
    /// apart (each 2 to 25 ms after the one before); nil otherwise.
    private func motion() -> (interval: Double, width: Double, height: Double)? {
        guard steps.count >= 3, let first = steps.first, let last = steps.last, last.time > first.time else { return nil }
        for (a, b) in zip(steps, steps.dropFirst()) {
            let gap = b.time &- a.time
            guard gap >= 2_000_000, gap <= 25_000_000 else { return nil }
        }
        let span = Double(last.time - first.time)
        return (span / Double(steps.count - 1), (last.width - first.width) / span, (last.height - first.height) / span)
    }

    private static func same(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.01 }

    /// Two deadlines are the same vsync's (each read from the screen's last update, they can differ by rounding).
    private static func sameVsync(_ a: UInt64, _ b: UInt64, period: UInt64) -> Bool {
        (a > b ? a - b : b - a) < max(period / 3, 1_000_000)
    }

    var report: [String: Any] {
        ["live_predict": predicts, "predict_fences_corrections": fencesCorrections, "predict_lead_ms": Double(lead) / 1e6,
         "predictions": predictions, "prediction_hits": hits, "prediction_corrections": corrections,
         "predictions_expired": expired]
    }
}

/// A record of a pane's resize steps and its helper's pictures (a measuring aid, `debug.remote_layer {op:
/// "resize_log"}` in DEV builds): each step's time, the vsync deadline, the window's and the pane's sizes and what went
/// to the helper; each `resized` with the time the helper committed it. Off unless turned on; at most ``limit`` entries.
@MainActor
final class RemoteLayerResizeLog {
    static let limit = 8000
    var records = false {
        didSet { if !records { entries.removeAll() } }
    }
    private(set) var entries: [[String: Any]] = []

    func add(_ entry: @autoclosure () -> [String: Any]) {
        guard records, entries.count < Self.limit else { return }
        entries.append(entry())
    }

    /// The entries so far, and a fresh start.
    func take() -> [[String: Any]] {
        defer { entries.removeAll() }
        return entries
    }
}
