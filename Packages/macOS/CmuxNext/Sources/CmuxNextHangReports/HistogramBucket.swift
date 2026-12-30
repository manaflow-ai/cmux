/// One histogram bucket in milliseconds: `count` values were at least `lowMs` and below `highMs`.
public nonisolated struct HistogramBucket: Codable, Sendable, Equatable {
    /// The most buckets one histogram carries.
    public static let maxBuckets = 32
    /// The longest duration a bucket edge may name (one day).
    public static let maxMs = 86_400_000

    /// The bucket's lower edge, in milliseconds.
    public var lowMs: Int
    /// The bucket's upper edge, in milliseconds.
    public var highMs: Int
    /// How many values fell in it.
    public var count: Int

    /// Makes the value from its parts.
    public init(lowMs: Int, highMs: Int, count: Int) {
        self.lowMs = min(max(0, lowMs), Self.maxMs)
        self.highMs = min(max(self.lowMs, highMs), Self.maxMs)
        self.count = max(0, count)
    }

    /// `buckets` merged by edges (MetricKit can repeat an edge pair), nonzero only, sorted, capped.
    public static func normalized(_ buckets: [HistogramBucket]) -> [HistogramBucket] {
        guard !buckets.isEmpty else { return [] }
        if buckets.count == 1 {
            let b = buckets[0]
            return b.count > 0 ? [HistogramBucket(lowMs: b.lowMs, highMs: b.highMs, count: b.count)] : []
        }
        var nonzero: [HistogramBucket] = []
        nonzero.reserveCapacity(buckets.count)
        for bucket in buckets where bucket.count > 0 {
            nonzero.append(bucket)
        }
        guard !nonzero.isEmpty else { return [] }
        nonzero.sort { ($0.lowMs, $0.highMs) < ($1.lowMs, $1.highMs) }
        var writeIndex = 0
        for readIndex in 1..<nonzero.count {
            let current = nonzero[readIndex]
            if nonzero[writeIndex].lowMs == current.lowMs && nonzero[writeIndex].highMs == current.highMs {
                nonzero[writeIndex].count += current.count
            } else {
                writeIndex &+= 1
                if writeIndex >= maxBuckets {
                    nonzero.removeSubrange(maxBuckets...)
                    return nonzero.map { HistogramBucket(lowMs: $0.lowMs, highMs: $0.highMs, count: $0.count) }
                }
                nonzero[writeIndex] = current
            }
        }
        let finalCount = min(writeIndex &+ 1, maxBuckets)
        if nonzero.count > finalCount { nonzero.removeSubrange(finalCount...) }
        for i in 0..<nonzero.count {
            let b = nonzero[i]
            nonzero[i] = HistogramBucket(lowMs: b.lowMs, highMs: b.highMs, count: b.count)
        }
        return nonzero
    }
}
