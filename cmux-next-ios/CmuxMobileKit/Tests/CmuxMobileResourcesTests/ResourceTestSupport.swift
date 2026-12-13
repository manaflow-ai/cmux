import CmuxTelemetryUplink
import Foundation
import Synchronization
@testable import CmuxMobileResources

/// An in-memory ``ResourceStateStore`` that keeps what it is given, as JSON, like the file store.
final class MemoryStateStore: ResourceStateStore {
    private let values = Mutex<[String: Data]>([:])

    func load<Value: Decodable>(_ type: Value.Type, key: String) -> Value? {
        guard let data = values.withLock({ $0[key] }) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(Value.self, from: data)
    }

    func save<Value: Encodable>(_ value: Value, key: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        if let data = try? encoder.encode(value) { values.withLock { $0[key] = data } }
    }
}

/// Collects what is submitted.
final class RecordingUplink: TelemetrySubmitting {
    private let held = Mutex<[TelemetryRecord]>([])
    var records: [TelemetryRecord] { held.withLock { $0 } }
    func submit(_ record: TelemetryRecord) { held.withLock { $0.append(record) } }
}

enum Fixtures {
    static let begin = Date(timeIntervalSince1970: 1_800_000_000)
    static let end = Date(timeIntervalSince1970: 1_800_086_400)

    static let identity = RunIdentity(build: "450", version: "1.2.0", osVersion: "Version 26.4 (Build 23E1)")

    /// A payload with every field MetricKit gives the mapper.
    static var fullSnapshot: MetricKitSnapshot {
        MetricKitSnapshot(
            source: .metrics, timeBegin: begin, timeEnd: end,
            cpuTimeS: 412.345, diskWritesMB: 83.126, peakMemoryMB: 612.5, avgSuspendedMemoryMB: 96.04,
            launchMs: [
                MetricKitHistogramBucket(startMs: 0, endMs: 100, count: 3),
                MetricKitHistogramBucket(startMs: 100, endMs: 200, count: 2),
                MetricKitHistogramBucket(startMs: 800, endMs: 900, count: 1),
            ],
            hangMs: [MetricKitHistogramBucket(startMs: 100, endMs: 250, count: 4)],
            hitchRatioMsPerS: 3.456,
            cellularUpMB: 1.5, cellularDownMB: 12.25, wifiUpMB: 20, wifiDownMB: 150.75,
            foregroundS: 5400.4, backgroundS: 120.6,
            foregroundExits: [.normal: 7, .memoryResourceLimit: 1, .badAccess: 0, .abnormal: 2, .illegalInstruction: 0, .appWatchdog: 1],
            backgroundExits: [
                .normal: 20, .memoryResourceLimit: 0, .cpuResourceLimit: 1, .memoryPressure: 5, .badAccess: 0, .abnormal: 0,
                .illegalInstruction: 0, .appWatchdog: 0, .suspendedWithLockedFile: 1, .backgroundTaskAssertionTimeout: 2,
            ],
            cpuExceptions: 2, diskWriteExceptions: 1
        )
    }
}

extension TelemetryRecord {
    func number(_ key: String) -> Double? { if case .number(let value) = fields[key] { value } else { nil } }
    func code(_ key: String) -> String? { if case .code(let value) = fields[key] { value } else { nil } }
    func flag(_ key: String) -> Bool? { if case .flag(let value) = fields[key] { value } else { nil } }
}
