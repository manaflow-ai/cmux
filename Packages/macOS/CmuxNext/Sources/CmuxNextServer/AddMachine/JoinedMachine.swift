public import CmuxNextSettings
public import Foundation

/// A machine that joined the team with a one-line join token: one `kind: "joined"` row of
/// `cmux machine list --json` (the platform's `GET /v1/machines/credentials`, merged by the CLI).
/// Every field but the id and name is optional, so an older or newer CLI still lists the row.
public nonisolated struct JoinedMachine: Identifiable, Hashable, Sendable {
    public nonisolated enum State: String, Hashable, Sendable {
        /// Its last heartbeat is within ``JoinedMachine/onlineWindow`` (the hub's 30 s row TTL).
        case online
        case offline
        /// Its credential was revoked: it left the mesh.
        case revoked
    }

    /// The platform's machine id (`machineId`).
    public let id: String
    public let name: String
    public let state: State
    /// The last heartbeat the platform saw (RFC 3339 as sent; shown only, never compared here).
    public let lastHeartbeat: String?
    /// `macos` or `linux`, as reported at redeem.
    public let platform: String?
    public let hostname: String?
    /// The joined daemon's mesh id (the app's machine list keys a connected daemon on it).
    public let meshPeerId: String?
    /// The join token it was redeemed from (not a secret): Add Device's card flips to joined on it.
    public let joinTokenId: String?
    /// Who made the line it joined with.
    public let mintedBy: String?
    /// ``lastHeartbeat`` read as a time (nil when unreadable): an online row turns offline
    /// ``onlineWindow`` after it (``aged(now:)``).
    public let heartbeatAt: Date?

    public init(id: String, name: String, state: State, lastHeartbeat: String? = nil, platform: String? = nil, hostname: String? = nil,
                meshPeerId: String? = nil, joinTokenId: String? = nil, mintedBy: String? = nil, heartbeatAt: Date? = nil) {
        self.id = id
        self.name = name
        self.state = state
        self.lastHeartbeat = lastHeartbeat
        self.platform = platform
        self.hostname = hostname
        self.meshPeerId = meshPeerId
        self.joinTokenId = joinTokenId
        self.mintedBy = mintedBy
        self.heartbeatAt = heartbeatAt
    }

    /// The row at `now`: an online row whose heartbeat is older than ``onlineWindow`` is offline;
    /// every other row is unchanged (revoked stays revoked, and offline never turns online without a read).
    public func aged(now: Date) -> JoinedMachine {
        guard state == .online, let heartbeatAt, now.timeIntervalSince(heartbeatAt) > Self.onlineWindow else { return self }
        return JoinedMachine(id: id, name: name, state: .offline, lastHeartbeat: lastHeartbeat, platform: platform, hostname: hostname,
                             meshPeerId: meshPeerId, joinTokenId: joinTokenId, mintedBy: mintedBy, heartbeatAt: heartbeatAt)
    }

    /// When the first online row of `machines` goes stale (its heartbeat plus ``onlineWindow``); nil
    /// when no online row has a readable heartbeat (nothing can age).
    public static func nextExpiry(_ machines: [JoinedMachine]) -> Date? {
        var earliest: Date?
        for machine in machines where machine.state == .online {
            guard let at = machine.heartbeatAt else { continue }
            let expiry = at.addingTimeInterval(onlineWindow)
            if let current = earliest {
                if expiry < current { earliest = expiry }
            } else {
                earliest = expiry
            }
        }
        return earliest
    }

    /// How fresh a heartbeat must be for the machine to show online: the hub's address-book row TTL
    /// (cmux-platform `src/server/mesh/Core.ts`, 30 s; the daemon heartbeats every third of it, and
    /// the platform stamps the heartbeat at most every 10 s). The platform's list also says `online`
    /// itself, which the CLI's row `state` follows.
    public static let onlineWindow: TimeInterval = 30

    /// Its state from its own heartbeat at `now`: revoked first (the platform's `revoked`, or the CLI's
    /// `state: "revoked"`, which keeps the last heartbeat); then online when `heartbeat` is within
    /// ``onlineWindow`` (a clock a little ahead counts as now); with no readable heartbeat, the CLI's word.
    static func state(revoked: Bool, heartbeat: Date?, listed: State?, now: Date) -> State {
        if revoked || listed == .revoked { return .revoked }
        guard let heartbeat else { return listed ?? .offline }
        return now.timeIntervalSince(heartbeat) <= onlineWindow ? .online : .offline
    }

    /// A heartbeat as the platform sends it: RFC 3339 text, or an epoch number (seconds below 1e11,
    /// else milliseconds, the CLI's own `epoch_ms` rule), as a number or a digits-only string.
    static func heartbeat(_ value: Any?) -> Date? {
        if let n = value as? NSNumber, !(value is Bool) {
            let number = n.doubleValue
            return Date(timeIntervalSince1970: number < 100_000_000_000 ? number : number / 1000)
        }
        if let text = value as? String, !text.isEmpty {
            let utf8 = text.utf8
            var allASCII = true
            var allDigits = true
            var acc: UInt64 = 0
            let canAccumulate = utf8.count <= 18
            for b in utf8 {
                if b >= 0x80 { allASCII = false; break }
                if b < 0x30 || b > 0x39 { allDigits = false; break }
                if canAccumulate { acc = acc &* 10 &+ UInt64(b &- 0x30) }
            }
            if allASCII {
                if allDigits {
                    let number = canAccumulate ? Double(acc) : Double(text)
                    if let number { return Date(timeIntervalSince1970: number < 100_000_000_000 ? number : number / 1000) }
                }
            } else if text.allSatisfy(\.isNumber), let number = Double(text) {
                return Date(timeIntervalSince1970: number < 100_000_000_000 ? number : number / 1000)
            }
        }
        return JoinLine.date(value)
    }

    /// The Machines section's id of a joined machine (its row, its last check in ``MachineHealthStore``).
    public static func healthID(_ id: String) -> String { "joined:\(id)" }

    /// The machine a Machines section row id names for a link verb (`machine.reconnect`): a joined
    /// row's id (`joined:<id>`, ``healthID(_:)``) names the daemon of its `meshPeerId` when it has one;
    /// any other id, and a joined machine with no mesh id or none of `machines`, stays as given.
    public static func linkedMachine(_ id: String, in machines: [JoinedMachine]) -> String {
        let utf8 = id.utf8
        guard utf8.starts(with: "joined:".utf8) else { return id }
        let tail = utf8[utf8.index(utf8.startIndex, offsetBy: 7)...]
        for machine in machines where machine.id.utf8.elementsEqual(tail) {
            return machine.meshPeerId ?? id
        }
        return id
    }

    /// The joined rows of `cmux machine list --json` (a JSON array of rows of every kind); nil when
    /// the output is not that array. Rows of other kinds, and joined rows with no id, are skipped.
    /// Each row's state is read from its heartbeat at `now` (``state(revoked:heartbeat:listed:now:)``).
    public static func list(from data: Data, now: Date = Date()) -> [JoinedMachine]? {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        return rows.compactMap { JoinedMachine(row: $0, now: now) }
    }

    init?(row: [String: Any], now: Date = Date()) {
        guard row["kind"] as? String == "joined" else { return nil }
        let text = { (key: String) -> String? in (row[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        guard let id = text("id") ?? text("machineId") else { return nil }
        let revoked = row["revoked"] as? Bool == true
        let heartbeat = Self.heartbeat(row["lastHeartbeat"])
        let state = Self.state(revoked: revoked, heartbeat: heartbeat, listed: text("state").flatMap(State.init(rawValue:)), now: now)
        let shownHeartbeat = text("lastHeartbeat") ?? (row["lastHeartbeat"] as? NSNumber).map { "\($0)" }
        self.init(id: id, name: text("name") ?? text("label") ?? text("hostname") ?? id, state: state, lastHeartbeat: shownHeartbeat,
                  platform: text("platform"), hostname: text("hostname"), meshPeerId: text("meshPeerId"),
                  joinTokenId: text("joinTokenId"), mintedBy: text("mintedBy"), heartbeatAt: heartbeat)
    }
}

extension JoinedMachine {
    /// Whether it reported a Mac at join.
    public var isMac: Bool { isMacPlatform(platform) }

    /// Whether New Workspace on its row dials it over the hub (``SignedInMachineDial``): online, any
    /// platform. A Mac signed in on itself answers with its consent card; a Mac or Linux box joined by a
    /// line or a pair code from another device admits on that join (acpmux `session_service.rs`), and one
    /// whose acpmux predates that answers `service.off` (the row's "Update cmux on …").
    public var opensOverHub: Bool { state == .online }

    /// Its route among acpmux's (`_acpmux/machine_routes`' `machines`): the one whose hub `daemonId` is
    /// its `meshPeerId`; with no `meshPeerId`, the only one whose host is its host name or name. Nil: none,
    /// a `meshPeerId` acpmux doesn't list (never another Mac of the same name), or two that name the same host.
    public func route(in routes: [[String: Any]]) -> [String: Any]? {
        if let peer = meshPeerId { return routes.first { $0["daemonId"] as? String == peer } }
        var matched: [String: Any]?
        for route in routes {
            guard let host = route["host"] as? String else { continue }
            let hit = (hostname.map { equalsCaseInsensitive(host, $0) } ?? false) || equalsCaseInsensitive(host, name)
            if hit {
                if matched != nil { return nil }
                matched = route
            }
        }
        return matched
    }
}

/// Where New Workspace on a joined Mac reached through the hub stands (``SignedInMachineDial/open(_:)``).
public nonisolated enum JoinedDialAnswer: Equatable, Sendable {
    /// The other Mac allowed it, and the workspace opened there.
    case opened
    /// Its person hasn't answered: that Mac recorded the ask and shows its consent card.
    case consentRequired
    /// Its person said Not now (or turned the switch off): nothing asks again until a click.
    case consentDeclined
    /// It can't be reached: acpmux's reason (`service.unknown`, `machine.unlisted`, `carrier.off`) or this app's.
    case unavailable(String)

    /// The answer to a probe acpmux refused with `reason` (its `error.data.reason`).
    public init(refusal reason: String?) {
        switch reason {
        case "consent_required": self = .consentRequired
        case "consent_declined": self = .consentDeclined
        default: self = .unavailable(reason ?? "machine.unreachable")
        }
    }

    /// As ``init(refusal:)``, for a machine that reported `platform` at join. Only a Mac has the consent
    /// card that answers `consent_required`; a Linux box whose acpmux still asks predates its join counting
    /// as the consent (#51683), so it reads as `service.outdated`: the row's "Update cmux on …".
    public init(refusal reason: String?, platform: String?) {
        if reason == "consent_required", !isMacPlatform(platform) {
            self = .unavailable(Self.outdated)
        } else {
            self.init(refusal: reason)
        }
    }

    /// The reason a machine that cannot answer the ask gives (the page's update phase).
    public static let outdated = "service.outdated"

    /// The page's form: `{state, reason?}`.
    public var json: JSONValue {
        switch self {
        case .opened: ["state": "opened"]
        case .consentRequired: ["state": "consent_required"]
        case .consentDeclined: ["state": "consent_declined"]
        case .unavailable(let reason): ["state": "unavailable", "reason": .string(reason)]
        }
    }
}

/// Which of the person's machines a screen they are viewing is (More › Open Terminal on NAME in a Screen
/// Sharing tab): its hub record names the physical machine (`machineId`) and a name; the app reaches a
/// machine as a connected session (Cloud, SSH, a server) or a joined machine dialed over the hub.
public nonisolated enum ViewedMachine: Equatable, Sendable {
    /// A machine session the app has connected: its machine id in the registry.
    case connected(String)
    /// A joined machine, opened over its hub route (``SignedInMachineDial``).
    case joined(JoinedMachine)
    /// None of them, or more than one by name: nothing is guessed.
    case unknown

    /// The machine of a viewed screen: the joined machine whose id is the record's `machineId`, then a
    /// connected session already showing that joined machine, then the one connected session or joined
    /// machine of that name (case-insensitive). Two of a name match nothing.
    public static func match(name: String, machineID: String?, joined: [JoinedMachine],
                             connected: [(id: String, name: String?)], joinedByMachine: [String: String] = [:]) -> ViewedMachine {
        var foundByID: JoinedMachine?
        var foundByName: JoinedMachine?
        var nameMatches = 0
        for machine in joined where machine.state != .revoked {
            if let machineID, foundByID == nil, machine.id == machineID {
                foundByID = machine
                break
            }
            if nameMatches < 2 {
                if equalsCaseInsensitive(machine.name, name) || (machine.hostname.map { equalsCaseInsensitive($0, name) } ?? false) {
                    nameMatches += 1
                    foundByName = nameMatches == 1 ? machine : nil
                }
            }
        }
        if let found = foundByID ?? foundByName {
            // Already opened on its route: the server session for it is the way in.
            if let session = joinedByMachine.first(where: { $0.value == found.id })?.key, connected.contains(where: { $0.id == session }) {
                return .connected(session)
            }
            return .joined(found)
        }
        var matchedSession: String?
        for session in connected {
            guard let sessionName = session.name, equalsCaseInsensitive(sessionName, name) else { continue }
            if matchedSession != nil { return .unknown }
            matchedSession = session.id
        }
        return matchedSession.map(ViewedMachine.connected) ?? .unknown
    }
}

private nonisolated func isMacPlatform(_ platform: String?) -> Bool {
    guard let platform else { return false }
    let utf8 = platform.utf8
    if utf8.count == 5 {
        return asciiEqualsLower(utf8, "macos")
    }
    if utf8.count == 6 {
        return asciiEqualsLower(utf8, "darwin")
    }
    return false
}

private nonisolated func asciiEqualsLower(_ utf8: String.UTF8View, _ lower: StaticString) -> Bool {
    lower.withUTF8Buffer { target in
        guard utf8.count == target.count else { return false }
        var idx = utf8.startIndex
        for t in target {
            let b = utf8[idx]
            if ((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b) != t { return false }
            idx = utf8.index(after: idx)
        }
        return true
    }
}

private nonisolated func equalsCaseInsensitive(_ a: String, _ b: String) -> Bool {
    let ua = a.utf8, ub = b.utf8
    guard ua.count == ub.count else {
        for byte in ua where byte >= 0x80 { return a.lowercased() == b.lowercased() }
        for byte in ub where byte >= 0x80 { return a.lowercased() == b.lowercased() }
        return false
    }
    var ia = ua.startIndex, ib = ub.startIndex
    while ia < ua.endIndex {
        let ba = ua[ia], bb = ub[ib]
        if ba >= 0x80 || bb >= 0x80 { return a.lowercased() == b.lowercased() }
        let fa = (ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba
        let fb = (bb >= 0x41 && bb <= 0x5A) ? (bb | 0x20) : bb
        if fa != fb { return false }
        ia = ua.index(after: ia)
        ib = ub.index(after: ib)
    }
    return true
}
