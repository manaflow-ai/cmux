/// How far ahead of the reader a list asks for its next page (cmux-next-ios/docs/infinite-lists.md,
/// rule 2): the lead, in points, from the scroll speed and the measured time a page read takes.
///
/// A read issued `lead` points before the end of what is loaded lands before the reader gets there
/// when `lead >= speed × readTime`. The lead covers at least ``minimumLeadTime`` of scrolling (1 s:
/// at 2,400 pt/s the read goes out at least 2,400 pt ahead) and ``latencyMultiple`` times the measured
/// read time when reads are slower than that, and never less than ``minimumLeadPoints`` (a list at
/// rest still reads a screen or two ahead). A pure function of its inputs.
public struct ListReadAhead: Sendable, Hashable {
    /// The least scrolling time, in seconds, a read is issued ahead of the reader.
    public var minimumLeadTime: Double
    /// How many measured read times a read is issued ahead (a read slower than its average still lands).
    public var latencyMultiple: Double
    /// The least lead in points, whatever the speed.
    public var minimumLeadPoints: Double

    /// The shared defaults: at least 1 s of scrolling, twice the measured read time, and 1,600 pt
    /// (two screens of a phone in portrait).
    public init(minimumLeadTime: Double = 1, latencyMultiple: Double = 2, minimumLeadPoints: Double = 1_600) {
        self.minimumLeadTime = max(0, minimumLeadTime)
        self.latencyMultiple = max(1, latencyMultiple)
        self.minimumLeadPoints = max(0, minimumLeadPoints)
    }

    /// The lead in points for a reader scrolling at `speed` points per second (either sign) toward
    /// the end of what is loaded, when a page read takes `readLatency` seconds.
    public func leadPoints(speed: Double, readLatency: Double) -> Double {
        let seconds = max(minimumLeadTime, max(0, readLatency) * latencyMultiple)
        return max(minimumLeadPoints, abs(speed) * seconds)
    }

    /// Whether to issue the next read now: the reader is `distance` points from the end of what is
    /// loaded and scrolling toward it at `speed` points per second.
    public func shouldRead(distance: Double, speed: Double, readLatency: Double) -> Bool {
        distance <= leadPoints(speed: speed, readLatency: readLatency)
    }
}
