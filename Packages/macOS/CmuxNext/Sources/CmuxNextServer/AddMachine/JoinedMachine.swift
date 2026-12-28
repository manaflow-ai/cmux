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
        machines.compactMap { $0.state == .online ? $0.heartbeatAt?.addingTimeInterval(onlineWindow) : nil }.min()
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
        let number: Double? = if let n = value as? NSNumber, !(value is Bool) { n.doubleValue }
            else if let text = value as? String, !text.isEmpty, text.allSatisfy(\.isNumber) { Double(text) } else { nil }
        if let number { return Date(timeIntervalSince1970: number < 100_000_000_000 ? number : number / 1000) }
        return JoinLine.date(value)
    }

    /// The Machines section's id of a joined machine (its row, its last check in ``MachineHealthStore``).
    public static func healthID(_ id: String) -> String { "joined:\(id)" }

    /// The machine a Machines section row id names for a link verb (`machine.reconnect`): a joined
    /// row's id (`joined:<id>`, ``healthID(_:)``) names the daemon of its `meshPeerId` when it has one;
    /// any other id, and a joined machine with no mesh id or none of `machines`, stays as given.
    public static func linkedMachine(_ id: String, in machines: [JoinedMachine]) -> String {
        guard id.hasPrefix("joined:") else { return id }
        let machineID = String(id.dropFirst("joined:".count))
        return machines.first(where: { $0.id == machineID })?.meshPeerId ?? id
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
    /// The shortest end of an id a row shows.
    nonisolated static let idEndLength = 6

    /// The end of its id, which tells machines of one name apart: six characters, more while another of `ids` ends the same.
    public nonisolated static func idEnd(_ id: String, among ids: [String] = []) -> String {
        var length = idEndLength
        while length < id.count, ids.contains(where: { $0 != id && $0.hasSuffix(id.suffix(length)) }) { length += 1 }
        return "…" + id.suffix(length)
    }

    /// Its name as one plain line (the machine picks it itself), or the end of its id when nothing of it shows.
    public nonisolated var shownName: String { Self.plainName(name) ?? Self.idEnd(id) }

    /// Its name with the end of its id, for a question about this one machine. The name is a text-direction isolate, so a
    /// right-to-left one moves nothing beside it.
    public nonisolated func named(among machines: [JoinedMachine]) -> String {
        let end = Self.idEnd(id, among: Self.liveIDs(machines))
        return Self.plainName(name).map { "\u{2068}\($0)\u{2069} (\(end))" } ?? end
    }

    /// SECURITY: a machine's name as one plain line (``JoinConsentRefusal/plainName(_:)``) that cannot look like an id's
    /// end or cover the text beside it: no "…", "·" or marks like them, no run of dots, at most two accents on a letter.
    nonisolated static func plainName(_ name: String) -> String? {
        guard let line = JoinConsentRefusal.plainName(name) else { return nil }
        var kept = String.UnicodeScalarView(), accents = 0
        for scalar in line.decomposedStringWithCanonicalMapping.unicodeScalars {
            if "…⋯‥·•∙⋅‧".unicodeScalars.contains(scalar) || (scalar == "." && kept.last == ".") { continue }
            accents = accentBlocks.contains { $0.contains(scalar.value) } ? accents + 1 : 0
            if accents <= 2 { kept.append(scalar) }
        }
        return JoinConsentRefusal.plainName(String(kept).precomposedStringWithCanonicalMapping)
    }

    /// The accents any letter can take; other scripts' own vowel and tone signs are not among them.
    private nonisolated static let accentBlocks: [ClosedRange<UInt32>] = [0x300...0x36F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE20...0xFE2F]

    /// Which machine this is, for a row: the end of its id first (the hub's, no machine picks its own), then "On this Mac"
    /// for one of `here` (``JoinStatus/machineIdsHere``), then the host name it reports, labeled and with only
    /// a host name's ASCII characters, so it never reads as cmux's words or another host's. `machines` are the account's: the end differs from every live one.
    public nonisolated func which(among machines: [JoinedMachine], here: [String]) -> String {
        let host = (hostname ?? "").filter { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }.prefix(64)
        return [Self.idEnd(id, among: Self.liveIDs(machines)), here.contains(id) ? AddMachineStrings.onThisMac : nil, host.isEmpty ? nil : AddMachineStrings.host(String(host))]
            .compactMap(\.self).joined(separator: " · ")
    }

    nonisolated static func liveIDs(_ machines: [JoinedMachine]) -> [String] { machines.filter { $0.state != .revoked }.map(\.id) }

    /// Whether it reported a Mac at join.
    public nonisolated var isMac: Bool { ["macos", "darwin"].contains(platform?.lowercased() ?? "") }

    /// Whether New Workspace on its row dials it over the hub (``SignedInMachineDial``): online, any
    /// platform. A Mac signed in on itself answers with its consent card; a Mac or Linux box joined by a
    /// line or a pair code from another device admits on that join (acpmux `session_service.rs`), and one
    /// whose acpmux predates that answers `service.off` (the row's "Update cmux on …").
    public var opensOverHub: Bool { state == .online }

    /// Its route among acpmux's (`_acpmux/machine_routes`' `machines`): the one whose hub `daemonId` is its
    /// `meshPeerId`. Nil: none is, or it has no `meshPeerId`; a host name, which each machine reports itself, picks none.
    public func route(in routes: [[String: Any]]) -> [String: Any]? {
        meshPeerId.flatMap { peer in routes.first { $0["daemonId"] as? String == peer } }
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
        let mac = ["macos", "darwin"].contains(platform?.lowercased() ?? "")
        if reason == "consent_required", !mac {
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
        let live = joined.filter { $0.state != .revoked }
        var found = machineID.flatMap { id in live.first { $0.id == id } }
        if found == nil {
            let key = name.lowercased()
            let named = live.filter { [$0.name, $0.hostname].contains { $0?.lowercased() == key } }
            if named.count == 1 { found = named[0] }
        }
        if let found {
            // Already opened on its route: the server session for it is the way in.
            if let session = joinedByMachine.first(where: { $0.value == found.id })?.key, connected.contains(where: { $0.id == session }) {
                return .connected(session)
            }
            return .joined(found)
        }
        let key = name.lowercased()
        let sessions = connected.filter { $0.name?.lowercased() == key }
        return sessions.count == 1 ? .connected(sessions[0].id) : .unknown
    }
}
