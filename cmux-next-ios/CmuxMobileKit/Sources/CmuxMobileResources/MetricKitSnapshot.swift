import Foundation

/// One bucket of a MetricKit histogram (`MXHistogramBucket`), in milliseconds.
public struct MetricKitHistogramBucket: Sendable, Equatable {
    public var startMs: Double
    public var endMs: Double
    public var count: Int

    public init(startMs: Double, endMs: Double, count: Int) {
        self.startMs = startMs
        self.endMs = endMs
        self.count = count
    }
}

/// What the app keeps of one MetricKit payload: plain numbers, in the catalog's units (seconds,
/// MiB, milliseconds), so ``MetricKitMapper`` runs without MetricKit. Nothing here can carry a
/// call stack, a crash or a hang diagnostic, or any text.
public struct MetricKitSnapshot: Sendable, Equatable {
    /// Which MetricKit callback the payload came from: aggregates and exit counts arrive as a
    /// metric payload, CPU and disk-write exception counts as a diagnostic payload.
    public enum Source: String, Sendable, Equatable {
        case metrics
        case diagnostics
    }

    public var source: Source
    /// The payload's time range; the pair identifies it when MetricKit redelivers.
    public var timeBegin: Date
    public var timeEnd: Date

    public var cpuTimeS: Double?
    public var diskWritesMB: Double?
    public var peakMemoryMB: Double?
    public var avgSuspendedMemoryMB: Double?
    public var launchMs: [MetricKitHistogramBucket]?
    public var hangMs: [MetricKitHistogramBucket]?
    public var hitchRatioMsPerS: Double?
    public var cellularUpMB: Double?
    public var cellularDownMB: Double?
    public var wifiUpMB: Double?
    public var wifiDownMB: Double?
    public var foregroundS: Double?
    public var backgroundS: Double?
    /// Exit counts by MetricKit counter; nil when the payload carries no exit metric.
    public var foregroundExits: [MetricKitExitKind: Int]?
    public var backgroundExits: [MetricKitExitKind: Int]?
    /// `MXCPUExceptionDiagnostic` and `MXDiskWriteExceptionDiagnostic` counts (diagnostic payloads).
    public var cpuExceptions: Int?
    public var diskWriteExceptions: Int?

    public init(
        source: Source,
        timeBegin: Date,
        timeEnd: Date,
        cpuTimeS: Double? = nil,
        diskWritesMB: Double? = nil,
        peakMemoryMB: Double? = nil,
        avgSuspendedMemoryMB: Double? = nil,
        launchMs: [MetricKitHistogramBucket]? = nil,
        hangMs: [MetricKitHistogramBucket]? = nil,
        hitchRatioMsPerS: Double? = nil,
        cellularUpMB: Double? = nil,
        cellularDownMB: Double? = nil,
        wifiUpMB: Double? = nil,
        wifiDownMB: Double? = nil,
        foregroundS: Double? = nil,
        backgroundS: Double? = nil,
        foregroundExits: [MetricKitExitKind: Int]? = nil,
        backgroundExits: [MetricKitExitKind: Int]? = nil,
        cpuExceptions: Int? = nil,
        diskWriteExceptions: Int? = nil
    ) {
        self.source = source
        self.timeBegin = timeBegin
        self.timeEnd = timeEnd
        self.cpuTimeS = cpuTimeS
        self.diskWritesMB = diskWritesMB
        self.peakMemoryMB = peakMemoryMB
        self.avgSuspendedMemoryMB = avgSuspendedMemoryMB
        self.launchMs = launchMs
        self.hangMs = hangMs
        self.hitchRatioMsPerS = hitchRatioMsPerS
        self.cellularUpMB = cellularUpMB
        self.cellularDownMB = cellularDownMB
        self.wifiUpMB = wifiUpMB
        self.wifiDownMB = wifiDownMB
        self.foregroundS = foregroundS
        self.backgroundS = backgroundS
        self.foregroundExits = foregroundExits
        self.backgroundExits = backgroundExits
        self.cpuExceptions = cpuExceptions
        self.diskWriteExceptions = diskWriteExceptions
    }

    /// The key a redelivered payload shares with its first delivery.
    var identity: String {
        "\(source.rawValue):\(Int(timeBegin.timeIntervalSince1970))-\(Int(timeEnd.timeIntervalSince1970))"
    }
}
