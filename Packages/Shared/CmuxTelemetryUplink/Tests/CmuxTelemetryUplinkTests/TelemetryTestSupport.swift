import Foundation
import os
@testable import CmuxTelemetryUplink

/// A clock that moves only when a test says so, and counts who waits on it.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        var deadline: Instant
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [UInt64: Sleeper] = [:]
        var next: UInt64 = 0
    }

    // lint:allow lock - test double; the region never suspends.
    private let state = OSAllocatedUnfairLock(initialState: State())

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .nanoseconds(1) }
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = state.withLock { state -> UInt64 in
            state.next += 1
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready = state.withLock { state -> Bool in
                    if deadline <= state.now { return true }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let sleeper = state.withLock { $0.sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now = state.now.advanced(by: duration)
            let ids = state.sleepers.filter { $0.value.deadline <= state.now }.map(\.key)
            return ids.compactMap { state.sleepers.removeValue(forKey: $0) }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// A wall clock a test sets.
final class NowBox: @unchecked Sendable {
    // lint:allow lock - test double; the region never suspends.
    private let value: OSAllocatedUnfairLock<Date>
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { value = OSAllocatedUnfairLock(initialState: start) }
    var date: Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// A value a test changes while the uplink reads it.
final class Setting<Value: Sendable>: @unchecked Sendable {
    // lint:allow lock - test double; the region never suspends.
    private let box: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { box = OSAllocatedUnfairLock(initialState: value) }
    var value: Value {
        get { box.withLock { $0 } }
        set { box.withLock { $0 = newValue } }
    }
}

/// An uploader that records what it was sent and answers from a script.
final class FakeUploader: TelemetryUploading, @unchecked Sendable {
    struct Sent {
        var body: Data
        var authenticated: Bool
        /// The decoded body.
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
        var records: [[String: Any]] { json["records"] as? [[String: Any]] ?? [] }
        var client: [String: Any] { json["client"] as? [String: Any] ?? [:] }
    }

    private struct State {
        var sent: [Sent] = []
        var script: [TelemetryUploadResult] = []
        var policy: TelemetryRemotePolicy?
        var policyFetches = 0
    }

    // lint:allow lock - test double; the region never suspends.
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The answers to give, in order; once empty, `.accepted(rejected: 0)`.
    func script(_ results: TelemetryUploadResult...) { state.withLock { $0.script = results } }
    func setPolicy(_ policy: TelemetryRemotePolicy?) { state.withLock { $0.policy = policy } }
    var sent: [Sent] { state.withLock { $0.sent } }
    var policyFetches: Int { state.withLock { $0.policyFetches } }

    func upload(_ body: Data, authenticated: Bool) async -> TelemetryUploadResult {
        state.withLock { state in
            state.sent.append(Sent(body: body, authenticated: authenticated))
            return state.script.isEmpty ? .accepted(rejected: 0) : state.script.removeFirst()
        }
    }

    func fetchPolicy() async -> TelemetryRemotePolicy? {
        state.withLock { state in
            state.policyFetches += 1
            return state.policy
        }
    }
}

/// Everything a test needs around one uplink.
struct Rig {
    let uplink: TelemetryUplink
    let uploader: FakeUploader
    let clock: ManualClock
    let now: NowBox
    let file: URL
    let conditions: Setting<TelemetryConditions>
    let appStoreShares: Setting<Bool>
    let developerSwitch: Setting<Bool>

    static let installID = UUID(uuidString: "ABCD1234-0000-4000-8000-000000000001")!

    static func client(config: String = "TestFlight") -> TelemetryClient {
        TelemetryClient(installID: installID, sessionID: UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!,
                        appVersion: "1.2.0", build: "450", config: config, simulator: false, model: "iPhone17,4", os: "27.2")
    }

    static func make(config: String = "TestFlight", file: URL? = nil, uploader: FakeUploader = FakeUploader(),
                     now: NowBox = NowBox(), clock: ManualClock = ManualClock(),
                     appStoreShares: Bool = false, developerSwitch: Bool = false,
                     flushBytes: Int = 32 * 1024) -> Rig {
        let file = file ?? FileManager.default.temporaryDirectory.appending(path: "telemetry-\(UUID().uuidString).json")
        let conditions = Setting(TelemetryConditions.normal)
        let shares = Setting(appStoreShares)
        let developer = Setting(developerSwitch)
        let uplink = TelemetryUplink(configuration: .init(
            client: client(config: config), file: file, uploader: uploader, clock: clock, now: { now.date },
            conditions: { conditions.value }, appStoreShares: { shares.value }, developerSwitch: { developer.value },
            flushBytes: flushBytes))
        return Rig(uplink: uplink, uploader: uploader, clock: clock, now: now, file: file, conditions: conditions,
                   appStoreShares: shares, developerSwitch: developer)
    }

    /// A configuration over a fresh fake uploader and a file that does not exist yet.
    static func configuration(config: String = "TestFlight") -> TelemetryUplink.Configuration {
        TelemetryUplink.Configuration(
            client: client(config: config), file: FileManager.default.temporaryDirectory.appending(path: "telemetry-\(UUID().uuidString).json"),
            uploader: FakeUploader(), clock: ManualClock(), conditions: { .normal }, appStoreShares: { false }, developerSwitch: { false })
    }

    /// An uplink over the same file, as after the app was killed and launched again.
    func relaunch(config: String = "TestFlight") -> Rig {
        Rig.make(config: config, file: file, uploader: FakeUploader(), now: now)
    }
}

func record(_ kind: TelemetryRecord.Kind = .launch, fields: [String: TelemetryRecord.Field] = [:], at: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> TelemetryRecord {
    TelemetryRecord(kind: kind, at: at, fields: fields)
}

/// Polls until `condition` holds (a timer task or an ingest hop is a few scheduler turns away).
func eventually(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}
