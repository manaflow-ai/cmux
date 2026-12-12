public import CmuxTelemetryUplink
import Foundation
#if canImport(os)
import os
#endif

extension WorkspaceListLoad {
    /// The row shape the load read, as the `ttu` ops are keyed: `slim`, `omit` or `full`, with `_z`
    /// when its replies came compressed.
    public var shape: String {
        (capabilities.contains(.slim) ? "slim" : capabilities.contains(.omitEmpty) ? "omit" : "full")
            + (capabilities.contains(.deflate) ? "_z" : "")
    }

    /// The `ttu` population the load's samples belong to (OBSERVABILITY.md: never merge
    /// populations). A pull to refresh is none of them, so it sends a record and no sample.
    var population: LatencyRecorder.Population? {
        switch kind {
        case .cold: .cold
        case .reconnect: .reconnect
        case .refresh: nil
        }
    }

    var latencyContext: LatencyRecorder.Context {
        .init(transport: transport.flatMap(LatencyRecorder.Transport.init(rawValue:)),
              path: path.flatMap(LatencyRecorder.Path.init(rawValue:)),
              network: network.flatMap(LatencyRecorder.Network.init(rawValue:)),
              population: population)
    }

    /// The load's start, which the per-load times count from: the setup batch's send.
    private var startMs: Double { channelOpenMs ?? 0 }

    /// Milliseconds from the load's start to `mark`, nil when the mark is missing.
    private func sinceStart(_ mark: Double?) -> Double? { mark.map { max(0, $0 - startMs) } }

    var firstRowSinceStartMs: Double? { sinceStart(firstRowsMs ?? liveMs) }
    var wholeSinceStartMs: Double? { sinceStart(liveMs) }
    var updatingSinceStartMs: Double? { sinceStart(updatingClearedMs) }

    /// The `workspace_list_fetch` record (contract/telemetry/workspace_list_fetch.json). Fixed words
    /// and numbers only: the Mac id stays on the phone.
    public func telemetryRecord(at date: Date = Date(), sampleRate: Int = 1, droppedBefore: Int = 0) -> TelemetryRecord {
        func ms(_ value: Double?) -> TelemetryRecord.Field? {
            guard let value, value.isFinite else { return nil }
            return .number(min(3_600_000, max(0, value.rounded())))
        }
        var fields: [String: TelemetryRecord.Field] = [
            "load": .code(kind.rawValue),
            "outcome": .code(outcome.rawValue),
            "rows": .number(Double(min(1_000_000, max(0, rows ?? 0)))),
            "pages": .number(Double(min(100_000, pageCount))),
            "replies": .number(Double(min(1_000_000, requests.count))),
            "wire_bytes": .number(Double(max(0, wireBytes))),
            "text_bytes": .number(Double(max(0, bytes))),
            "deflate": .flag(capabilities.contains(.deflate)),
            "omit_empty": .flag(capabilities.contains(.omitEmpty)),
            "slim": .flag(capabilities.contains(.slim)),
            "paged": .flag(capabilities.contains(.pages)),
            "sample_rate": .number(Double(max(1, sampleRate))),
        ]
        fields["attempt"] = attempt == "foreground" ? .code("foreground") : .code("launch")
        if let reason { fields["reason_code"] = .safeCode(reason) }
        if droppedBefore > 0 { fields["dropped_before"] = .number(Double(droppedBefore)) }
        fields["link_up_ms"] = ms(linkUpMs)
        fields["channel_open_ms"] = ms(channelOpenMs)
        fields["handshake_ms"] = ms(handshakeMs)
        fields["first_row_ms"] = ms(firstRowSinceStartMs)
        fields["whole_ms"] = ms(wholeSinceStartMs)
        fields["updating_ms"] = ms(updatingSinceStartMs)
        fields["setup_ms"] = ms(requests.first { $0.cmd == "setup" }?.totalMs)
        if !listRequests.isEmpty {
            fields["page_wait_ms"] = ms(pageWaitMs)
            fields["page_transfer_ms"] = ms(pageTransferMs)
        }
        if let start = applyStartMs, let end = applyEndMs { fields["apply_ms"] = ms(end - start) }
        fields["reads_ms"] = ms(phases.first { $0.name == "reads" }?.ms)
        if let biggest = biggestPhase { fields["biggest_phase"] = .code(biggest.name) }
        let context = latencyContext
        if let value = context.transport { fields["transport"] = .code(value.rawValue) }
        if let value = context.path { fields["path"] = .code(value.rawValue) }
        if let value = context.network { fields["network"] = .code(value.rawValue) }
        return TelemetryRecord(kind: .workspaceListFetch, at: date, fields: fields)
    }
}

/// Sends each finished ``WorkspaceListLoad`` to telemetry: two `ttu` latency samples keyed by the
/// row shape (`ws_list_first_<shape>`, `ws_list_whole_<shape>`) the moment it ends, and one
/// `workspace_list_fetch` record, rate limited per hour. A complete load's record waits up to
/// ``updatingWait`` for "Updating…" to go away (the recorder sends the load again with that time),
/// so the record says how long the notice held.
///
/// Team only: nothing is sampled or sent unless ``team`` says so, which is the session timeline's
/// own gate (``SessionTimeline/isOn``: a verified manaflow.ai account the service granted, so off
/// in production until the Worker turns the timeline on, and the person's switch).
public final class WorkspaceListLoadTelemetry: Sendable {
    public static let shared = WorkspaceListLoadTelemetry()

    /// At most this many records an hour: a link that redials in a loop reads its list each time.
    public static let recordsPerHour = 60
    /// As long as the recorder amends a load with "Updating…" going away.
    public static let updatingWait: Duration = .seconds(60)

    private struct State {
        var started = false
        /// Loads whose samples went out, and whose record is waiting for "Updating…" (by id).
        var sampled: [UUID] = []
        var pending: [UUID: WorkspaceListLoad] = [:]
        var sent: [UUID] = []
        var hour: Date = .distantPast
        var sentThisHour = 0
        var dropped = 0
    }

    // lint:allow lock - a few array and dictionary writes per list load; no I/O inside.
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let submit: @Sendable (TelemetryRecord) -> Void
    private let latency: LatencyRecorder
    private let now: @Sendable () -> Date
    private let later: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void
    private let team: @Sendable () -> Bool

    public init(submit: @escaping @Sendable (TelemetryRecord) -> Void = { TelemetryUplink.shared.submit($0) },
                latency: LatencyRecorder = .shared, now: @escaping @Sendable () -> Date = Date.init,
                later: @escaping @Sendable (Duration, @escaping @Sendable () -> Void) -> Void = { delay, work in
                    Task.detached { try? await Task.sleep(for: delay); work() }
                }, team: @escaping @Sendable () -> Bool = { SessionTimeline.shared.isOn }) {
        self.submit = submit
        self.latency = latency
        self.now = now
        self.later = later
        self.team = team
    }

    /// Follows `recorder`'s finished loads, once.
    public func start(_ recorder: WorkspaceListLoadRecorder = .shared) {
        let first = state.withLock { state in
            defer { state.started = true }
            return !state.started
        }
        guard first else { return }
        // Held for as long as the recorder: `shared` lives for the process, and a test's instance as long as its recorder.
        recorder.addObserver { load in self.observe(load) }
    }

    func observe(_ load: WorkspaceListLoad) {
        guard load.outcome != .inProgress, team() else { return }
        enum Step { case none, sampleAndHold, sampleAndSend, send }
        let step: Step = state.withLock { state in
            if state.sent.contains(load.id) { return .none }
            let firstSight = !state.sampled.contains(load.id)
            if firstSight {
                state.sampled.append(load.id)
                if state.sampled.count > 64 { state.sampled.removeFirst() }
            }
            // A complete load without "Updating…" gone yet waits for the recorder's amendment.
            if load.outcome == .complete, load.updatingClearedMs == nil, firstSight {
                state.pending[load.id] = load
                return .sampleAndHold
            }
            state.pending[load.id] = nil
            return firstSight ? .sampleAndSend : .send
        }
        switch step {
        case .none: return
        case .sampleAndHold:
            sample(load)
            later(Self.updatingWait) { [weak self] in self?.sendPending(load.id) }
        case .sampleAndSend:
            sample(load)
            send(load)
        case .send:
            send(load)
        }
    }

    private func sendPending(_ id: UUID) {
        guard let load = state.withLock({ $0.pending.removeValue(forKey: id) }) else { return }
        send(load)
    }

    private func send(_ load: WorkspaceListLoad) {
        let date = now()
        let (go, dropped): (Bool, Int) = state.withLock { state in
            guard !state.sent.contains(load.id) else { return (false, 0) }
            state.sent.append(load.id)
            if state.sent.count > 64 { state.sent.removeFirst() }
            if date.timeIntervalSince(state.hour) >= 3_600 {
                state.hour = date
                state.sentThisHour = 0
            }
            guard state.sentThisHour < Self.recordsPerHour else {
                state.dropped += 1
                return (false, 0)
            }
            state.sentThisHour += 1
            defer { state.dropped = 0 }
            return (true, state.dropped)
        }
        if go { submit(load.telemetryRecord(at: date, droppedBefore: dropped)) }
    }

    /// The load's `ttu` samples, taken when it ends so the recorder judges its span against the
    /// foreground stretch it ran in.
    private func sample(_ load: WorkspaceListLoad) {
        guard load.population != nil else { return }
        let context = load.latencyContext
        let shape = load.shape
        switch load.outcome {
        case .complete:
            if let ms = load.firstRowSinceStartMs { latency.record(surface: .ttu, op: "ws_list_first_\(shape)", ms: ms, context: context) }
            if let ms = load.wholeSinceStartMs { latency.record(surface: .ttu, op: "ws_list_whole_\(shape)", ms: ms, context: context) }
            latency.record(surface: .ttu, op: "ws_list_whole_\(shape)", context: context,
                           counters: .init(bytes: Double(load.wireBytes)))
        case .partial where load.reason == "superseded":
            break
        case .partial, .failed, .refused:
            latency.record(surface: .ttu, op: "ws_list_whole_\(shape)", ms: 0, outcome: .fail, context: context)
        case .inProgress:
            break
        }
    }
}
