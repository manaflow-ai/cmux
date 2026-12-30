public import Foundation
import CmuxNextCompat

/// A host's pending request from a viewer (`session.request`).
public struct SessionRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var viewerId: String
    public var viewerName: String
    public var viewerKeyFingerprint: String?
    public var scope: SessionScope

    public init(id: String, viewerId: String, viewerName: String, viewerKeyFingerprint: String? = nil, scope: SessionScope) {
        self.id = id; self.viewerId = viewerId; self.viewerName = viewerName
        self.viewerKeyFingerprint = viewerKeyFingerprint; self.scope = scope
    }

    enum CodingKeys: String, CodingKey { case id, viewerId, viewerName, viewerKeyFingerprint, scope }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        viewerId = try c.decode(String.self, forKey: .viewerId)
        viewerName = c.lenient(String.self, .viewerName) ?? ""
        viewerKeyFingerprint = c.lenient(String.self, .viewerKeyFingerprint)
        scope = c.lenient(SessionScope.self, .scope) ?? .view
    }
}

/// An approved session's admission (`session.ticket`): open `signalURL?ticket=`
/// with the device headers and signal to `peer` (TicketSignaling in CmuxVNCWebRTC).
public struct SessionTicket: Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable, Equatable {
        case viewer, host
    }

    public struct Peer: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        /// base64 X9.63: the key the peer's `fpSig` must verify with.
        public var signingKey: String

        public init(id: String, name: String, signingKey: String) {
            self.id = id; self.name = name; self.signingKey = signingKey
        }
    }

    public var sessionId: String
    /// The compact JWS the Session DO admits once.
    public var ticket: String
    public var signalURL: URL
    /// The cmux relay's credentials (paid plan), else empty; the app adds the user's relays.
    public var ice: [DeviceHubICEServer]
    public var peer: Peer
    public var role: Role
    public var scope: SessionScope
    /// Whose devices the session joins, as the hub authenticated them (PROTOCOL.md): `user` is one account,
    /// both devices signed in to it. Nil from a hub that does not say, which counts as not shown to be own.
    public var ownerKind: String?
    /// Who serves a host ticket on this Mac, as the acpmux daemon's share host relays it
    /// (``servedByDaemon`` or `"app"`); nil from the hub itself or an older relay (the app serves).
    /// A string, so a value this build does not know never drops the ticket.
    public var servedBy: String?
    /// A viewer ticket this device did not ask for: the hub pushed it (a share moved to this
    /// device, or a host that pushed its screen here). False from a hub that does not say.
    public var pushed: Bool
    /// The session this one replaced (a share that moved), else nil.
    public var movedFrom: String?

    /// `servedBy` of a ticket the acpmux daemon serves: the app neither serves nor ends it.
    public static let servedByDaemon = "daemon"

    public init(sessionId: String, ticket: String, signalURL: URL, ice: [DeviceHubICEServer], peer: Peer, role: Role, scope: SessionScope,
                ownerKind: String? = nil, servedBy: String? = nil, pushed: Bool = false, movedFrom: String? = nil) {
        self.sessionId = sessionId; self.ticket = ticket; self.signalURL = signalURL; self.ice = ice
        self.peer = peer; self.role = role; self.scope = scope; self.ownerKind = ownerKind; self.servedBy = servedBy
        self.pushed = pushed; self.movedFrom = movedFrom
    }

    enum CodingKeys: String, CodingKey { case sessionId, ticket, signalURL, ice, peer, role, scope, ownerKind, servedBy, pushed, movedFrom }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        ticket = try c.decode(String.self, forKey: .ticket)
        signalURL = try c.decode(URL.self, forKey: .signalURL)
        ice = try c.decode([DeviceHubICEServer].self, forKey: .ice)
        peer = try c.decode(Peer.self, forKey: .peer)
        role = try c.decode(Role.self, forKey: .role)
        scope = try c.decode(SessionScope.self, forKey: .scope)
        ownerKind = try c.decodeIfPresent(String.self, forKey: .ownerKind)
        servedBy = try c.decodeIfPresent(String.self, forKey: .servedBy)
        // Newer hub fields: absent (an older hub) or malformed reads as an ordinary ticket.
        pushed = c.flag(.pushed)
        movedFrom = c.lenient(String.self, .movedFrom)
    }

    /// The hub says both devices are signed in to one account: the person reaching their own machine.
    /// Read from the hub's own push, never from anything the viewer sends.
    public var isOwnAccount: Bool { ownerKind == "user" }

    /// The acpmux daemon serves this ticket (the daemon decides who serves, once per ticket).
    public var isServedByDaemon: Bool { servedBy == Self.servedByDaemon }

    /// `signalURL` with `?ticket=<jws>`, the URL the device opens.
    public var signalSocketURL: URL {
        var components = URLComponents(url: signalURL, resolvingAgainstBaseURL: true) ?? URLComponents()
        let query = (components.queryItems ?? []) + [URLQueryItem(name: "ticket", value: ticket)]
        components.queryItems = query
        return components.url ?? signalURL
    }
}

/// One server → device message on the User DO socket (PROTOCOL.md, WebSocket: User DO).
public enum DeviceHubPush: Sendable, Equatable {
    case devicesChanged
    case permissionsChanged(hostID: String?)
    case relaysChanged
    /// The account's settings changed (`GET /v1/settings` again): "My agents can turn screen
    /// sharing and control on my machines".
    case settingsChanged
    /// To the host: a viewer asks.
    case sessionRequest(SessionRequest)
    /// To both devices: the session is approved; signal with this.
    case sessionTicket(SessionTicket)
    /// To the viewer.
    case sessionDenied(sessionID: String)
    /// To both: end at once.
    case sessionRevoked(sessionID: String, reason: String?)
    /// `movedTo`: with reason `moved`, the session that replaced this one (the share moved), else nil.
    case sessionEnded(sessionID: String, reason: String?, movedTo: String? = nil)
    case pong
    /// A type this build does not know.
    case unknown(String)

    /// Decodes one text frame; nil when it is not a JSON message with a type.
    public init?(text: String) {
        switch Self.fastParseFlatPush(text) {
        case let .parsed(push):
            self = push
            return
        case .invalid:
            return nil
        case .sessionRequest:
            guard let data = text.data(using: .utf8),
                  let request = try? JSONCoders.decode(RequestMessage.self, from: data) else { return nil }
            self = .sessionRequest(request.session)
            return
        case .sessionTicket:
            guard let data = text.data(using: .utf8),
                  let ticket = try? JSONCoders.decode(SessionTicket.self, from: data) else { return nil }
            self = .sessionTicket(ticket)
            return
        case .fallback:
            break
        }
        guard let data = text.data(using: .utf8), let envelope = try? JSONCoders.decode(Envelope.self, from: data) else { return nil }
        switch envelope.type {
        case "devices.changed": self = .devicesChanged
        case "permissions.changed": self = .permissionsChanged(hostID: envelope.hostId)
        case "relays.changed": self = .relaysChanged
        case "settings.changed": self = .settingsChanged
        case "session.request":
            guard let request = try? JSONCoders.decode(RequestMessage.self, from: data) else { return nil }
            self = .sessionRequest(request.session)
        case "session.ticket":
            guard let ticket = try? JSONCoders.decode(SessionTicket.self, from: data) else { return nil }
            self = .sessionTicket(ticket)
        case "session.denied":
            guard let id = envelope.sessionId else { return nil }
            self = .sessionDenied(sessionID: id)
        case "session.revoked":
            guard let id = envelope.sessionId else { return nil }
            // `approve_failed:<step>` keeps the hub's step with its reason (MacScreenEndReason reads the prefix).
            let reason = envelope.step.flatMap { step in envelope.reason.map { "\($0):\(step)" } } ?? envelope.reason
            self = .sessionRevoked(sessionID: id, reason: reason)
        case "session.ended":
            guard let id = envelope.sessionId else { return nil }
            self = .sessionEnded(sessionID: id, reason: envelope.reason, movedTo: envelope.movedTo)
        case "pong": self = .pong
        default: self = .unknown(envelope.type)
        }
    }

    private enum FastPushResult {
        case parsed(DeviceHubPush)
        case invalid
        case sessionRequest
        case sessionTicket
        case fallback
    }

    /// Direct UTF-8 flat JSON object scanner for push frames without backslash escapes.
    /// Avoids `Data` + `JSONDecoder` on flat control frames and skips the duplicate `Envelope` decode on nested tickets/requests.
    private static func fastParseFlatPush(_ text: String) -> FastPushResult {
        var copy = text
        return copy.withUTF8 { buf in
            let n = buf.count
            var i = 0
            @inline(__always) func skipWS() {
                while i < n {
                    let c = buf[i]
                    if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D { i += 1 } else { break }
                }
            }
            func scanUnescapedString() -> Range<Int>? {
                guard i < n && buf[i] == 0x22 else { return nil }
                i += 1
                let start = i
                while i < n {
                    let c = buf[i]
                    if c == 0x22 { let end = i; i += 1; return start..<end }
                    if c == 0x5C || c < 0x20 { return nil } // escape or unescaped control -> fallback
                    i += 1
                }
                return nil
            }
            func skipSimpleValue() -> Bool {
                guard i < n else { return false }
                let c = buf[i]
                if c == 0x22 { return scanUnescapedString() != nil }
                if c == 0x74 { // true
                    guard i + 4 <= n, buf[i + 1] == 0x72, buf[i + 2] == 0x75, buf[i + 3] == 0x65 else { return false }
                    i += 4; return true
                }
                if c == 0x66 { // false
                    guard i + 5 <= n, buf[i + 1] == 0x61, buf[i + 2] == 0x6C, buf[i + 3] == 0x73, buf[i + 4] == 0x65 else { return false }
                    i += 5; return true
                }
                if c == 0x6E { // null
                    guard i + 4 <= n, buf[i + 1] == 0x75, buf[i + 2] == 0x6C, buf[i + 3] == 0x6C else { return false }
                    i += 4; return true
                }
                if c == 0x2D || (c >= 0x30 && c <= 0x39) {
                    if c == 0x2D {
                        i += 1
                        guard i < n && buf[i] >= 0x30 && buf[i] <= 0x39 else { return false }
                    }
                    if buf[i] == 0x30 {
                        i += 1
                    } else {
                        while i < n && buf[i] >= 0x30 && buf[i] <= 0x39 { i += 1 }
                    }
                    if i < n && buf[i] == 0x2E {
                        i += 1
                        guard i < n && buf[i] >= 0x30 && buf[i] <= 0x39 else { return false }
                        while i < n && buf[i] >= 0x30 && buf[i] <= 0x39 { i += 1 }
                    }
                    if i < n && (buf[i] == 0x65 || buf[i] == 0x45) {
                        i += 1
                        if i < n && (buf[i] == 0x2B || buf[i] == 0x2D) { i += 1 }
                        guard i < n && buf[i] >= 0x30 && buf[i] <= 0x39 else { return false }
                        while i < n && buf[i] >= 0x30 && buf[i] <= 0x39 { i += 1 }
                    }
                    return true
                }
                return false
            }
            func matches(_ range: Range<Int>, _ lit: StaticString) -> Bool {
                lit.withUTF8Buffer { lbuf in
                    guard range.count == lbuf.count else { return false }
                    for k in 0..<lbuf.count where buf[range.lowerBound + k] != lbuf[k] { return false }
                    return true
                }
            }
            skipWS()
            guard i < n && buf[i] == 0x7B else { return .fallback }
            i += 1
            skipWS()
            if i < n && buf[i] == 0x7D { return .invalid } // empty object has no "type"

            var typeRange: Range<Int>?
            var hostId: Range<Int>?
            var sessionId: Range<Int>?
            var reason: Range<Int>?
            var movedTo: Range<Int>?
            var step: Range<Int>?

            while i < n {
                guard let keyRange = scanUnescapedString() else { return .fallback }
                skipWS()
                guard i < n && buf[i] == 0x3A else { return .fallback }
                i += 1
                skipWS()
                guard i < n else { return .fallback }
                let isNull = buf[i] == 0x6E && i + 4 <= n && buf[i + 1] == 0x75 && buf[i + 2] == 0x6C && buf[i + 3] == 0x6C
                if matches(keyRange, "type") {
                    guard let val = scanUnescapedString() else { return .fallback }
                    if matches(val, "session.request") { return .sessionRequest }
                    if matches(val, "session.ticket") { return .sessionTicket }
                    typeRange = val
                } else if matches(keyRange, "hostId") {
                    if isNull { hostId = nil; i += 4 } else if let val = scanUnescapedString() { hostId = val } else { return .fallback }
                } else if matches(keyRange, "sessionId") {
                    if isNull { sessionId = nil; i += 4 } else if let val = scanUnescapedString() { sessionId = val } else { return .fallback }
                } else if matches(keyRange, "reason") {
                    if isNull { reason = nil; i += 4 } else if let val = scanUnescapedString() { reason = val } else { return .fallback }
                } else if matches(keyRange, "movedTo") {
                    if isNull { movedTo = nil; i += 4 } else if let val = scanUnescapedString() { movedTo = val } else { return .fallback }
                } else if matches(keyRange, "step") {
                    if isNull { step = nil; i += 4 } else if let val = scanUnescapedString() { step = val } else { return .fallback }
                } else {
                    guard skipSimpleValue() else { return .fallback }
                }
                skipWS()
                guard i < n else { return .fallback }
                if buf[i] == 0x2C { i += 1; skipWS(); continue }
                if buf[i] == 0x7D { i += 1; break }
                return .fallback
            }
            skipWS()
            guard i == n else { return .fallback }
            guard let typeRange else { return .invalid }
            func str(_ range: Range<Int>?) -> String? {
                range.map { String(decoding: buf[$0], as: UTF8.self) }
            }
            if matches(typeRange, "pong") { return .parsed(.pong) }
            if matches(typeRange, "devices.changed") { return .parsed(.devicesChanged) }
            if matches(typeRange, "relays.changed") { return .parsed(.relaysChanged) }
            if matches(typeRange, "settings.changed") { return .parsed(.settingsChanged) }
            if matches(typeRange, "permissions.changed") { return .parsed(.permissionsChanged(hostID: str(hostId))) }
            if matches(typeRange, "session.denied") {
                guard let id = str(sessionId) else { return .invalid }
                return .parsed(.sessionDenied(sessionID: id))
            }
            if matches(typeRange, "session.revoked") {
                guard let id = str(sessionId) else { return .invalid }
                let reasonStr = str(reason)
                let finalReason = str(step).flatMap { s in reasonStr.map { "\($0):\(s)" } } ?? reasonStr
                return .parsed(.sessionRevoked(sessionID: id, reason: finalReason))
            }
            if matches(typeRange, "session.ended") {
                guard let id = str(sessionId) else { return .invalid }
                return .parsed(.sessionEnded(sessionID: id, reason: str(reason), movedTo: str(movedTo)))
            }
            return .parsed(.unknown(String(decoding: buf[typeRange], as: UTF8.self)))
        }
    }

    struct Envelope: Decodable {
        var type: String
        var hostId: String?
        var sessionId: String?
        var reason: String?
        var movedTo: String?
        /// With `approve_failed`: the part of the hub's setup that threw (`init`, `entitlement`, `relay`, `tickets`).
        var step: String?
    }

    struct RequestMessage: Decodable {
        var session: SessionRequest
    }
}
