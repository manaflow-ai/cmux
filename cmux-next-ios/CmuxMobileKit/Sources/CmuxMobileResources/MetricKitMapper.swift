import CmuxTelemetryUplink
import Foundation

/// MetricKit's payload, as plain numbers, to telemetry records. Pure: no MetricKit, no I/O.
///
/// One snapshot becomes at most one `metrickit_daily` record (the aggregates, the exit counts by
/// reason, the CPU and disk-write exception counts) and one `app_exit` record per exit reason that
/// happened (`source: metrickit`). Crash and hang diagnostics never reach a snapshot (Sentry owns them).
public enum MetricKitMapper {
    /// A bucket's count goes into the histogram at its upper edge, so a quantile read from it is
    /// an upper estimate. Capped, so a corrupt count cannot spin the loop.
    static let bucketCountCap = 10_000

    public static func records(for snapshot: MetricKitSnapshot) -> [TelemetryRecord] {
        var records: [TelemetryRecord] = []
        let windowMs = Int(max(0, snapshot.timeEnd.timeIntervalSince(snapshot.timeBegin)) * 1000)
        let daily = dailyFields(snapshot)
        if !daily.isEmpty {
            records.append(TelemetryRecord(kind: .metricKitDaily, at: snapshot.timeEnd, windowMs: windowMs, fields: daily))
        }
        records += exitRecords(snapshot, windowMs: windowMs)
        return records
    }

    // MARK: - metrickit_daily

    static func dailyFields(_ snapshot: MetricKitSnapshot) -> [String: TelemetryRecord.Field] {
        var fields: [String: TelemetryRecord.Field] = [:]
        func number(_ key: String, _ value: Double?, places: Int = 2) {
            guard let value, value.isFinite, value >= 0 else { return }
            let scale = pow(10, Double(places))
            fields[key] = .number((value * scale).rounded() / scale)
        }
        number("cpu_time_s", snapshot.cpuTimeS)
        number("disk_writes_mb", snapshot.diskWritesMB)
        number("peak_memory_mb", snapshot.peakMemoryMB)
        number("avg_suspended_memory_mb", snapshot.avgSuspendedMemoryMB)
        number("hitch_ratio_ms_per_s", snapshot.hitchRatioMsPerS)
        number("cellular_up_mb", snapshot.cellularUpMB)
        number("cellular_down_mb", snapshot.cellularDownMB)
        number("wifi_up_mb", snapshot.wifiUpMB)
        number("wifi_down_mb", snapshot.wifiDownMB)
        number("foreground_s", snapshot.foregroundS, places: 0)
        number("background_s", snapshot.backgroundS, places: 0)
        if let histogram = histogram(snapshot.launchMs) { fields["launch_ms"] = .histogram(histogram) }
        if let histogram = histogram(snapshot.hangMs) { fields["hang_ms"] = .histogram(histogram) }
        // Exception counts are sent when there were some; a record without them means none.
        if let cpu = snapshot.cpuExceptions, cpu > 0 { fields["cpu_exceptions"] = .number(Double(cpu)) }
        if let disk = snapshot.diskWriteExceptions, disk > 0 { fields["disk_write_exceptions"] = .number(Double(disk)) }
        if snapshot.foregroundExits != nil || snapshot.backgroundExits != nil {
            // Every reason, zeros included: a zero is the denominator for "how many runs ended this way".
            var totals: [AppExitReason: Int] = [:]
            for reason in AppExitReason.allCases where Self.dailyExitReasons.contains(reason) { totals[reason] = 0 }
            for exits in [snapshot.foregroundExits, snapshot.backgroundExits] {
                for (kind, count) in exits ?? [:] where count > 0 { totals[kind.reason, default: 0] += count }
            }
            for (reason, count) in totals { fields[exitKey(reason)] = .number(Double(count)) }
        }
        return fields
    }

    /// The reasons `metrickit_daily` counts, one `exits_<reason>` key each (`clean` is `exits_normal`).
    static let dailyExitReasons: Set<AppExitReason> = [
        .clean, .watchdog, .memoryLimit, .jetsam, .badAccess, .abnormal, .illegalInstruction,
        .backgroundTimeout, .cpuLimit, .lockedFile,
    ]

    static func exitKey(_ reason: AppExitReason) -> String {
        "exits_" + (reason == .clean ? "normal" : reason.rawValue)
    }

    /// A MetricKit histogram as a ``LogHistogram``. Nil when there is nothing in it.
    static func histogram(_ buckets: [MetricKitHistogramBucket]?) -> LogHistogram? {
        var result = LogHistogram()
        for bucket in buckets ?? [] where bucket.count > 0 {
            let edge = bucket.endMs.isFinite && bucket.endMs >= bucket.startMs ? bucket.endMs : bucket.startMs
            for _ in 0..<min(bucket.count, bucketCountCap) { result.record(edge) }
        }
        return result.isEmpty ? nil : result
    }

    // MARK: - app_exit

    static func exitRecords(_ snapshot: MetricKitSnapshot, windowMs: Int) -> [TelemetryRecord] {
        var records: [TelemetryRecord] = []
        for (wasForeground, exits) in [(true, snapshot.foregroundExits), (false, snapshot.backgroundExits)] {
            // Sorted, so a payload always yields its records in one order.
            for kind in MetricKitExitKind.allCases {
                guard let count = exits?[kind], count > 0, kind.reason != .clean else { continue }
                records.append(TelemetryRecord(kind: .appExit, at: snapshot.timeEnd, windowMs: windowMs, fields: [
                    "reason": kind.reason.field,
                    "source": .code("metrickit"),
                    "was_foreground": .flag(wasForeground),
                    "count": .number(Double(count)),
                ]))
            }
        }
        return records
    }
}
