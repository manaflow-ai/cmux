public import Foundation
#if canImport(os)
import os
#endif

/// Where every observability lane hands its records. ``submit(_:)`` is the one call each lane makes:
/// from any thread, returns at once, never throws and never touches the disk or the network.
public protocol TelemetrySubmitting: Sendable {
    func submit(_ record: TelemetryRecord)
}

/// The iPhone's telemetry uplink: a disk outbox, batching, an upload to the mobile API (which exports
/// to Axiom), the enablement policy and the remote kill switch (docs/OBSERVABILITY.md).
///
/// ``shared`` starts unconfigured: records submitted before ``start(_:)`` wait in memory (at most
/// ``memoryLimit``) and move to the outbox when it starts. Once started, a record the policy or the
/// service's kill switch refuses is dropped at once; everything else goes to ``TelemetryEngine``'s outbox.
public final class TelemetryUplink: TelemetrySubmitting, Sendable {
    /// The process's uplink.
    public static let shared = TelemetryUplink()

    /// Records kept in memory before the uplink starts (and by tests).
    public static let memoryLimit = 500

    /// Everything the uplink needs from the app. Each member is injectable, so tests use no network,
    /// clock, defaults or file location of the real app.
    public struct Configuration: Sendable {
        public var client: TelemetryClient
        /// The outbox file; nil keeps nothing on disk.
        public var file: URL?
        public var uploader: any TelemetryUploading
        public var clock: any Clock<Duration>
        public var now: @Sendable () -> Date
        /// Low Data Mode and Low Power Mode, read when a send is about to start.
        public var conditions: @Sendable () async -> TelemetryConditions
        /// `TelemetryPreference.appStoreShares()`: the person's choice, else the App Store default.
        public var appStoreShares: @Sendable () -> Bool
        /// `TelemetryPreference.userChoice()`: the person's choice on any build, nil until made.
        public var userChoice: @Sendable () -> Bool?
        /// The Debug build's developer switch (``defaultDeveloperSwitch()``).
        public var developerSwitch: @Sendable () -> Bool
        /// How long after records arrive (app in front) they go out.
        public var debounce: Duration
        /// An outbox this large is sent at once.
        public var flushBytes: Int
        /// The remote dial is read at most this often.
        public var policyInterval: TimeInterval

        public init(client: TelemetryClient, file: URL?, uploader: any TelemetryUploading,
                    clock: any Clock<Duration> = ContinuousClock(),
                    now: @escaping @Sendable () -> Date = { Date() },
                    conditions: @escaping @Sendable () async -> TelemetryConditions = { await TelemetryConditions.current() },
                    appStoreShares: @escaping @Sendable () -> Bool = { TelemetryPreference.appStoreShares() },
                    userChoice: @escaping @Sendable () -> Bool? = { TelemetryPreference.userChoice() },
                    developerSwitch: @escaping @Sendable () -> Bool = { TelemetryUplink.defaultDeveloperSwitch() },
                    debounce: Duration = .seconds(3), flushBytes: Int = 32 * 1024, policyInterval: TimeInterval = 900) {
            self.client = client
            self.file = file
            self.uploader = uploader
            self.clock = clock
            self.now = now
            self.conditions = conditions
            self.appStoreShares = appStoreShares
            self.userChoice = userChoice
            self.developerSwitch = developerSwitch
            self.debounce = debounce
            self.flushBytes = flushBytes
            self.policyInterval = policyInterval
        }
    }

    private struct State {
        var intake: [TelemetryRecord] = []
        var engine: TelemetryEngine?
        var configuration: Configuration?
        var isTeam = false
        /// The session timeline is on (``SessionTimeline``): its records are accepted whatever the build's policy says.
        var timeline = false
        /// The policy alone says off and only the timeline keeps the uplink open: nothing but its records is taken.
        var timelineOnly = false
        /// The policy's verdict; true until the uplink starts, so early records wait for it.
        var local = true
        var remote = TelemetryRemotePolicy.default
        /// Non-failure link events seen, for the remote sample dial.
        var seen = 0
        var ingestScheduled = false
        /// Batches taken from the intake and not yet in the outbox.
        var ingesting = 0
    }

    // lint:allow lock - submit() is synchronous from any thread; the region only appends to a
    // bounded array and reads the gate, never I/O.
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// An uplink that is already started (tests).
    public convenience init(configuration: Configuration) {
        self.init()
        start(configuration)
    }

    /// The Debug build's developer switch: `CMUX_TELEMETRY_UPLINK=1` in the environment, or the
    /// `telemetry.uplink` switch (`devswitch.telemetry.uplink` is `on`).
    public static func defaultDeveloperSwitch() -> Bool {
        ProcessInfo.processInfo.environment["CMUX_TELEMETRY_UPLINK"] == "1"
            || UserDefaults.standard.string(forKey: "devswitch.telemetry.uplink") == "on"
    }

    /// The outbox file of a phone: `telemetry-outbox.json` in Application Support.
    public static func defaultFile() -> URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "telemetry-outbox.json")
    }

    /// A short code the person can read to support (Settings → Help → Diagnostics): the first
    /// eight characters of the install id, upper case, as `ABCD-1234`. Empty until the uplink starts.
    public var diagnosticCode: String {
        state.withLock { $0.configuration?.client.diagnosticCode ?? "" }
    }

    /// Whether records are accepted now: the uplink has not started (they wait in memory), or the policy
    /// and the service's kill switch both allow them.
    public var isCollecting: Bool {
        state.withLock { $0.local && $0.remote.enabled }
    }

    // MARK: Starting

    /// Starts the uplink once; a second call does nothing. Reads the policy, moves records submitted
    /// before it into the outbox (or drops them when the policy says off), and follows the person's
    /// Share diagnostics choice.
    public func start(_ configuration: Configuration) {
        let engine = TelemetryEngine(settings: .init(
            client: configuration.client, file: configuration.file, uploader: configuration.uploader,
            clock: configuration.clock, now: configuration.now, conditions: configuration.conditions,
            debounce: configuration.debounce, flushBytes: configuration.flushBytes,
            policyInterval: configuration.policyInterval,
            isEnabled: { [weak self] in self?.state.withLock { $0.local } ?? false },
            isOpen: { [weak self] in self?.state.withLock { $0.local && $0.remote.enabled } ?? false }
        ), onPolicy: { [weak self] policy in self?.remoteChanged(policy) })
        let started = state.withLock { state in
            guard state.engine == nil else { return false }
            state.configuration = configuration
            state.engine = engine
            return true
        }
        guard started else { return }
        NotificationCenter.default.addObserver(forName: TelemetryPreference.didChange, object: nil, queue: nil) { [weak self] _ in
            self?.reevaluate()
        }
        reevaluate()
        scheduleIngest()
    }

    /// Follows the account: whether one is signed in (the upload carries its bearer) and whether it is the
    /// cmux team's (`ConnectivityTelemetry.shared.audience == .team`: always on).
    public func setAccount(isSignedIn: Bool, isTeam: Bool) {
        let engine = state.withLock { state in
            state.isTeam = isTeam
            return state.engine
        }
        if let engine {
            // task-owner: hands the account to the engine; the engine does the work.
            Task { await engine.setSignedIn(isSignedIn) }
        }
        reevaluate()
    }

    /// The session timeline turned on or off (``SessionTimeline/isOn``: granted by the service and not switched
    /// off). On, its `timeline_event` records are taken in any build; off, the policy alone decides again.
    public func setTimeline(on: Bool) {
        let (changed, engine) = state.withLock { state -> (Bool, TelemetryEngine?) in
            defer { state.timeline = on }
            if !on { state.intake.removeAll { $0.kind == .timelineEvent } }
            return (state.timeline != on, state.engine)
        }
        guard changed else { return }
        reevaluate()
        if !on, let engine {
            // task-owner: drops the timeline's waiting records; ends when done.
            Task { await engine.drop(kind: .timelineEvent) }
        }
    }

    /// The person's choice or the developer switch may have changed: read the policy again.
    public func reevaluate() {
        let (engine, local) = state.withLock { state -> (TelemetryEngine?, Bool) in
            guard let configuration = state.configuration else { return (nil, true) }
            let enablement = TelemetryEnablement(
                config: configuration.client.buildConfig, isTeam: state.isTeam,
                appStoreShares: configuration.appStoreShares(), developerSwitch: configuration.developerSwitch(),
                userChoice: configuration.userChoice())
            // The session timeline keeps the uplink open for its own records when the policy says off (a Debug
            // build, an App Store build whose person does not share): the service granted that account.
            let open = enablement.isEnabled || state.timeline
            state.local = open
            state.timelineOnly = !enablement.isEnabled && state.timeline
            // Off drops what waits at once; the engine clears the outbox and its file.
            if !open { state.intake = [] } else if state.timelineOnly { state.intake.removeAll { $0.kind != .timelineEvent } }
            return (state.engine, open)
        }
        // The engine reads the verdict itself; off also clears what it holds.
        guard let engine, !local else { return }
        // task-owner: clears the outbox and its file; ends when done.
        Task { await engine.closed() }
    }

    private func remoteChanged(_ policy: TelemetryRemotePolicy) {
        state.withLock { state in
            state.remote = policy
            state.seen = 0
            if !policy.enabled { state.intake = [] }
        }
    }

    // MARK: Records

    /// Accepts one record. Returns at once; never throws, never blocks on I/O.
    public func submit(_ record: TelemetryRecord) {
        let engine: TelemetryEngine? = state.withLock { state in
            guard state.local, state.remote.enabled else { return nil }
            if record.kind == .timelineEvent ? !state.timeline : state.timelineOnly { return nil }
            var record = record
            if state.remote.sampleEvery > 1, Self.isSampled(record) {
                state.seen += 1
                if (state.seen - 1) % state.remote.sampleEvery != 0 { return nil }
                let weight = Double(state.remote.sampleEvery)
                if case .number(let rate)? = record.fields["sample_rate"] {
                    record.fields["sample_rate"] = .number(rate * weight)
                } else {
                    record.fields["sample_rate"] = .number(weight)
                }
            }
            state.intake.append(record)
            if state.intake.count > Self.memoryLimit { state.intake.removeFirst(state.intake.count - Self.memoryLimit) }
            guard let engine = state.engine, !state.ingestScheduled else { return nil }
            state.ingestScheduled = true
            return engine
        }
        if let engine {
            // task-owner: moves the intake into the engine's outbox; ends when done.
            Task { await self.ingest(into: engine) }
        }
    }

    /// The remote sample dial applies to non-failure link events only.
    static func isSampled(_ record: TelemetryRecord) -> Bool {
        record.kind == .linkEvent && record.fields["outcome"] != .code("failure")
    }

    private func scheduleIngest() {
        let engine: TelemetryEngine? = state.withLock { state in
            guard let engine = state.engine, !state.ingestScheduled, !state.intake.isEmpty else { return nil }
            state.ingestScheduled = true
            return engine
        }
        if let engine {
            // task-owner: moves the intake into the engine's outbox; ends when done.
            Task { await self.ingest(into: engine) }
        }
    }

    private func ingest(into engine: TelemetryEngine) async {
        let records = state.withLock { state -> [TelemetryRecord] in
            let taken = state.intake
            state.intake = []
            state.ingestScheduled = false
            if !taken.isEmpty { state.ingesting += 1 }
            return taken
        }
        guard !records.isEmpty else { return }
        await engine.ingest(records)
        state.withLock { $0.ingesting -= 1 }
    }

    /// Returns once every record submitted so far is in the outbox (tests).
    private func settleIngest(into engine: TelemetryEngine) async {
        while true {
            await ingest(into: engine)
            let busy = state.withLock { $0.ingesting > 0 || !$0.intake.isEmpty }
            if !busy { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// The records accepted and not yet taken by the outbox: everything before ``start(_:)``, and
    /// what a started uplink has not moved yet (tests).
    public func drain() -> [TelemetryRecord] {
        state.withLock { state in
            defer { state.intake = [] }
            return state.intake
        }
    }

    // MARK: Lifecycle

    /// The app came to the front: read the remote dial (at most every 15 minutes) and send what waits.
    public func becameActive() {
        reevaluate()
        let engine = state.withLock { $0.engine }
        if let engine {
            // task-owner: one foreground pass of the engine.
            Task { await engine.foregrounded() }
        }
    }

    /// The app is leaving the front: the engine stops its timers, writes the outbox and sends what is due.
    /// The caller holds a short background task until this returns.
    public func enteredBackground() async {
        guard let engine = state.withLock({ $0.engine }) else { return }
        await ingest(into: engine)
        await engine.backgrounded()
    }

    // MARK: Test hooks

    /// Moves what was submitted into the outbox and sends what is due now, then returns (tests).
    public func flush() async {
        guard let engine = state.withLock({ $0.engine }) else { return }
        await settleIngest(into: engine)
        await engine.flushAndWait()
    }

    /// The outbox's records, oldest first (tests, diagnostics).
    public func pending() async -> [TelemetryRecord] {
        guard let engine = state.withLock({ $0.engine }) else { return [] }
        await settleIngest(into: engine)
        return await engine.pending()
    }

    /// The outbox's size in bytes (tests, diagnostics).
    public func pendingBytes() async -> Int {
        guard let engine = state.withLock({ $0.engine }) else { return 0 }
        await settleIngest(into: engine)
        return await engine.pendingBytes()
    }

    /// The app came to the front, and waits for the pass to end (tests).
    public func becameActiveAndWait() async {
        reevaluate()
        guard let engine = state.withLock({ $0.engine }) else { return }
        await settleIngest(into: engine)
        await engine.foregrounded()
        await engine.flushAndWait()
    }
}
