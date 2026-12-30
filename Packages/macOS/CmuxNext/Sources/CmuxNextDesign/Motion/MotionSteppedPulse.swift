public import Foundation

/// The stepped pulse's frames (`appearance.statusIndicator.pulse` `stepped`), for a discrete
/// opacity keyframe animation: `values` and one more `keyTimes` entry, each value held from its
/// key time to the next.
public nonisolated struct MotionSteppedPulse: Hashable, Sendable {
    /// Seconds per cycle, as the studio-app look's reference pulse (`status-pulse 2s`). A loop shows
    /// state, so speed does not scale it (``MotionLoop``).
    public static let period: TimeInterval = 2

    /// The reference's frames: full to 40 %, down to half in 6 steps by 50 %, half to 90 %, and up in
    /// 6 steps by 100 % (its keyframes 0-40 % 1, 50-90 % 0.5, each leg `steps(6)`).
    public static let reference = MotionSteppedPulse(steps: 6, low: 0.5, fall: 0.4, rise: 0.9, leg: 0.1)

    public let values: [Double]
    public let keyTimes: [Double]

    /// Holds 1 until `fall`, steps to `low` in `steps` even jumps over `leg`, holds `low` until
    /// `rise`, and steps back to 1 over `leg` (fractions of a cycle). A leg's first jump lands one
    /// step in, as CSS `steps(n)` (jump-end) does.
    public init(steps: Int, low: Double, fall: Double, rise: Double, leg: Double) {
        let steps = max(steps, 1)
        let step = leg / Double(steps)
        let drop = (1 - low) / Double(steps)
        var values = [1.0]
        var keyTimes = [0.0]
        for k in 1...steps {
            keyTimes.append(fall + step * Double(k))
            values.append(1 - drop * Double(k))
        }
        for k in 1..<steps {
            keyTimes.append(rise + step * Double(k))
            values.append(low + drop * Double(k))
        }
        keyTimes.append(1)
        self.values = values
        self.keyTimes = keyTimes
    }
}
