public import Foundation
#if canImport(os)
import os
#endif

/// A channel or link that knows which Mac it belongs to: the words a timeline event of its own carries
/// (`mac`, `trace`, `service`, `lane`), so code that holds only the channel can say whose it is.
public protocol TimelineTagged {
    var timelineCodes: [String: TimelineWord] { get }
}

/// The verbose session timeline (cmux-next-ios/docs/OBSERVABILITY.md "Session timeline"): every step of a
/// session that can explain a slow or broken moment, kept in a ring on the device and sent in batches as
/// `timeline_event` records.
///
/// **Who.** On only while both hold: the service granted it to the signed-in account (``Grant/granted``, decided
/// there from the verified email, manaflow.ai only) and the person has not turned the switch off (Settings →
/// Developer → Session timeline). Anything else records nothing and deletes what was kept.
///
/// **What.** Fixed words, numbers and flags (``TimelineVocabulary``). Callers pass constants and measurements;
/// an id goes through ``TimelineVocabulary/hash(_:)`` and a reason through ``TimelineVocabulary/reason(_:)``.
///
/// **Cost.** ``emit(_:_:codes:numbers:flags:volume:)`` takes one lock and returns; it does no I/O. Sending is
/// the uplink's (HTTPS to the mobile API, never the Mac link), under a byte budget per UTC day.
public final class SessionTimeline: Sendable {
    public static let shared = SessionTimeline()

    /// What the service said about the signed-in account.
    public enum Grant: String, Sendable, Equatable, Codable {
        /// Not asked yet, or signed out: off.
        case unknown
        /// A verified manaflow.ai account: on unless the switch is off.
        case granted
        /// Any other account: off, and nothing kept.
        case denied
    }

    /// Where a step belongs. The catalog's `area` values.
    public enum Area: String, Sendable, Equatable, Codable, CaseIterable {
        case app, net, signal, dial, link, channel, request, list, ui, backend, traffic, bandwidth, hub, meta
    }

    /// How much of a kind of event there is. ``high`` (a fast request that worked, an RTT sample) stays in the
    /// ring but is no longer sent once most of the day's budget is used, so the rare events keep their room.
    public enum Volume: Sendable, Equatable {
        case normal, high
    }

    /// One step. `tMs` is monotonic since the process started its timeline; `launch` tells launches apart in a
    /// ring that outlives one.
    public struct Event: Sendable, Equatable, Codable {
        public var seq: Int
        public var launch: String
        public var at: Date
        public var tMs: Int
        public var area: Area
        public var name: String
        public var codes: [String: String]
        public var numbers: [String: Double]
        public var flags: [String: Bool]
    }

    public struct Limits: Sendable, Equatable {
        /// Events the ring holds; the oldest go first.
        public var ringEvents = 6_000
        /// Estimated bytes of events handed to the uplink per UTC day.
        public var dailyUploadBytes = 4 * 1_048_576
        /// The share of the budget after which ``Volume/high`` events are kept but not sent.
        public var highVolumeShare = 0.8
        /// Events accepted per ten seconds; more are counted and dropped (a runaway loop).
        public var burstPerTenSeconds = 3_000
        /// The ring is written to disk after this many new events (and when the app leaves the front).
        public var persistEvery = 250
        /// The length of a traffic window.
        public var trafficWindow: TimeInterval = 10

        public init() {}
    }

    /// What Settings shows.
    public struct Status: Sendable, Equatable {
        public var grant: Grant
        public var switchOn: Bool
        public var isOn: Bool { grant == .granted && switchOn }
        public var ringEvents: Int
        public var uploadedBytesToday: Int
        public var dailyUploadBytes: Int
        /// Events kept in the ring but not sent because the day's budget was used.
        public var withheldToday: Int
        /// Events dropped by the burst limit since launch.
        public var dropped: Int
    }

    struct Stored: Codable, Sendable {
        var version = 1
        var day = ""
        var uploadedBytes = 0
        var withheld = 0
        var events: [Event] = []
    }

    private struct Traffic: Sendable {
        var bytesIn = 0
        var bytesOut = 0
        var codes: [String: TimelineWord] = [:]
    }

    /// Something on screen now (a banner, dimmed rows): what it says and since when.
    private struct Shown: Sendable {
        var state: String
        var since: ContinuousClock.Instant
        var codes: [String: TimelineWord]
    }

    private struct State: Sendable {
        var grant: Grant = .unknown
        var switchOn = true
        var limits = Limits()
        var ring: [Event] = []
        var seq = 0
        var context: [String: String] = ["side": "phone"]
        var day = ""
        var uploadedBytes = 0
        var withheld = 0
        var dropped = 0
        var burstStart: TimeInterval = 0
        var burstCount = 0
        var saidBudget = false
        var file: URL?
        var loaded = false
        var uplink: (any TelemetrySubmitting)?
        var unsaved = 0
        var saving = false
        var traffic: [String: Traffic] = [:]
        var trafficStart: TimeInterval?
        var shown: [String: Shown] = [:]
        var causes: [String: [String: TimelineWord]] = [:]
        /// This process said its `app`/`launch` (once, the first time the timeline is on).
        var saidLaunch = false
        var on: Bool { grant == .granted && switchOn }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let launch: String
    private let started: ContinuousClock.Instant
    private let clock: @Sendable () -> Date

    public init(launch: String = String(UUID().uuidString.lowercased().prefix(8)), now: @escaping @Sendable () -> Date = { Date() }) {
        self.launch = TimelineVocabulary.code(launch)
        self.started = ContinuousClock.now
        self.clock = now
    }

    // MARK: Setup and gate

    /// Posted (on any thread) when the grant or the switch changes: Settings reads ``status()`` again.
    public static let didChange = Notification.Name("dev.cmux.telemetry.timeline.didChange")
    /// The person's switch in `UserDefaults` (Settings → Developer → Session timeline). Missing: on.
    public static let switchKey = "cmuxMobile.developer.sessionTimeline"
    /// The service's last answer, kept so a launch records from its first moment: `<user id> <granted|denied> <unix seconds>`.
    static let grantKey = "cmuxMobile.developer.sessionTimeline.grant"
    /// How long a kept answer stands in for the service's. Every launch asks again whatever this says.
    static let grantLifetime: TimeInterval = 24 * 3600

    /// The person's switch as stored.
    public static func storedSwitch(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: switchKey) == nil ? true : defaults.bool(forKey: switchKey)
    }

    /// The service's answer for `userID` kept from an earlier launch, if it is not older than a day.
    /// It is the service's own verdict for this account (never the app's guess from an email), and the
    /// service refuses the upload of anyone it would not grant, so a stale one sends nothing.
    public static func keptGrant(userID: String, defaults: UserDefaults = .standard, now: Date = Date()) -> Grant {
        let parts = (defaults.string(forKey: grantKey) ?? "").split(separator: " ")
        guard parts.count == 3, parts[0] == Substring(userID), let at = TimeInterval(parts[2]),
              now.timeIntervalSince1970 - at < grantLifetime, now.timeIntervalSince1970 >= at else { return .unknown }
        return Grant(rawValue: String(parts[1])) ?? .unknown
    }

    /// Keeps the service's answer for `userID` (nil: forgets it, at sign-out).
    public static func keepGrant(_ grant: Grant, userID: String?, defaults: UserDefaults = .standard, now: Date = Date()) {
        guard let userID, !userID.contains(" "), grant != .unknown else {
            defaults.removeObject(forKey: grantKey)
            return
        }
        defaults.set("\(userID) \(grant.rawValue) \(Int(now.timeIntervalSince1970))", forKey: grantKey)
    }

    /// Where the ring is kept and where events are sent. Call once at launch; the gate decides the rest.
    public func configure(file: URL?, uplink: (any TelemetrySubmitting)?, limits: Limits = Limits()) {
        state.withLock { state in
            state.file = file
            state.uplink = uplink
            state.limits = limits
        }
    }

    /// The ring's file in Application Support.
    public static func defaultFile() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("telemetry-timeline.json")
    }

    /// Whether events are being recorded now.
    public var isOn: Bool { state.withLock { $0.on } }

    /// What the service said. Anything but ``Grant/granted`` deletes the ring and its file.
    public func setGrant(_ grant: Grant) {
        change { $0.grant = grant }
    }

    /// The person's switch. Off deletes the ring and its file.
    public func setSwitch(on: Bool) {
        change { $0.switchOn = on }
    }

    private typealias Outgoing = [(any TelemetrySubmitting, TelemetryRecord)]

    private func change(_ body: @Sendable (inout State) -> Void) {
        let result: (turnedOn: Bool, wipe: Bool, file: URL?, launch: Bool) = state.withLock { state in
            let was = state.on
            body(&state)
            if state.on {
                defer { state.saidLaunch = true }
                return (!was, false, nil, !state.saidLaunch)
            }
            // Off: nothing stays. The day's budget is kept in memory so a flip of the switch does not reset it.
            state.ring.removeAll()
            state.traffic.removeAll()
            state.trafficStart = nil
            state.shown.removeAll()
            state.causes.removeAll()
            state.unsaved = 0
            state.loaded = false
            return (false, true, state.file, false)
        }
        if result.wipe, let file = result.file { try? FileManager.default.removeItem(at: file) }
        if result.turnedOn {
            load()
            emit(.meta, "timeline_on")
            // `t_ms` of this event is how long after the process started its timeline the account was known.
            if result.launch { emit(.app, "launch") }
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// Words every later event carries (the phone's own hashed id as `peer`).
    public func setContext(_ codes: [String: TimelineWord]) {
        state.withLock { state in
            for (key, value) in codes where TimelineVocabulary.codeKeys.contains(key) {
                state.context[key] = TimelineVocabulary.word(key, value.value)
            }
        }
    }

    // MARK: Events

    /// Records one step. `name` and every word are ``TimelineWord``s (a literal, a protocol identifier, a
    /// classified reason or a hash: never text); keys the catalog does not list are left out, as are numbers
    /// that are negative or not finite.
    public func emit(_ area: Area, _ name: TimelineWord, codes: [String: TimelineWord] = [:], numbers: [String: Double] = [:],
                     flags: [String: Bool] = [:], volume: Volume = .normal) {
        let now = clock()
        let tMs = Self.milliseconds(ContinuousClock.now - started)
        let result: (send: Outgoing, save: Bool) = state.withLock { state in
            guard state.on else { return ([], false) }
            var send: Outgoing = []
            flushTraffic(&state, now: now, tMs: tMs, force: false, into: &send)
            append(&state, now: now, tMs: tMs, area: area, name: name, codes: codes, numbers: numbers, flags: flags,
                   volume: volume, into: &send)
            var save = false
            if state.unsaved >= state.limits.persistEvery, !state.saving, state.file != nil {
                state.saving = true
                save = true
            }
            return (send, save)
        }
        for (uplink, record) in result.send { uplink.submit(record) }
        if result.save {
            // task-owner: writes the ring once and ends.
            Task.detached(priority: .utility) { self.persist() }
        }
    }

    /// What a slot of the screen shows now (`banner`: "Reconnecting…", "Updating…"; `rows`: dimmed): one
    /// `ui` event when it appears (`<slot>_shown`, with the cause last given by ``setCause(_:_:)``) and one
    /// when it goes or changes (`<slot>_hidden`, with how long it was up). `state` nil: nothing shown.
    /// `key` tells apart several of one slot (the dimmed rows of each Mac); it is never sent.
    public func setShown(_ slot: TimelineWord, key: String = "", state shownState: TimelineWord?, codes: [String: TimelineWord] = [:]) {
        let now = ContinuousClock.now
        let held = slot.value + key
        let steps: [(TimelineWord, [String: TimelineWord], [String: Double])] = state.withLock { state in
            guard state.on else { return [] }
            let was = state.shown[held]
            guard was?.state != shownState?.value else { return [] }
            var steps: [(TimelineWord, [String: TimelineWord], [String: Double])] = []
            if let was {
                var words = was.codes
                words["state"] = .made(was.state)
                words["to"] = shownState ?? "none"
                steps.append((.made(slot.value + "_hidden"), words, ["ms": (now - was.since).timelineMs]))
            }
            if let shownState {
                var words = (state.causes[held] ?? [:]).merging(codes) { $1 }
                words["state"] = shownState
                words["from"] = was.map { TimelineWord.made($0.state) } ?? "none"
                state.shown[held] = Shown(state: shownState.value, since: now, codes: words)
                steps.append((.made(slot.value + "_shown"), words, [:]))
            } else {
                state.shown[held] = nil
            }
            return steps
        }
        for (name, words, numbers) in steps { emit(.ui, name, codes: words, numbers: numbers) }
    }

    /// Why a slot shows what it shows, said by the code that decides it (the link's phase and reason for the
    /// connection banner, what is still being read for "Updating…"); the next `<slot>_shown` carries it.
    public func setCause(_ slot: TimelineWord, _ codes: [String: TimelineWord]) {
        state.withLock { state in
            guard state.on else { return }
            state.causes[slot.value] = codes
        }
    }

    /// Counts bytes of one service on the Mac link. Every ``Limits/trafficWindow`` the totals become one
    /// `traffic`/`window` event per service that moved bytes: what else was using the link.
    public func count(service: TimelineWord, bytesIn: Int = 0, bytesOut: Int = 0, codes: [String: TimelineWord] = [:]) {
        let now = clock()
        let tMs = Self.milliseconds(ContinuousClock.now - started)
        let send: Outgoing = state.withLock { state in
            guard state.on else { return [] }
            var send: Outgoing = []
            if state.trafficStart == nil { state.trafficStart = now.timeIntervalSinceReferenceDate }
            var entry = state.traffic[service.value] ?? Traffic(codes: codes)
            entry.bytesIn += max(bytesIn, 0)
            entry.bytesOut += max(bytesOut, 0)
            state.traffic[service.value] = entry
            flushTraffic(&state, now: now, tMs: tMs, force: false, into: &send)
            return send
        }
        for (uplink, record) in send { uplink.submit(record) }
    }

    private func flushTraffic(_ state: inout State, now: Date, tMs: Int, force: Bool,
                              into send: inout Outgoing) {
        guard let start = state.trafficStart else { return }
        let elapsed = now.timeIntervalSinceReferenceDate - start
        guard force || elapsed >= state.limits.trafficWindow else { return }
        let traffic = state.traffic
        state.traffic.removeAll(keepingCapacity: true)
        state.trafficStart = nil
        for (service, entry) in traffic.sorted(by: { $0.key < $1.key }) where entry.bytesIn + entry.bytesOut > 0 {
            var codes = entry.codes
            codes["service"] = .made(service)
            append(&state, now: now, tMs: tMs, area: .traffic, name: "window", codes: codes,
                   numbers: ["bytes_in": Double(entry.bytesIn), "bytes_out": Double(entry.bytesOut),
                             "ms": (max(elapsed, 0) * 1000).rounded()],
                   flags: [:], volume: .normal, into: &send)
        }
    }

    private func append(_ state: inout State, now: Date, tMs: Int, area: Area, name: TimelineWord, codes: [String: TimelineWord],
                        numbers: [String: Double], flags: [String: Bool], volume: Volume,
                        into send: inout Outgoing) {
        // The burst limit: a loop that emits without end costs a counter, not the ring or the budget.
        let second = now.timeIntervalSinceReferenceDate
        if second - state.burstStart >= 10 {
            state.burstStart = second
            state.burstCount = 0
        }
        state.burstCount += 1
        if state.burstCount > state.limits.burstPerTenSeconds {
            state.dropped += 1
            return
        }
        var words = state.context
        for (key, value) in codes where TimelineVocabulary.codeKeys.contains(key) {
            words[key] = TimelineVocabulary.word(key, value.value)
        }
        words["area"] = nil
        words["name"] = nil
        words["launch"] = nil
        var measured: [String: Double] = [:]
        for (key, value) in numbers where TimelineVocabulary.numberKeys.contains(key) && value.isFinite && value >= 0 {
            measured[key] = value
        }
        measured["seq"] = nil
        measured["t_ms"] = nil
        let kept = flags.filter { TimelineVocabulary.flagKeys.contains($0.key) }
        state.seq += 1
        let event = Event(seq: state.seq, launch: launch, at: now, tMs: tMs, area: area,
                          name: name.value, codes: words, numbers: measured, flags: kept)
        state.ring.append(event)
        if state.ring.count > state.limits.ringEvents + 256 {
            state.ring.removeFirst(state.ring.count - state.limits.ringEvents)
        }
        state.unsaved += 1

        // The day's budget, by UTC day.
        let day = Self.day(now)
        if day != state.day {
            state.day = day
            state.uploadedBytes = 0
            state.withheld = 0
            state.saidBudget = false
        }
        guard let uplink = state.uplink else { return }
        let budget = state.limits.dailyUploadBytes
        let size = Self.estimatedBytes(event)
        let over = state.uploadedBytes + size > budget
        let thin = volume == .high && Double(state.uploadedBytes) >= Double(budget) * state.limits.highVolumeShare
        if over || thin {
            state.withheld += 1
            if over, !state.saidBudget {
                // Said once a day, and sent: the query "was the timeline cut short" needs it.
                state.saidBudget = true
                state.seq += 1
                let note = Event(seq: state.seq, launch: launch, at: now, tMs: tMs, area: .meta, name: "budget_used",
                                 codes: state.context, numbers: ["bytes": Double(state.uploadedBytes)], flags: [:])
                state.ring.append(note)
                send.append((uplink, Self.record(note)))
            }
            return
        }
        state.uploadedBytes += size
        send.append((uplink, Self.record(event)))
    }

    // MARK: The ring

    /// The ring, oldest first: what a later pull reads (Settings → Developer → Session timeline → Export).
    public func snapshot() -> [Event] { state.withLock { $0.ring } }

    /// The ring as JSON lines, one event per line, flattened the way the dataset holds them.
    public func exportJSONLines() -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var out = Data()
        for event in snapshot() {
            if let line = try? encoder.encode(Self.record(event)) {
                out.append(line)
                out.append(0x0a)
            }
        }
        return out
    }

    public func status() -> Status {
        state.withLock { state in
            Status(grant: state.grant, switchOn: state.switchOn, ringEvents: state.ring.count,
                   uploadedBytesToday: state.uploadedBytes, dailyUploadBytes: state.limits.dailyUploadBytes,
                   withheldToday: state.withheld, dropped: state.dropped)
        }
    }

    /// Writes the ring to its file (the app leaving the front, and every ``Limits/persistEvery`` events).
    public func persist() {
        let now = clock()
        let tMs = Self.milliseconds(ContinuousClock.now - started)
        let job: (send: Outgoing, file: URL?, stored: Stored?) = state.withLock { state in
            state.saving = false
            guard state.on, let file = state.file else { return ([], nil, nil) }
            var send: Outgoing = []
            flushTraffic(&state, now: now, tMs: tMs, force: true, into: &send)
            state.unsaved = 0
            let tail = state.ring.suffix(state.limits.ringEvents)
            return (send, file, Stored(day: state.day, uploadedBytes: state.uploadedBytes, withheld: state.withheld, events: Array(tail)))
        }
        for (uplink, record) in job.send { uplink.submit(record) }
        guard let file = job.file, let stored = job.stored else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(stored) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Readable after the first unlock (a background write), like the outbox; never in a backup.
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = file
        try? target.setResourceValues(values)
    }

    /// Reads the ring an earlier launch left, once, when the timeline turns on: its events come before this
    /// launch's, and the day's budget carries over.
    private func load() {
        let file: URL? = state.withLock { state in
            guard !state.loaded else { return nil }
            state.loaded = true
            return state.file
        }
        guard let file, let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let stored = try? decoder.decode(Stored.self, from: data), stored.version == 1 else { return }
        let today = Self.day(clock())
        state.withLock { state in
            guard state.on else { return }
            state.ring.insert(contentsOf: stored.events.suffix(state.limits.ringEvents), at: 0)
            if stored.day == today {
                state.day = today
                state.uploadedBytes += stored.uploadedBytes
                state.withheld += stored.withheld
            }
        }
    }

    // MARK: Records

    /// The `timeline_event` record of one event: the wire and dataset shape.
    public static func record(_ event: Event) -> TelemetryRecord {
        var fields: [String: TelemetryRecord.Field] = [
            "area": .code(event.area.rawValue), "name": .code(event.name), "launch": .code(event.launch),
            "seq": .number(Double(event.seq)), "t_ms": .number(Double(event.tMs)),
        ]
        for (key, value) in event.codes { fields[key] = .code(value) }
        for (key, value) in event.numbers { fields[key] = .number(value) }
        for (key, value) in event.flags { fields[key] = .flag(value) }
        return TelemetryRecord(kind: .timelineEvent, at: event.at, fields: fields)
    }

    /// An upper estimate of an event's bytes in an upload: the envelope's share, its id and time, and each field.
    static func estimatedBytes(_ event: Event) -> Int {
        var bytes = 150 + event.name.utf8.count
        for (key, value) in event.codes { bytes += key.utf8.count + value.utf8.count + 16 }
        bytes += event.numbers.reduce(0) { $0 + $1.key.utf8.count + 14 }
        bytes += event.flags.reduce(0) { $0 + $1.key.utf8.count + 9 }
        return bytes
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return max(0, Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000))
    }

    static func day(_ date: Date) -> String {
        let seconds = Int(date.timeIntervalSince1970)
        return String(seconds / 86_400)
    }
}

extension Duration {
    /// Whole milliseconds, for a timeline number.
    public var timelineMs: Double { Double(SessionTimeline.milliseconds(self)) }
}
