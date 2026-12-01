public import os

/// An open interval returned by ``Signposter/begin(_:_:)``; end it exactly once.
public nonisolated struct SignpostInterval {
    let state: OSSignpostIntervalState
    /// The MetricKit mirror's interval id, when the mirror was on at the begin (``SignpostMetricKitMirror``).
    var metricKitID: OSSignpostID?
    /// When it began (`CLOCK_UPTIME_RAW` nanoseconds), for ``PassTally``.
    var beganNanos: UInt64 = PassTally.now()
    /// The begin's uptime nanoseconds while ``SignpostTally`` was on, else 0 (not summed).
    var tallyStart: UInt64 = 0
    /// What the tally keys the interval by after its name (`owner=<owner>` for a main-thread task), or nil.
    var tallyDetail: String?

    /// Whether the MetricKit mirror recorded this interval's begin (its end is mirrored too).
    public var isMirrored: Bool { metricKitID != nil }

    /// Whether ``SignpostTally`` sums this interval (it was on at the begin).
    public var isTallied: Bool { tallyStart != 0 }
}
