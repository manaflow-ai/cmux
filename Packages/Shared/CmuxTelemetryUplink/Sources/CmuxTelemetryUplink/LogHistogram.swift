import Foundation

/// A mergeable latency histogram: counts per fixed bucket, so windows and devices add up and a
/// percentile can be read from the sum. Values are milliseconds (or any one unit a surface
/// documents). Bounds never change within a ``version``; a new set of bounds is a new version.
public struct LogHistogram: Sendable, Equatable, Codable {
    /// Version 1 bucket upper bounds, in ms. A value goes in the first bucket whose bound it does
    /// not exceed; anything above the last bound goes in the overflow bucket (index `bounds.count`).
    public static let boundsV1: [Double] = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 30_000]

    public let version: Int
    /// `boundsV1.count + 1` counts: one per bound, then the overflow.
    public private(set) var counts: [UInt32]
    /// The largest value seen, so the overflow bucket still says how bad it got.
    public private(set) var max: Double

    public init() {
        version = 1
        counts = Array(repeating: 0, count: Self.boundsV1.count + 1)
        max = 0
    }

    /// The number of values recorded.
    public var count: Int { counts.reduce(0) { $0 + Int($1) } }

    public var isEmpty: Bool { count == 0 }

    /// Records one value. Negative and non-finite values are ignored.
    public mutating func record(_ value: Double) {
        guard value.isFinite, value >= 0 else { return }
        let index = Self.boundsV1.firstIndex { value <= $0 } ?? Self.boundsV1.count
        counts[index] &+= 1
        max = Swift.max(max, value)
    }

    /// Adds another histogram of the same version into this one.
    public mutating func merge(_ other: LogHistogram) {
        guard other.version == version, other.counts.count == counts.count else { return }
        for index in counts.indices { counts[index] &+= other.counts[index] }
        max = Swift.max(max, other.max)
    }

    /// An upper estimate of the `fraction` quantile (0...1): the bound of the bucket it falls in;
    /// the largest value seen when it falls in the overflow bucket. Nil when empty.
    public func quantile(_ fraction: Double) -> Double? {
        let total = count
        guard total > 0 else { return nil }
        let rank = Swift.max(1, Int((Swift.min(Swift.max(fraction, 0), 1) * Double(total)).rounded(.up)))
        var seen = 0
        for index in counts.indices {
            seen += Int(counts[index])
            if seen >= rank { return index < Self.boundsV1.count ? Self.boundsV1[index] : max }
        }
        return max
    }
}
