import Foundation

/// The uplink's serial worker: owns the outbox, its file, the timers and every send. All state is
/// here, behind the actor, so nothing locks and nothing blocks the caller of
/// ``TelemetryUplink/submit(_:)``.
///
/// A send happens when the app comes to the front, a few seconds after records arrive while the app
/// is in front, when it enters the background (the caller holds a short background task for it),
/// and when the outbox passes ``Settings/flushBytes``. Timers run only in the foreground: the
/// debounce and the backoff wait are cancelled on the way out and re-armed on the way in.
actor TelemetryEngine {
    struct Settings: Sendable {
        var client: TelemetryClient
        var file: URL?
        var uploader: any TelemetryUploading
        var clock: any Clock<Duration>
        var now: @Sendable () -> Date
        var conditions: @Sendable () async -> TelemetryConditions
        /// How long after records arrive (app in front) they go out.
        var debounce: Duration
        /// An outbox this large (or ``TelemetryOutbox/maxBatchRecords`` records) is sent at once.
        var flushBytes: Int
        /// The remote dial is read at most this often, and at most once per foreground.
        var policyInterval: TimeInterval
        /// The policy (``TelemetryEnablement``) allows telemetry on this phone. Read at the moment of use, so a
        /// change is never a hop behind a record.
        var isEnabled: @Sendable () -> Bool
        /// Enabled, and the service's kill switch is not off: records are taken and sent.
        var isOpen: @Sendable () -> Bool
    }

    private let settings: Settings
    private let onPolicy: @Sendable (TelemetryRemotePolicy) -> Void
    private let encoder = TelemetryWire.encoder()
    private let decoder = TelemetryWire.decoder()
    private let envelopeBytes: Int
    private let loading: Task<TelemetryOutbox, Never>

    private var outbox = TelemetryOutbox()
    private var merged = false
    private var signedIn = false
    private var foreground = false
    private var flushing = false
    private var lastPolicy: Date?
    private var debounceTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?

    init(settings: Settings, onPolicy: @escaping @Sendable (TelemetryRemotePolicy) -> Void) {
        self.settings = settings
        self.onPolicy = onPolicy
        let encoder = TelemetryWire.encoder()
        envelopeBytes = ((try? encoder.encode(TelemetryWire.Body(client: settings.client, records: [])))?.count ?? 512) + 16
        let file = settings.file
        let now = settings.now
        // task-owner: reads the outbox file once; every method waits for it before it touches the outbox.
        loading = Task.detached(priority: .utility) {
            guard let file, let data = try? Data(contentsOf: file) else { return TelemetryOutbox() }
            return TelemetryOutbox.decode(data, now: now(), encoder: TelemetryWire.encoder(), decoder: TelemetryWire.decoder())
        }
    }

    /// Waits for the file read and takes its records in front of anything queued since.
    private func ready() async {
        let loaded = await loading.value
        guard !merged else { return }
        merged = true
        // A new launch tries at once: a backoff is the last launch's.
        var combined = loaded
        combined.resetBackoff()
        for entry in outbox.entries { combined.add(entry) }
        combined.trim()
        outbox = combined
        if !settings.isOpen() { clear() }
    }

    // MARK: Inputs

    /// What the outbox holds, oldest first (tests, diagnostics).
    func pending() async -> [TelemetryRecord] {
        await ready()
        return outbox.entries.map(\.record)
    }

    func pendingBytes() async -> Int {
        await ready()
        return outbox.bytes
    }

    func setSignedIn(_ value: Bool) {
        signedIn = value
    }

    /// One kind is no longer wanted (the session timeline turned off): what waits of it goes, on disk too.
    func drop(kind: TelemetryRecord.Kind) async {
        await ready()
        outbox.remove(kind: kind)
        persist()
    }

    /// The policy or the kill switch turned telemetry off: the outbox and its file go.
    func closed() async {
        await ready()
        if !settings.isOpen() { clear() }
    }

    func ingest(_ records: [TelemetryRecord]) async {
        await ready()
        guard settings.isOpen(), !records.isEmpty else { return }
        outbox.append(records, at: settings.now(), encoder: encoder)
        if outbox.bytes >= settings.flushBytes || outbox.count >= TelemetryOutbox.maxBatchRecords {
            persist()
            await flush()
        } else if foreground {
            scheduleDebounce()
        } else {
            // No timer in the background: keep the records on disk until the app is in front again.
            persist()
        }
    }

    /// The app came to the front: re-arm the timers, read the remote dial (at most once, and not more
    /// than every ``Settings/policyInterval``), send what waits.
    func foregrounded() async {
        await ready()
        foreground = true
        guard settings.isEnabled() else { return }
        await readPolicy()
        guard settings.isOpen() else { return }
        await flush()
    }

    /// The app is going to the background: no timers from here, the outbox is on disk, and what is due
    /// goes out now (the caller keeps the process alive for it with a short background task).
    func backgrounded() async {
        await ready()
        foreground = false
        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil
        persist()
        guard settings.isOpen() else { return }
        // The caller's background task lasts as long as this: wait for a send already in flight too.
        await flushAndWait()
    }

    // MARK: Sending

    /// Sends the outbox in batches until it is empty or a send must wait.
    func flush() async {
        await ready()
        guard settings.isOpen(), !flushing else { return }
        outbox.expire(now: settings.now())
        guard !outbox.isEmpty else { persist(); return }
        if let wait = outbox.notBefore, wait > settings.now() {
            scheduleRetry(at: wait)
            return
        }
        let conditions = await settings.conditions()
        guard conditions.allowsSend(outboxBytes: outbox.bytes), settings.isOpen(), !flushing else { return }
        flushing = true
        defer { flushing = false }
        while settings.isOpen() {
            let batch = outbox.nextBatch(envelopeBytes: envelopeBytes)
            guard !batch.isEmpty,
                  let body = try? encoder.encode(TelemetryWire.Body(client: settings.client, records: batch)) else { break }
            let ids = Set(batch.map(\.id))
            let result = await settings.uploader.upload(body, authenticated: signedIn)
            guard settings.isOpen() else { return }
            switch result {
            case .accepted, .refused:
                outbox.remove(ids: ids)
                outbox.succeeded()
                persist()
            case .retry:
                outbox.failed(at: settings.now())
                persist()
                if let wait = outbox.notBefore { scheduleRetry(at: wait) }
                return
            }
        }
    }

    private func readPolicy() async {
        let now = settings.now()
        if let last = lastPolicy, now.timeIntervalSince(last) < settings.policyInterval { return }
        guard let policy = await settings.uploader.fetchPolicy() else { return }
        lastPolicy = settings.now()
        onPolicy(policy)
        if !policy.enabled { clear() }
    }

    /// Sends what is due and returns once no send is in flight (tests).
    func flushAndWait() async {
        while flushing { try? await Task.sleep(for: .milliseconds(1)) }
        await flush()
        while flushing { try? await Task.sleep(for: .milliseconds(1)) }
    }

    // MARK: Timers (foreground only)

    private func scheduleDebounce() {
        guard foreground, debounceTask == nil else { return }
        let clock = settings.clock
        let delay = settings.debounce
        // task-owner: the debounce; cancelled when the app leaves the front, ends after one flush.
        debounceTask = Task { [weak self] in
            do { try await clock.sleep(for: delay) } catch { return }
            await self?.debounced()
        }
    }

    private func debounced() async {
        debounceTask = nil
        guard foreground else { return }
        persist()
        await flush()
    }

    private func scheduleRetry(at date: Date) {
        guard foreground, retryTask == nil else { return }
        let clock = settings.clock
        let wait = max(date.timeIntervalSince(settings.now()), 0.1)
        // task-owner: the backoff wait; cancelled when the app leaves the front, ends after one flush.
        retryTask = Task { [weak self] in
            do { try await clock.sleep(for: .milliseconds(Int(wait * 1000))) } catch { return }
            await self?.retried()
        }
    }

    private func retried() async {
        retryTask = nil
        guard foreground else { return }
        await flush()
    }

    // MARK: File

    private func clear() {
        outbox.removeAll()
        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil
        if let file = settings.file { try? FileManager.default.removeItem(at: file) }
    }

    private func persist() {
        guard let file = settings.file else { return }
        if outbox.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = outbox.encoded(encoder: encoder) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
