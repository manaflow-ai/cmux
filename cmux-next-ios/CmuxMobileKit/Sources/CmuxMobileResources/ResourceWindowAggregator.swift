import CmuxTelemetryUplink
import Foundation

/// Folds foreground samples into `resource_window` records: one per five minutes of foreground
/// time, and one when the app goes to the background. Pure; time comes from the samples.
///
/// A short foreground (under ten seconds, no memory warning) does not emit on its way out: the
/// window stays open and the next foreground adds to it, so quickly switching apps does not make
/// a record per switch. `foreground_ms` is the foreground time the window actually holds.
public struct ResourceWindowAggregator: Sendable {
    /// Foreground time per record.
    public static let windowSeconds: Double = 300
    /// The least foreground time a background entry flushes on its own.
    public static let minimumFlushSeconds: Double = 10

    private struct Window {
        var footprints: [Double] = []
        var availMin: Double?
        var thermalWorst: ThermalLevel = .nominal
        var lowPower = false
        var diskFree: Double?
        var foregroundS: Double = 0
        var cpuS: Double = 0
        var cpuWallS: Double = 0
    }

    private var window = Window()
    /// The previous sample of the current foreground stretch; nil while in the background.
    private var previous: ResourceSample?
    private var warningsBaseline: Int?

    public init() {}

    public var isForeground: Bool { previous != nil }

    /// The app became visible.
    public mutating func enterForeground(_ sample: ResourceSample) {
        guard !isForeground else { return }
        add(sample)
    }

    /// A foreground tick. Returns the window's record when five minutes of foreground time are in.
    public mutating func tick(_ sample: ResourceSample, now: Date) -> TelemetryRecord? {
        guard isForeground else { return nil }
        add(sample)
        guard window.foregroundS >= Self.windowSeconds else { return nil }
        return flush(sample, now: now)
    }

    /// The app left the screen. Returns the window's record unless it is too short to be worth one.
    public mutating func enterBackground(_ sample: ResourceSample, now: Date) -> TelemetryRecord? {
        guard isForeground else { return nil }
        add(sample)
        previous = nil
        let warnings = max(0, sample.memoryWarnings - (warningsBaseline ?? sample.memoryWarnings))
        guard window.foregroundS >= Self.minimumFlushSeconds || warnings > 0 else { return nil }
        return flush(sample, now: now)
    }

    private mutating func add(_ sample: ResourceSample) {
        if warningsBaseline == nil { warningsBaseline = sample.memoryWarnings }
        window.footprints.append(sample.footprintMB)
        if let avail = sample.availMB { window.availMin = min(window.availMin ?? avail, avail) }
        window.thermalWorst = max(window.thermalWorst, sample.thermal)
        window.lowPower = window.lowPower || sample.lowPower
        if let disk = sample.diskFreeMB { window.diskFree = disk }
        if let previous {
            let elapsed = max(0, sample.uptimeS - previous.uptimeS)
            window.foregroundS += elapsed
            if let now = sample.cpuTimeS, let before = previous.cpuTimeS {
                window.cpuS += max(0, now - before)
                window.cpuWallS += elapsed
            }
        }
        previous = sample
    }

    private mutating func flush(_ sample: ResourceSample, now: Date) -> TelemetryRecord {
        let record = makeRecord(sample, now: now)
        window = Window()
        warningsBaseline = sample.memoryWarnings
        return record
    }

    private func makeRecord(_ sample: ResourceSample, now: Date) -> TelemetryRecord {
        func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }
        let footprints = window.footprints.sorted()
        let median = footprints[max(0, Int((Double(footprints.count) * 0.5).rounded(.up)) - 1)]
        var fields: [String: TelemetryRecord.Field] = [
            "foreground_ms": .number((window.foregroundS * 1000).rounded()),
            "footprint_mb_max": .number(round1(footprints[footprints.count - 1])),
            "footprint_mb_p50": .number(round1(median)),
            "mem_warnings": .number(Double(max(0, sample.memoryWarnings - (warningsBaseline ?? sample.memoryWarnings)))),
            "thermal_worst": .code(window.thermalWorst.code),
            "low_power": .flag(window.lowPower),
        ]
        if let avail = window.availMin { fields["avail_mb_min"] = .number(round1(avail)) }
        if let disk = window.diskFree { fields["disk_free_mb"] = .number(disk.rounded()) }
        if window.cpuWallS > 0 { fields["cpu_pct_avg"] = .number(round1(min(1000, window.cpuS / window.cpuWallS * 100))) }
        return TelemetryRecord(
            kind: .resourceWindow, at: now, windowMs: Int((window.foregroundS * 1000).rounded()), fields: fields
        )
    }
}
