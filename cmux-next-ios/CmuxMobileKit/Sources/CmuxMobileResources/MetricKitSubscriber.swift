#if os(iOS)
import Foundation
import MetricKit

/// The thin glue between MetricKit and ``MetricKitIngest``: reads each payload into a plain
/// ``MetricKitSnapshot`` on the delivery thread and hands that on. It reads aggregates, exit
/// counts and the CPU and disk-write exception counts, and nothing else: no crash diagnostic, no
/// hang diagnostic, no call stack tree, no JSON. MetricKit delivers on a real device only (about
/// once a day); the simulator never calls it.
public final class MetricKitSubscriber: NSObject, MXMetricManagerSubscriber, Sendable {
    private let ingest: MetricKitIngest

    public init(ingest: MetricKitIngest) {
        self.ingest = ingest
        super.init()
    }

    /// Subscribes to the system's metric manager.
    public func start() {
        MXMetricManager.shared.add(self)
    }

    public func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            let snapshot = Self.snapshot(of: payload)
            let ingest = ingest
            Task { await ingest.ingest(snapshot) }
        }
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let cpu = payload.cpuExceptionDiagnostics?.count ?? 0
            let disk = payload.diskWriteExceptionDiagnostics?.count ?? 0
            // Crash and hang diagnostics are Sentry's; a payload with neither exception kind has nothing for us.
            guard cpu > 0 || disk > 0 else { continue }
            let snapshot = MetricKitSnapshot(
                source: .diagnostics, timeBegin: payload.timeStampBegin, timeEnd: payload.timeStampEnd,
                cpuExceptions: cpu, diskWriteExceptions: disk
            )
            let ingest = ingest
            Task { await ingest.ingest(snapshot) }
        }
    }

    static func snapshot(of payload: MXMetricPayload) -> MetricKitSnapshot {
        func seconds(_ measurement: Measurement<UnitDuration>?) -> Double? { measurement?.converted(to: .seconds).value }
        func mebibytes(_ measurement: Measurement<UnitInformationStorage>?) -> Double? {
            measurement?.converted(to: .mebibytes).value
        }
        func buckets(_ histogram: MXHistogram<UnitDuration>?) -> [MetricKitHistogramBucket]? {
            guard let histogram else { return nil }
            var result: [MetricKitHistogramBucket] = []
            for case let bucket as MXHistogramBucket<UnitDuration> in histogram.bucketEnumerator {
                result.append(MetricKitHistogramBucket(
                    startMs: bucket.bucketStart.converted(to: .milliseconds).value,
                    endMs: bucket.bucketEnd.converted(to: .milliseconds).value,
                    count: bucket.bucketCount
                ))
            }
            return result
        }
        let network = payload.networkTransferMetrics
        let exits = payload.applicationExitMetrics
        let hitchRatio: Double? = {
            if #available(iOS 26, *) {
                return payload.animationMetrics?.hitchTimeRatio.value
            }
            return nil
        }()
        return MetricKitSnapshot(
            source: .metrics,
            timeBegin: payload.timeStampBegin,
            timeEnd: payload.timeStampEnd,
            cpuTimeS: seconds(payload.cpuMetrics?.cumulativeCPUTime),
            diskWritesMB: mebibytes(payload.diskIOMetrics?.cumulativeLogicalWrites),
            peakMemoryMB: mebibytes(payload.memoryMetrics?.peakMemoryUsage),
            avgSuspendedMemoryMB: mebibytes(payload.memoryMetrics?.averageSuspendedMemory.averageMeasurement),
            launchMs: buckets(payload.applicationLaunchMetrics?.histogrammedTimeToFirstDraw),
            hangMs: buckets(payload.applicationResponsivenessMetrics?.histogrammedApplicationHangTime),
            // The unit is the OS's own ("ms/s" in its JSON); the value is taken as it comes.
            hitchRatioMsPerS: hitchRatio,
            cellularUpMB: mebibytes(network?.cumulativeCellularUpload),
            cellularDownMB: mebibytes(network?.cumulativeCellularDownload),
            wifiUpMB: mebibytes(network?.cumulativeWifiUpload),
            wifiDownMB: mebibytes(network?.cumulativeWifiDownload),
            foregroundS: seconds(payload.applicationTimeMetrics?.cumulativeForegroundTime),
            backgroundS: seconds(payload.applicationTimeMetrics?.cumulativeBackgroundTime),
            foregroundExits: exits.map { foregroundExits($0.foregroundExitData) },
            backgroundExits: exits.map { backgroundExits($0.backgroundExitData) }
        )
    }

    private static func foregroundExits(_ data: MXForegroundExitData) -> [MetricKitExitKind: Int] {
        [
            .normal: data.cumulativeNormalAppExitCount,
            .memoryResourceLimit: data.cumulativeMemoryResourceLimitExitCount,
            .badAccess: data.cumulativeBadAccessExitCount,
            .abnormal: data.cumulativeAbnormalExitCount,
            .illegalInstruction: data.cumulativeIllegalInstructionExitCount,
            .appWatchdog: data.cumulativeAppWatchdogExitCount,
        ]
    }

    private static func backgroundExits(_ data: MXBackgroundExitData) -> [MetricKitExitKind: Int] {
        [
            .normal: data.cumulativeNormalAppExitCount,
            .memoryResourceLimit: data.cumulativeMemoryResourceLimitExitCount,
            .cpuResourceLimit: data.cumulativeCPUResourceLimitExitCount,
            .memoryPressure: data.cumulativeMemoryPressureExitCount,
            .badAccess: data.cumulativeBadAccessExitCount,
            .abnormal: data.cumulativeAbnormalExitCount,
            .illegalInstruction: data.cumulativeIllegalInstructionExitCount,
            .appWatchdog: data.cumulativeAppWatchdogExitCount,
            .suspendedWithLockedFile: data.cumulativeSuspendedWithLockedFileExitCount,
            .backgroundTaskAssertionTimeout: data.cumulativeBackgroundTaskAssertionTimeoutExitCount,
        ]
    }
}
#endif
