import Foundation

/// One seek at a time, to the newest target (Apple's QA1820 "chase" seek).
///
/// A scrubber's drag sends a burst of values. A seek for each made a streamed video read bytes
/// at every point the finger passed, and the frame it stopped on waited behind those reads: the
/// clock said 0:31 while the picture stayed where the drag began. Here a value that comes while
/// a seek runs only replaces the next target; the seek that ends starts the newest one.
@MainActor
public final class SeekChaser {
    /// Seeks to `seconds` (exactly, or to the nearest keyframe) and calls `done` when it ends.
    public typealias Seek = @MainActor (_ seconds: Double, _ exact: Bool, _ done: @escaping @MainActor () -> Void) -> Void

    private let seek: Seek
    private var pending: (seconds: Double, exact: Bool)?
    public private(set) var isSeeking = false

    public init(seek: @escaping Seek) {
        self.seek = seek
    }

    public func chase(to seconds: Double, exact: Bool) {
        pending = (seconds, exact)
        if !isSeeking { startNext() }
    }

    private func startNext() {
        guard let next = pending else {
            isSeeking = false
            return
        }
        pending = nil
        isSeeking = true
        seek(next.seconds, next.exact) { [weak self] in self?.startNext() }
    }
}
