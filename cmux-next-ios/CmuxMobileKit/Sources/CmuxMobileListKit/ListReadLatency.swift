/// The measured time a list's page read takes, for ``ListReadAhead``: an exponentially weighted
/// average of the reads seen, which moves toward a slow read at once and back down gradually, so one
/// fast read after slow ones does not shrink the lead.
public struct ListReadLatency: Sendable, Hashable {
    /// The estimate in seconds before any read is measured.
    public private(set) var seconds: Double
    /// Reads measured.
    public private(set) var samples = 0

    /// An estimate that starts at `initial` seconds (a disk read by default).
    public init(initial: Double = 0.05) {
        seconds = max(0, initial)
    }

    /// Adds a read that took `duration` seconds: a slower one is taken at once, a faster one moves
    /// the estimate a quarter of the way down.
    public mutating func record(_ duration: Double) {
        let duration = max(0, duration)
        seconds = duration >= seconds ? duration : seconds + (duration - seconds) / 4
        samples += 1
    }
}
