public import Foundation
public import CmuxNextCloud
import CryptoKit
import CmuxNextCompat

/// What a joined machine's team may do on this Mac only after the person allows it here (the one-line
/// join's consent gate, contract §5). The join itself grants mesh membership alone; acpmux blocks
/// both surfaces until its consent record grants them, and the app blocks Mac Screen the same way.
public nonisolated enum JoinConsentSurface: String, CaseIterable, Equatable, Sendable {
    /// Other team machines see this screen.
    case screen
    /// Other team machines move the pointer and type here.
    case control
    /// The person's other Macs signed in to this account open workspaces and terminals here
    /// (acpmux's `signedInMachines`, which gates the cmux-tui session circuit). Asked once on this Mac,
    /// at the first New Workspace aimed at it; a sign-in alone grants nothing.
    case signedInMachines
}

/// `acpmux host join --status --json`: the parts This Mac shows. The consent comes from acpmux itself
/// (``JoinConsentRecord``), never from this line.
public nonisolated struct JoinStatus: Equatable, Sendable, Decodable {
    public var credentialPresent: Bool
    public var machineId: String?
    public var teamId: String?
    /// The team's name when the status carries one; else the page shows ``teamId``.
    public var teamName: String?
    /// The machine's name in the team; else the page shows ``machineId``.
    public var name: String?
    public var revoked: Bool
    /// The person who joined this machine (`user_…`, the platform id), as the hub last named them.
    public var userId: String?
    /// The hub answered this read of the credential (its 401 reads as ``revoked``).
    public var hubReachable: Bool
    /// The joined ids of this account's cmux installs on this very Mac, this one's too, as acpmux proves them from its
    /// own records here (never from what a machine says about itself). Empty from an acpmux that does not say.
    public var machineIdsHere: [String]

    public init(credentialPresent: Bool, machineId: String? = nil, teamId: String? = nil, teamName: String? = nil,
                name: String? = nil, revoked: Bool = false, userId: String? = nil, hubReachable: Bool = false,
                machineIdsHere: [String] = []) {
        self.credentialPresent = credentialPresent
        self.machineId = machineId
        self.teamId = teamId
        self.teamName = teamName
        self.name = name
        self.revoked = revoked
        self.userId = userId
        self.hubReachable = hubReachable
        self.machineIdsHere = machineIdsHere
    }

    /// This Mac's own joined id. Nil for a join moved here from another Mac, whose id is that Mac's.
    public var ownMachineID: String? { credentialPresent ? machineId : nil }

    private enum Keys: String, CodingKey { case credentialPresent, machineId, teamId, teamName, name, revoked, userId, hubReachable, machineIdsHere }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        credentialPresent = try c.decodeIfPresent(Bool.self, forKey: .credentialPresent) ?? false
        machineId = try c.decodeIfPresent(String.self, forKey: .machineId)
        teamId = try c.decodeIfPresent(String.self, forKey: .teamId)
        teamName = try c.decodeIfPresent(String.self, forKey: .teamName)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        revoked = try c.decodeIfPresent(Bool.self, forKey: .revoked) ?? false
        userId = try c.decodeIfPresent(String.self, forKey: .userId)
        hubReachable = try c.decodeIfPresent(Bool.self, forKey: .hubReachable) ?? false
        machineIdsHere = try c.decodeIfPresent([String].self, forKey: .machineIdsHere) ?? []
    }

    /// This Mac is joined to `person`'s own account: a credential the hub answered for on this read and did
    /// not revoke, joined by `person` into their personal team (`personalTeam`, the API's
    /// `personalTeamIdFor`), so not a shared team and not another person's. Share This Mac takes it as the
    /// person's yes (cmuxterm-hq remote-screen-share-zero-touch, Z4). The credential is acpmux's and the hub
    /// checks it, so a file an agent writes can't make one.
    public func isOwn(person: String, personalTeam: String) -> Bool {
        credentialPresent && !revoked && hubReachable && !person.isEmpty && userId == person && teamId == personalTeam
    }

    /// ``isOwn(person:personalTeam:)`` for the person signed in to `auth` (its platform user id, the id
    /// acpmux's join names), false when nobody is signed in.
    @MainActor public func isOwn(signedIn auth: CloudAuth?) -> Bool {
        guard let auth, auth.isSignedIn, let person = auth.platformUserID else { return false }
        return isOwn(person: person, personalTeam: Self.personalTeam(user: person))
    }

    /// The person's personal team id (`domains/user.ts::personalTeamIdFor`, as `GitHubConnections.personalTeam`).
    public static func personalTeam(user: String) -> String {
        "team_" + SHA256.hash(data: Data("personal:\(user)".utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    public static func parse(_ data: Data) -> JoinStatus? { try? JSONCoders.decode(JoinStatus.self, from: data) }
}

/// acpmux's consent record (`_acpmux/machine_consent_get`, and `_acpmux/machine_consent_set`'s answer):
/// `{"consent": {"screen": "none"|"granted", "control": …}, "lastRefusal": {…, "surface": …} | null}`.
public nonisolated struct JoinConsentRecord: Equatable, Sendable {
    public var screen: Bool
    public var control: Bool
    /// The surface of the last request acpmux refused with `consent_required`; nil when none.
    public var lastRefusal: JoinConsentSurface?
    /// acpmux's `consentRequired`: this machine is joined, so its surfaces need consent; nil from an
    /// acpmux that does not send it.
    public var consentRequired: Bool?
    /// The person's other Macs signed in to this account may open workspaces here (`signedInMachines`).
    public var signedInMachines: Bool
    /// The machine that asked last, as acpmux recorded it (`lastRefusal.from`, a host the hub lists).
    public var lastRefusalFrom: String?
    /// The last refusal is a `signedInMachines` ask nobody answered since acpmux recorded it: acpmux
    /// records that ask only while this Mac's account has no answer, and any answer (Allow, Not now, a
    /// later Off) comes after it.
    public var signedInMachinesAskOpen: Bool
    /// When acpmux recorded the last refusal, a `signedInMachines` one (its milliseconds); nil otherwise.
    public var lastRefusalAt: Double?
    /// The account this Mac is joined as now (acpmux's `account`), which a `signedInMachines` answer is for; nil when
    /// it is joined to none, or from an acpmux that does not say.
    public var account: String?

    public init(screen: Bool = false, control: Bool = false, lastRefusal: JoinConsentSurface? = nil, consentRequired: Bool? = nil,
                signedInMachines: Bool = false, lastRefusalFrom: String? = nil, signedInMachinesAskOpen: Bool = false,
                lastRefusalAt: Double? = nil, account: String? = nil) {
        self.screen = screen
        self.control = control
        self.lastRefusal = lastRefusal
        self.consentRequired = consentRequired
        self.signedInMachines = signedInMachines
        self.lastRefusalFrom = lastRefusalFrom
        self.signedInMachinesAskOpen = signedInMachinesAskOpen
        self.lastRefusalAt = lastRefusalAt
        self.account = account
    }

    /// The record in a result; nil without a `consent` object. Only the word `granted` is on.
    public static func parse(_ result: [String: Any]) -> JoinConsentRecord? {
        guard let consent = result["consent"] as? [String: Any] else { return nil }
        let refusal = result["lastRefusal"] as? [String: Any]
        let surface = (refusal?["surface"] as? String).flatMap(JoinConsentSurface.init(rawValue:))
        let from = (refusal?["from"] as? String).flatMap(JoinConsentRefusal.plainName)
        // Both times are acpmux's milliseconds: the refusal's a number, the answer's a string.
        let askedAt = (refusal?["at"] as? NSNumber)?.doubleValue
        let answeredAt = (consent["signedInMachinesAnsweredAt"] as? String).flatMap(Double.init)
        let open = surface == .signedInMachines && askedAt.map { asked in answeredAt.map { $0 < asked } ?? true } == true
        return JoinConsentRecord(screen: consent["screen"] as? String == "granted", control: consent["control"] as? String == "granted",
                                 lastRefusal: surface, consentRequired: result["consentRequired"] as? Bool,
                                 signedInMachines: consent["signedInMachines"] as? String == "granted", lastRefusalFrom: from,
                                 signedInMachinesAskOpen: open, lastRefusalAt: surface == .signedInMachines ? askedAt : nil,
                                 account: result["account"] as? String)
    }

    /// Another Mac's `ask` is over: the person answered it (each cmux on this Mac shows it, and acpmux keeps the one
    /// answer), or this Mac is joined as another account than the one asked (SECURITY: its Allow would grant that one).
    func ends(_ ask: JoinConsentRefusal) -> Bool {
        ask.surface == .signedInMachines && (signedInMachines || lastRefusal == .signedInMachines && !signedInMachinesAskOpen || ask.account != account)
    }

    /// This record with `surface` off and its "not joined" gone.
    func narrowed(_ surface: JoinConsentSurface) -> JoinConsentRecord {
        var record = self
        switch surface {
        case .screen: record.screen = false
        case .control: record.control = false
        case .signedInMachines: record.signedInMachines = false
        }
        record.consentRequired = nil
        return record
    }

    public func allows(_ surface: JoinConsentSurface) -> Bool {
        switch surface {
        case .screen: screen
        case .control: control
        case .signedInMachines: signedInMachines
        }
    }
}
