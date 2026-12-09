import CmuxTelemetryUplink
import Foundation

/// The connection ledger: for each Mac link, where every millisecond of foreground time went
/// (docs/OBSERVABILITY.md, "Connection ledger"). A user who says the phone-to-Mac connection is
/// flaky gets an objective answer: was it down while it should have been up, and why.
///
/// Pure: events in, ``Output``s out, no I/O, no timers. Time is `ContinuousClock` instants the caller
/// reads (monotonic: a wall clock jump changes nothing). ``ConnectionLedgerRecorder`` runs it.
///
/// While the app is in front, a link's time is exactly one bucket, so
/// `foreground_ms = up_ms + Σ down_* + Σ excused_*` holds by construction:
///
/// - **up**: the link is connected.
/// - **down**, not connected while it was wanted, split by *why*, first match wins:
///   1. the phone has no network, or the reachability check finds no internet: `excused_phone_network`;
///   2. the Mac is offline (presence, or the hub's verdict): `excused_mac_offline`;
///   3. the hub says the Mac was asleep (a ping gap): `excused_mac_asleep`;
///   4. within ``Rules/graceMs`` (10 s, the incident detector's settle period) of the app coming to the
///      front or the network changing: `excused_grace`;
///   5. internet answers and the cmux service does not: `down_service`;
///   6. a dial failed with a Rust error code: `down_dial_failed`;
///   7. a live link dropped and nothing else explains the stretch: `down_dropped`;
///   8. otherwise `down_unknown`, which is reviewed.
///
/// The excuses are the incident detector's inputs and rules (``ConnectivityIncidentDetector``): the app
/// in front, the phone's network and its changes, the link's phase, drops outside the settle period.
///
/// **Re-judging.** What decides the bucket often arrives after the time it describes: the reachability
/// check takes seconds, the hub's verdict comes later still. A stretch (a run of not-connected time) keeps its
/// time as segments and the evidence as entries; a bucket is chosen only when the window closes, from the
/// segment's facts and the evidence that covers it. A piece of evidence covers backward to the one before
/// it (the first answer covers the whole stretch) and forward until the next. So a late answer moves the
/// stretch's time to the right bucket, as long as its window has not been sent.
public struct ConnectionLedger: Sendable {
    /// Bumped on any change to the rules above, so a recomputed dataset can tell which rule judged a window.
    public static let classifierVersion = 1

    public typealias Instant = ContinuousClock.Instant

    public struct Rules: Sendable, Equatable {
        /// Foreground time per window.
        public var windowMs = 15 * 60_000
        /// The settle period after the app comes to the front or the network changes (the detector's).
        public var graceMs: Int
        /// While a stretch stays down, the reachability check repeats this often (the detector's
        /// `unreachableAfter`), and after it found the phone offline this often (its `recheckAfter`).
        public var recheckWhileDownMs: Int
        public var recheckWhenOfflineMs: Int
        /// A check that has not answered in this long is asked again.
        public var checkTimeoutMs = 30_000
        /// Finished stretches kept in a window for re-judging; older ones are settled early.
        public var keptStretches = 64

        public init(incident: ConnectivityIncidentDetector.Rules = .init()) {
            graceMs = Int(incident.settleAfter * 1000)
            recheckWhileDownMs = Int(incident.unreachableAfter * 1000)
            recheckWhenOfflineMs = Int(incident.recheckAfter * 1000)
        }
    }

    /// The hub's verdict on a Mac that was not connected (PROTOCOL.md "Connectivity incidents").
    public enum Verdict: String, Sendable, Equatable {
        /// It pinged: awake, so the stretch counts against us.
        case awake
        /// No ping in the gap (`mac_asleep`): its socket is half open and presence still says online.
        case asleep
        /// Not connected to the hub (`mac_offline`).
        case offline
        /// It never pinged (`mac_liveness_unknown`): no excuse.
        case unknown
    }

    /// What the phone's path says besides its kind.
    public struct PathFlags: Sendable, Equatable {
        public var constrained = false
        public var expensive = false
        public var vpn = false
        public init(constrained: Bool = false, expensive: Bool = false, vpn: Bool = false) {
            self.constrained = constrained
            self.expensive = expensive
            self.vpn = vpn
        }
    }

    public enum Output: Sendable, Equatable {
        /// A window to send.
        case window(Window)
        /// Check whether the phone reaches the internet and the cmux service, then call
        /// ``reachability(checkID:internet:service:at:)`` with this id. At most one is out at a time.
        case check(id: Int)
    }

    public let rules: Rules
    public private(set) var isActive = false
    public private(set) var hasNetwork = true
    public private(set) var networkKind: String?
    public private(set) var pathFlags = PathFlags()
    /// Developer network simulations (reports name them `relay_only`, `block_udp`).
    public var relayOnly = false
    public var blockUDP = false

    private let epoch: Instant
    private let makeID: @Sendable () -> String
    private var now = 0
    private var graceUntil = 0
    private var links: [String: Link] = [:]
    private var nextStretch = 0
    private var nextCheck = 0
    private var pending: PendingCheck?

    // MARK: Model

    enum Bucket: Int, CaseIterable {
        case up, downService, downDialFailed, downDropped, downUnknown
        case excusedPhoneNetwork, excusedMacAsleep, excusedMacOffline, excusedGrace
    }

    enum Presence: Equatable { case up, trying, macOffline }

    /// What was true of a piece of not-connected time while it passed.
    struct Facts: Equatable {
        var presence: Presence
        var noNetwork: Bool
        var inGrace: Bool
        var dialCode: String?
        var dropped: Bool
    }

    struct Segment {
        var start: Int
        var end: Int
        var facts: Facts
    }

    enum Evidence: Equatable {
        case reach(internet: Bool, service: Bool)
        case mac(Verdict)
    }

    struct Entry {
        var at: Int
        var evidence: Evidence
    }

    /// A run of not-connected time of one link, with what decides how it counts.
    struct Stretch {
        var id: Int
        var segments: [Segment] = []
        var entries: [Entry] = []
        /// The time of the latest entry: segments are never merged across it.
        var barrier = -1
        /// Trying time with a network: the time to usable if the link connects.
        var tryMs = 0
        var dropped: Bool
        var dialCode: String?

        var lastReach: (at: Int, internet: Bool)? {
            for entry in entries.reversed() {
                if case .reach(let internet, _) = entry.evidence { return (entry.at, internet) }
            }
            return nil
        }
    }

    struct Totals {
        var foregroundMs = 0
        var buckets = [Int](repeating: 0, count: Bucket.allCases.count)
        var reconnects = 0
        var drops = 0
        var longestDownMs = 0
        var longestDownCause: Window.DownCause?
        var dialCode: String?
        var ttu = LogHistogram()
    }

    struct Link {
        var id: String
        var presence: Presence
        var transport: String?
        var path: String?
        var everConnected = false
        /// A live link dropped; the stretch that follows is a drop's.
        var dropArmed = false
        /// Time up to which this link's time has been attributed.
        var at: Int
        var open: Stretch?
        var closed: [Stretch] = []
        var totals = Totals()
    }

    struct PendingCheck {
        var id: Int
        var askedAt: Int
        var stretches: Set<Int>
    }

    public init(epoch: Instant, rules: Rules = Rules(), makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }) {
        self.epoch = epoch
        self.rules = rules
        self.makeID = makeID
    }

    /// The Macs with a link session now, sorted.
    public var macIDs: [String] { links.keys.sorted() }

    /// Whether the Mac's link is connected now: the hub's verdict then explains nothing.
    public func isConnected(macID: String) -> Bool { links[macID]?.presence == .up }

    // MARK: Inputs

    /// The app came to the front or left it. Leaving closes every open window.
    public mutating func appActive(_ active: Bool, at instant: Instant) -> [Output] {
        let t = advanceAll(to: instant)
        if active != isActive {
            isActive = active
            if active {
                graceUntil = max(graceUntil, t + rules.graceMs)
                restartStretches()
            } else {
                flushAll()
            }
        }
        return takeClosed()
    }

    /// The phone's network: nil when it has none, else its kind (`wifi`, `cellular`, `other`), as
    /// ``ConnectivityIncidentDetector/network(_:at:changed:)`` takes it.
    public mutating func network(_ kind: String?, at instant: Instant, changed: Bool = true) -> [Output] {
        let t = advanceAll(to: instant)
        let had = hasNetwork
        let previous = networkKind
        hasNetwork = kind != nil
        if let kind { networkKind = kind }
        if ConnectivityIncidentDetector.restartsStretches(hadNetwork: had, previousKind: previous, kind: kind, changed: changed) {
            graceUntil = max(graceUntil, t + rules.graceMs)
            restartStretches()
        }
        return takeClosed()
    }

    /// The path's flags (Low Data Mode, cellular data, a VPN), kept for the windows.
    public mutating func path(_ flags: PathFlags) { pathFlags = flags }

    /// A Mac link's new state, from the same link phases the incident detector reads. `path` is the
    /// connected link's path (`direct`, `turn`, `turnTLS`, `httpsRelay`, `noPath`).
    public mutating func link(macID: String, _ state: ConnectivityIncidentDetector.LinkState, path: String? = nil,
                              at instant: Instant) -> [Output] {
        // A connected link that stays connected (its path or round trip changed) moves no time.
        if case .connected(let transport) = state, var link = links[macID], link.presence == .up {
            link.transport = transport
            if let path { link.path = path }
            links[macID] = link
            return []
        }
        let t = advanceAll(to: instant)
        switch state {
        case .notWanted(.macOffline):
            var link = links[macID] ?? newLink(at: t, presence: .macOffline)
            if link.open == nil { link.open = newStretch(dropped: link.dropArmed) }
            link.presence = .macOffline
            links[macID] = link
        case .notWanted:
            // The link is closed, signed out or no longer used: its window ends here.
            if links[macID] != nil {
                emit(macID)
                links[macID] = nil
            }
        case .trying(let transport, _, _):
            var link = links[macID] ?? newLink(at: t, presence: .trying)
            if link.open == nil { link.open = newStretch(dropped: link.dropArmed) }
            link.presence = .trying
            link.transport = transport
            links[macID] = link
        case .connected(let transport):
            var link = links[macID] ?? newLink(at: t, presence: .up)
            if let stretch = link.open {
                link.totals.ttu.record(Double(stretch.tryMs))
                keep(stretch, in: &link)
                link.open = nil
                if link.everConnected { link.totals.reconnects += 1 }
            }
            link.everConnected = true
            link.presence = .up
            link.dropArmed = false
            link.transport = transport
            if let path { link.path = path }
            links[macID] = link
        }
        return takeClosed()
    }

    /// A live link to the Mac dropped (its stream ended or a probe went unanswered). Counts as a drop
    /// only with the app in front, a network, and outside the settle period: the detector's rule
    /// (links left from before are expected to die then).
    public mutating func dropped(macID: String, at instant: Instant) -> [Output] {
        let t = advanceAll(to: instant)
        if var link = links[macID] {
            if isActive, hasNetwork, t >= graceUntil { link.totals.drops += 1 }
            link.dropArmed = true
            links[macID] = link
        }
        return takeClosed()
    }

    /// A dial failed with the Rust link's error code (a safe code: one short snake_case word).
    public mutating func dialFailed(macID: String, code: String, at instant: Instant) -> [Output] {
        advanceAll(to: instant)
        if var link = links[macID] {
            link.open?.dialCode = code
            link.totals.dialCode = code
            links[macID] = link
        }
        return takeClosed()
    }

    /// What the check asked for by ``Output/check(id:)`` found: it covers the stretches that were down
    /// when it was asked, back to their start, and the ones down now, forward until the next answer.
    public mutating func reachability(checkID: Int, internet: Bool, service: Bool, at instant: Instant) -> [Output] {
        let t = advanceAll(to: instant)
        if let asked = pending, asked.id == checkID {
            pending = nil
            let entry = Entry(at: t, evidence: .reach(internet: internet, service: service))
            for macID in links.keys {
                guard var link = links[macID] else { continue }
                link.open?.add(entry)
                for index in link.closed.indices where asked.stretches.contains(link.closed[index].id) {
                    link.closed[index].add(entry)
                }
                links[macID] = link
            }
        }
        return takeClosed()
    }

    /// The hub's verdict on the Mac's last stretch, which may arrive long after it (a report delivered
    /// late is judged as it was). It moves that stretch's time, if its window has not been sent.
    public mutating func macLiveness(macID: String, verdict: Verdict, at instant: Instant) -> [Output] {
        let t = advanceAll(to: instant)
        if var link = links[macID] {
            let entry = Entry(at: t, evidence: .mac(verdict))
            if link.open != nil {
                link.open?.add(entry)
            } else if !link.closed.isEmpty {
                link.closed[link.closed.count - 1].add(entry)
            }
            links[macID] = link
        }
        return takeClosed()
    }

    /// Time passed (the foreground tick): windows that reached their length close, and a stretch that
    /// has been down past the settle period asks for the reachability check.
    public mutating func tick(at instant: Instant) -> [Output] {
        let t = advanceAll(to: instant)
        return takeClosed() + wantedCheck(at: t)
    }

    /// Every window closes and every link session ends (sign-out, the coordinator stopping).
    public mutating func stop(at instant: Instant) -> [Output] {
        advanceAll(to: instant)
        isActive = false
        flushAll()
        links = [:]
        pending = nil
        return takeClosed()
    }

    // MARK: Reading

    /// What the Mac's open window holds now (tests, diagnostics): not sent, not reset.
    public func openWindow(macID: String) -> Window? {
        var copy = self
        guard copy.links[macID] != nil else { return nil }
        copy.emit(macID)
        for case .window(let window) in copy.closedWindows { return window }
        return nil
    }

    // MARK: Time

    private func milliseconds(_ instant: Instant) -> Int {
        let parts = (instant - epoch).components
        return max(0, Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000))
    }

    /// Moves the ledger's time to `instant` (never back) and attributes every link's time up to it.
    @discardableResult
    private mutating func advanceAll(to instant: Instant) -> Int {
        let t = max(now, milliseconds(instant))
        for macID in links.keys.sorted() { advance(macID, to: t) }
        now = t
        return t
    }

    /// Attributes the link's time from where it was last seen to `t`, in pieces: a piece never crosses
    /// the end of the settle period or of the window, so each has one set of facts and one window.
    private mutating func advance(_ macID: String, to t: Int) {
        guard var link = links[macID] else { return }
        defer { links[macID] = link }
        guard isActive else {
            link.at = t
            return
        }
        var cursor = link.at
        while cursor < t {
            var end = t
            if graceUntil > cursor, graceUntil < end { end = graceUntil }
            end = min(end, cursor + (rules.windowMs - link.totals.foregroundMs))
            let length = end - cursor
            link.totals.foregroundMs += length
            if link.presence == .up {
                link.totals.buckets[Bucket.up.rawValue] += length
            } else if var stretch = link.open {
                let facts = Facts(presence: link.presence, noNetwork: !hasNetwork, inGrace: cursor < graceUntil,
                                  dialCode: stretch.dialCode, dropped: stretch.dropped)
                stretch.append(Segment(start: cursor, end: end, facts: facts))
                if link.presence == .trying, hasNetwork { stretch.tryMs += length }
                link.open = stretch
            }
            cursor = end
            if link.totals.foregroundMs >= rules.windowMs {
                // The window closes here; the caller gets it with the input's outputs (`takeClosed`).
                links[macID] = link
                emit(macID)
                link = links[macID] ?? link
            }
        }
        link.at = t
    }

    /// Windows that closed while time advanced, handed out with the input's outputs.
    private var closedWindows: [Output] = []

    private mutating func takeClosed() -> [Output] {
        defer { closedWindows = [] }
        return closedWindows
    }

    // MARK: Stretches

    private mutating func newLink(at t: Int, presence: Presence) -> Link {
        Link(id: makeID(), presence: presence, at: t)
    }

    private mutating func newStretch(dropped: Bool) -> Stretch {
        nextStretch += 1
        return Stretch(id: nextStretch, dropped: dropped)
    }

    /// Keeps a finished stretch for re-judging until its window closes; past ``Rules/keptStretches`` the
    /// oldest is settled now, with the evidence it has.
    private func keep(_ stretch: Stretch, in link: inout Link) {
        link.closed.append(stretch)
        if link.closed.count > rules.keptStretches {
            var oldest = link.closed.removeFirst()
            Self.fold(&oldest, into: &link.totals)
        }
    }

    /// The app came to the front or the network changed: links redial onto it, so every stretch starts
    /// again (its evidence was about the time before).
    private mutating func restartStretches() {
        for macID in links.keys.sorted() {
            guard var link = links[macID], let old = link.open else { continue }
            keep(old, in: &link)
            link.open = newStretch(dropped: false)
            links[macID] = link
        }
    }

    // MARK: Windows

    /// Closes every window (the app left the front).
    private mutating func flushAll() {
        for macID in links.keys.sorted() { emit(macID) }
    }

    /// Closes the Mac's window: settles every stretch into its totals, queues the window, and starts
    /// the next one (a stretch still open goes on, with its evidence).
    private mutating func emit(_ macID: String) {
        guard var link = links[macID] else { return }
        for index in link.closed.indices { Self.fold(&link.closed[index], into: &link.totals) }
        if var open = link.open {
            Self.fold(&open, into: &link.totals)
            link.open = open
        }
        if link.totals.foregroundMs > 0 {
            closedWindows.append(.window(Window(link: link, ledger: self)))
        }
        link.closed = []
        link.totals = Totals()
        link.totals.dialCode = link.open?.dialCode
        links[macID] = link
    }

    /// Settles a stretch's segments into the window's buckets, by the facts and the evidence now.
    private static func fold(_ stretch: inout Stretch, into totals: inout Totals) {
        var byCause = [Int](repeating: 0, count: 4)
        for segment in stretch.segments {
            let bucket = classify(segment, stretch.entries)
            let length = segment.end - segment.start
            totals.buckets[bucket.rawValue] += length
            switch bucket {
            case .downService: byCause[0] += length
            case .downDialFailed: byCause[1] += length
            case .downDropped: byCause[2] += length
            case .downUnknown: byCause[3] += length
            default: break
            }
        }
        stretch.segments = []
        let down = byCause.reduce(0, +)
        if down > totals.longestDownMs {
            totals.longestDownMs = down
            let causes: [Window.DownCause] = [.service, .dialFailed, .dropped, .unknown]
            totals.longestDownCause = causes[byCause.firstIndex(of: byCause.max() ?? 0) ?? 3]
        }
    }

    /// The bucket for a piece of not-connected time: the rules in the type's documentation.
    static func classify(_ segment: Segment, _ entries: [Entry]) -> Bucket {
        let facts = segment.facts
        if facts.noNetwork { return .excusedPhoneNetwork }
        if facts.presence == .macOffline { return .excusedMacOffline }
        // The answer that covers the segment: the first at or after its end (it looks back to the one
        // before it), else the last one (it holds until the next).
        var reach: (internet: Bool, service: Bool)?
        var mac: Verdict?
        var reachSettled = false
        var macSettled = false
        for entry in entries {
            switch entry.evidence {
            case .reach(let internet, let service):
                if !reachSettled { reach = (internet, service); reachSettled = entry.at >= segment.end }
            case .mac(let verdict):
                if !macSettled { mac = verdict; macSettled = entry.at >= segment.end }
            }
        }
        return decide(facts, reach: reach, mac: mac)
    }

    private static func decide(_ facts: Facts, reach: (internet: Bool, service: Bool)?, mac: Verdict?) -> Bucket {
        if reach?.internet == false { return .excusedPhoneNetwork }
        if mac == .offline { return .excusedMacOffline }
        if mac == .asleep { return .excusedMacAsleep }
        if facts.inGrace { return .excusedGrace }
        if reach?.service == false { return .downService }
        if facts.dialCode != nil { return .downDialFailed }
        if facts.dropped { return .downDropped }
        return .downUnknown
    }

    // MARK: The reachability check

    /// Asks for a check when a link has been trying, with a network, past the settle period, and the
    /// last answer for its stretch is missing or old. One at a time, for every link.
    private mutating func wantedCheck(at t: Int) -> [Output] {
        guard isActive, hasNetwork, t >= graceUntil else { return [] }
        if let pending, t - pending.askedAt < rules.checkTimeoutMs { return [] }
        var asked = Set<Int>()
        var due = false
        for link in links.values {
            guard link.presence == .trying, let stretch = link.open, stretch.tryMs >= rules.graceMs else { continue }
            asked.insert(stretch.id)
            if let last = stretch.lastReach {
                let wait = last.internet ? rules.recheckWhileDownMs : rules.recheckWhenOfflineMs
                if t - last.at >= wait { due = true }
            } else {
                due = true
            }
        }
        guard due else { return [] }
        nextCheck += 1
        // The finished stretches of this window that were down at the ask are covered too.
        for link in links.values { for stretch in link.closed { asked.insert(stretch.id) } }
        pending = PendingCheck(id: nextCheck, askedAt: t, stretches: asked)
        return [.check(id: nextCheck)]
    }
}

extension ConnectionLedger.Stretch {
    mutating func append(_ segment: ConnectionLedger.Segment) {
        if var last = segments.last, last.end == segment.start, last.facts == segment.facts, barrier != segment.start {
            last.end = segment.end
            segments[segments.count - 1] = last
        } else {
            segments.append(segment)
        }
    }

    mutating func add(_ entry: ConnectionLedger.Entry) {
        entries.append(entry)
        barrier = entry.at
    }
}
