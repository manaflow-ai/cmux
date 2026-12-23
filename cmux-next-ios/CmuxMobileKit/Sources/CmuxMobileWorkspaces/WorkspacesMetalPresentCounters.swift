// DEBUG and Demo builds only: what the Metal Workspaces list showed in a bench phase, from the engine's present log
// (`ListPresentLog`, the Mac lane's sync at 9e00282156a2).
#if DEBUG && os(iOS)
@preconcurrency import CmuxMetalListCore
import Foundation

/// A phase's present counters, beside the display-tick numbers both lists are timed by. The bench times the old list
/// and the Metal list alike, from the main thread's display ticks: UIKit tells no app when its commit reached the
/// screen. The Mac lane found a list drawn on a render thread can show no new frame while the ticks stay on time, so
/// these say whether the Metal frames the ticks counted reached the screen: `present.unshown` frames made and never
/// presented, and the intervals between presents. On a simulator a present is the command buffer's completion (its
/// drawables report no present time; `present.reported` 0), so an interval also holds the host's GPU queue: read the
/// intervals over a phase in constant motion (the fling), where every refresh makes a frame.
enum WorkspacesMetalPresentCounters {
    static func counters(_ taken: ListPresentLog.Taken, framesMade: Int) -> [String: Double] {
        let times = taken.presents.map(\.time).sorted()
        let intervals = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }
        let shown = Set(taken.presents.map(\.serial)).count
        return [
            "present.frames": Double(shown),
            "present.reported": Double(taken.presents.filter(\.reported).count),
            "present.unshown": Double(max(0, framesMade - shown)),
            "present.p95": rounded(percentile(intervals, 0.95)),
            "present.max": rounded(intervals.max() ?? 0),
            "present.gpuP95": rounded(percentile(taken.gpuMs, 0.95)),
        ]
    }

    /// Nearest rank, as the bench's own frame percentiles (`ListBenchFrameStats`); 0 for none.
    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[min(sorted.count - 1, max(0, rank - 1))]
    }

    private static func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }
}
#endif
