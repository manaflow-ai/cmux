import CMUXAuthCore
import CmuxEgress
import Foundation
import struct CmuxMobileModel.ServiceFailureMessage
import struct CmuxMobileModel.TeamAppearance
import enum CmuxMobileModel.UserFacingError

/// The `cmux-mobile-api` HTTP surface the app uses (PROTOCOL.md "HTTP").
public struct LiveAPI: Sendable {
    public let baseURL: URL
    /// A Stack access token; `true` forces a refresh after a 401.
    let accessToken: @Sendable (_ forceRefresh: Bool) async throws -> String
    /// The session it sends on, replaced after a stale-connection failure (``APISessions``).
    let sessions: APISessions
    /// A dev build's cloud data space (`X-Cmux-Build-Space`), on every request and the signaling
    /// upgrade; `.nightly` (nightly, TestFlight, App Store, Demo) sends no header, and a misconfigured
    /// dev build's requests throw ``CMUXBuildSpaceError``.
    public let buildSpace: CMUXBuildSpaceState

    public init(baseURL: URL, session: URLSession? = nil, buildSpace: CMUXBuildSpaceState = .nightly,
                accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String) {
        self.init(baseURL: baseURL, sessions: session.map { first in
            APISessions(first, make: { CmuxEgress.session(site: "CmuxMobileLive.LiveAPI", configuration: first.configuration) })
        } ?? .shared, buildSpace: buildSpace, accessToken: accessToken)
    }

    init(baseURL: URL, sessions: APISessions, buildSpace: CMUXBuildSpaceState = .nightly,
         accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String) {
        self.baseURL = baseURL
        self.sessions = sessions
        self.buildSpace = buildSpace
        self.accessToken = accessToken
    }

    /// A Mac as `GET /v1/teams/:id/macs` and the signaling `hello` / `presence` frames report it.
    public struct Mac: Codable, Hashable, Sendable {
        public var deviceId: String
        public var name: String
        public var online: Bool
        public var lastSeenAt: String?
        public var ownerUserId: String?
        /// The Mac's team (or personal space); only `GET /v1/me/macs` sends it.
        public var teamId: String?
        /// A `presence` frame for a Mac its owner deleted (0.7.0): drop it.
        public var removed: Bool?
        /// The computer the Mac runs on (added 2026-10-21): shared by its cmux builds of one account; lists do not group by it.
        public var machineId: String?
        /// Milliseconds since the service last heard the Mac's heartbeat; only for an online Mac
        /// (PROTOCOL.md "Mac freshness"). An older Worker sends none.
        public var quietMs: Int?
        /// The device kind used by the shared glyph table (nil from older Workers).
        public var kind: String?

        public init(deviceId: String, name: String, online: Bool, lastSeenAt: String? = nil, ownerUserId: String? = nil, teamId: String? = nil, removed: Bool? = nil,
                    machineId: String? = nil, quietMs: Int? = nil, kind: String? = nil) {
            self.quietMs = quietMs
            self.kind = kind
            self.deviceId = deviceId
            self.name = name
            self.online = online
            self.lastSeenAt = lastSeenAt
            self.ownerUserId = ownerUserId
            self.teamId = teamId
            self.removed = removed
            self.machineId = machineId
        }

        public var lastSeenDate: Date? { lastSeenAt.flatMap(LiveAPI.parseDate) }
    }

    public struct Prefs: Codable, Hashable, Sendable {
        public var color: String?
        public var emoji: String?
        /// No filled background behind the icon. A Worker that predates it omits the key.
        public var transparent: Bool?

        public init(color: String?, emoji: String?, transparent: Bool? = nil) {
            self.color = color
            self.emoji = emoji
            self.transparent = transparent
        }

        /// The appearance these prefs describe; nil when no color is stored
        /// yet (the app keeps its local appearance then).
        public var appearance: TeamAppearance? {
            guard let color, color.hasPrefix("#") else { return nil }
            return TeamAppearance(colorHex: color, emoji: emoji, transparent: transparent ?? false)
        }
    }

    /// One of the caller's devices as `GET /v1/me/devices` reports it (0.7.0).
    public struct Device: Codable, Hashable, Sendable {
        public var deviceId: String
        public var kind: String
        /// Hardware model for glyphs; `kind` remains the platform discriminator.
        public var modelKind: String?
        public var name: String
        public var teamId: String
        /// When the account first registered the device (ISO 8601).
        public var createdAt: String?
        public var lastSeenAt: String?
        /// Live presence for a Mac; nil for a phone.
        public var online: Bool?
        /// Whether a phone has an APNs token registered.
        public var push: Bool?
        /// A Mac's machine id (added 2026-10-21); nil for phones and older hosts.
        public var machineId: String?

        public init(deviceId: String, kind: String, name: String, teamId: String, createdAt: String? = nil, lastSeenAt: String? = nil, online: Bool? = nil, push: Bool? = nil,
                    machineId: String? = nil, modelKind: String? = nil) {
            self.modelKind = modelKind
            self.machineId = machineId
            self.deviceId = deviceId
            self.kind = kind
            self.name = name
            self.teamId = teamId
            self.createdAt = createdAt
            self.lastSeenAt = lastSeenAt
            self.online = online
            self.push = push
        }

        public var lastSeenDate: Date? { lastSeenAt.flatMap(LiveAPI.parseDate) }
        public var createdDate: Date? { createdAt.flatMap(LiveAPI.parseDate) }
    }

    /// `GET /v1/ice`, for diagnostics: whether a TURN relay was included.
    public struct Ice: Decodable, Sendable {
        public var turn: Bool?
    }

    /// `{"error":{"code","message"}}` or a transport failure.
    public struct Failure: Error, Equatable, Sendable {
        public var status: Int
        public var code: String
        public var message: String
        /// The service's id for the request (support quotes it), when it sent one.
        public var requestID: String? = nil
    }

    /// `POST /v1/diagnostics/connectivity-incidents` (PROTOCOL.md "Connectivity incidents"): one state
    /// of a major connectivity incident, for the cmux team's Slack. The service checks the account.
    /// Returns the service's `note` (why it was not posted: `mac_restarted`, `mac_asleep`, …), nil when posted.
    @discardableResult
    public func reportConnectivityIncident(_ incident: ConnectivityIncidentDetector.Incident, simulations: [String], app: ConnectivityIncidentApp) async throws -> String? {
        struct Reply: Decodable { var note: String? }
        let data = try await call("POST", "v1/diagnostics/connectivity-incidents", body: Self.incidentBody(incident, simulations: simulations, app: app))
        return (try? JSONDecoder().decode(Reply.self, from: data))?.note
    }

    /// The JSON body of a connectivity incident report.
    static func incidentBody(_ incident: ConnectivityIncidentDetector.Incident, simulations: [String], app: ConnectivityIncidentApp) -> [String: Any] {
        let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var body: [String: Any] = [
            "id": incident.id,
            "kind": incident.kind.rawValue,
            "state": incident.state.rawValue,
            "startedAt": incident.startedAt.formatted(iso),
            "observedAt": incident.observedAt.formatted(iso),
            "durationMs": Int((incident.duration * 1000).rounded()),
            "mac": ["id": incident.macID, "name": incident.macName],
            "app": ["version": app.version, "build": app.build, "config": app.config, "simulator": app.simulator],
            "device": ["model": app.model, "os": app.os],
        ]
        if let endReason = incident.endReason { body["endReason"] = endReason.rawValue }
        if let attempts = incident.attempts { body["attempts"] = attempts }
        if let drops = incident.drops { body["drops"] = drops }
        if let lastError = incident.lastError, !lastError.isEmpty { body["lastError"] = String(lastError.prefix(300)) }
        if let transport = incident.transport { body["transport"] = transport.lowercased() }
        if let reachable = incident.serviceReachable { body["serviceReachable"] = reachable }
        if let network = incident.network { body["network"] = network }
        if !simulations.isEmpty { body["simulations"] = simulations }
        return body
    }

    /// `POST /v1/devices` (upsert).
    public func registerDevice(id: String, kind: String, name: String, teamID: String, modelKind: String? = nil) async throws {
        var body: [String: Any] = ["deviceId": id, "kind": kind, "name": name, "teamId": teamID]
        if let modelKind { body["modelKind"] = modelKind }
        _ = try await call("POST", "v1/devices", body: body)
    }

    /// `POST /v1/me/bootstrap`: the launch in one round trip. Registers `devices` in `teamID`
    /// and returns that team's Macs and the account's Macs everywhere. Nil when the service
    /// predates it (404), so the caller takes the separate calls.
    public func bootstrap(teamID: String, devices: [(id: String, kind: String, name: String)], modelKind: String? = nil) async throws -> (macs: [Mac], myMacs: [Mac]?)? {
        struct Part<T: Decodable>: Decodable {
            var macs: T?
            var error: Envelope.Body?
        }
        struct Envelope: Decodable { struct Body: Decodable { var code: String; var message: String } }
        struct Registered: Decodable { var device: Device?; var error: Envelope.Body? }
        struct Reply: Decodable {
            var devices: [Registered]
            var macs: Part<[Mac]>
            var myMacs: Part<[Mac]>
        }
        let body: [String: Any] = ["teamId": teamID, "devices": devices.map { device in
            var record: [String: Any] = ["deviceId": device.id, "kind": device.kind, "name": device.name]
            if let modelKind { record["modelKind"] = modelKind }
            return record
        }]
        let data: Data
        do {
            data = try await call("POST", "v1/me/bootstrap", body: body)
        } catch let failure as Failure where failure.status == 404 {
            return nil
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        for registered in reply.devices {
            if let error = registered.error { throw Failure(status: 0, code: error.code, message: error.message) }
        }
        guard let macs = reply.macs.macs else {
            throw Failure(status: 0, code: reply.macs.error?.code ?? "bad_reply", message: reply.macs.error?.message ?? "no Macs in the reply")
        }
        return (macs, reply.myMacs.macs)
    }

    /// `GET /v1/teams/:id/macs`.
    public func macs(teamID: String) async throws -> [Mac] {
        struct Reply: Decodable { var macs: [Mac] }
        return try JSONDecoder().decode(Reply.self, from: try await call("GET", "v1/teams/\(teamID)/macs")).macs
    }

    /// `GET /v1/me/macs`: the account's own Macs in every team and the personal space.
    public func myMacs() async throws -> [Mac] {
        struct Reply: Decodable { var macs: [Mac] }
        return try JSONDecoder().decode(Reply.self, from: try await call("GET", "v1/me/macs")).macs
    }

    /// `GET /v1/me/devices`: every Mac and phone this account registered.
    public func myDevices() async throws -> [Device] {
        struct Reply: Decodable { var devices: [Device] }
        return try JSONDecoder().decode(Reply.self, from: try await call("GET", "v1/me/devices")).devices
    }

    /// `DELETE /v1/devices/:id` (owner only).
    public func deleteDevice(id: String) async throws {
        _ = try await call("DELETE", "v1/devices/\(id)")
    }

    /// `PUT /v1/devices/:id/push`: this phone's APNs token and the events it wants.
    public func putPush(deviceID: String, token: String, environment: String, topic: String, kinds: [String],
                        mutedMacs: [String] = [], previews: Bool = true) async throws {
        // `mutedMacs` and `previews` are API 0.13.0; an older service ignores them.
        let body: [String: Any] = ["token": token, "environment": environment, "topic": topic, "kinds": kinds,
                                   "mutedMacs": mutedMacs, "previews": previews]
        _ = try await call("PUT", "v1/devices/\(deviceID)/push", body: body)
    }

    /// What the mailbox says about a reply (`GET /v1/devices/:mac/mailbox/:id`).
    public struct MailboxState: Decodable, Equatable, Sendable {
        /// `queued`, `applied`, `rejected` or `expired`.
        public var state: String
        public var reason: String?
        /// The Mac's identity signature over the outcome (`cmux-mobile-mailbox-ack-v1`).
        public var sig: String?

        public init(state: String, reason: String? = nil, sig: String? = nil) {
            self.state = state
            self.reason = reason
            self.sig = sig
        }
    }

    /// `POST /v1/devices/:mac/mailbox` (PROTOCOL.md "Reply mailbox"): a reply
    /// sealed to the Mac, held until its host connects. Returns whether the
    /// Mac's socket was open (it got it at once).
    public func postMailbox(macID: String, id: String, from phone: String, sealed: String) async throws -> Bool {
        struct Reply: Decodable { var queued: Bool?; var delivered: Bool? }
        let data = try await call("POST", "v1/devices/\(macID)/mailbox", body: ["id": id, "from": phone, "sealed": sealed])
        return (try? JSONDecoder().decode(Reply.self, from: data))?.delivered ?? false
    }

    /// `GET /v1/devices/:mac/mailbox/:id`.
    public func mailboxState(macID: String, id: String) async throws -> MailboxState {
        try JSONDecoder().decode(MailboxState.self, from: try await call("GET", "v1/devices/\(macID)/mailbox/\(id)"))
    }

    /// This API with the current bearer read now, for a request that must
    /// outlive sign-out clearing the session it reads tokens from. A 401 still
    /// refreshes through the provider, as `call` does for every request.
    func pinningToken() async throws -> LiveAPI {
        let token = try await accessToken(false)
        let provider = accessToken
        return LiveAPI(baseURL: baseURL, sessions: sessions, buildSpace: buildSpace, accessToken: { forceRefresh in
            if forceRefresh { return try await provider(true) }
            return token
        })
    }

    /// `DELETE /v1/devices/:id/push`: stop pushing to this phone.
    public func deletePush(deviceID: String) async throws {
        _ = try await call("DELETE", "v1/devices/\(deviceID)/push")
    }

    /// `DELETE /v1/me`: purges everything the service stores for this account.
    public func deleteMe() async throws {
        _ = try await call("DELETE", "v1/me")
    }

    /// `GET /v1/ice`.
    public func ice() async throws -> Ice {
        try JSONDecoder().decode(Ice.self, from: try await call("GET", "v1/ice"))
    }

    /// `GET /v1/teams/:id/prefs`.
    public func prefs(teamID: String) async throws -> Prefs {
        try JSONDecoder().decode(Prefs.self, from: try await call("GET", "v1/teams/\(teamID)/prefs"))
    }

    /// `PUT /v1/teams/:id/prefs` with the whole appearance.
    public func putPrefs(teamID: String, appearance: TeamAppearance) async throws {
        _ = try await call("PUT", "v1/teams/\(teamID)/prefs", body: Self.prefsBody(appearance))
    }

    /// The `PUT /prefs` body: the color always (the fallback when the badge is
    /// transparent), the emoji (`null` clears it to automatic) and `transparent`.
    static func prefsBody(_ appearance: TeamAppearance) -> [String: Any] {
        ["color": appearance.colorHex, "emoji": appearance.emoji ?? NSNull(), "transparent": appearance.isTransparent]
    }

    /// `POST /v1/teams/:id/invites {email}`: Stack emails the invitation.
    public func invite(teamID: String, email: String) async throws {
        _ = try await call("POST", "v1/teams/\(teamID)/invites", body: ["email": email])
    }

    /// The signaling WebSocket request for `deviceID` (bearer header, subprotocol `cmux-mobile.v1`).
    public func signalRequest(teamID: String, deviceID: String) async throws -> URLRequest {
        var components = URLComponents(url: baseURL.appending(path: "v1/teams/\(teamID)/signal"), resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.queryItems = [URLQueryItem(name: "deviceId", value: deviceID)]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(try await accessToken(false))", forHTTPHeaderField: "Authorization")
        request.setValue("cmux-mobile.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        try buildSpace.apply(to: &request)
        return request
    }

    /// `POST` `pathAndQuery` (from Rust's `PhoneCatchUp.relayRequest`: `/v1/relay-cache/...?deviceId=`)
    /// with a JSON body already encoded, bearer refreshed once on a 401 like ``call(_:_:body:)``.
    func relayCache(pathAndQuery: String, json: String) async throws -> Data {
        try await relayCacheSend(pathAndQuery: pathAndQuery, json: json, missing: false)!.data
    }

    /// `GET` a relay first screen (`/v1/relay-cache/<mac>/snapshot?...`, from Rust's
    /// `PhoneCatchUp.relayColdOpenCalls`): its sealed bytes and `x-cmux-cache-at` (ms), or nil
    /// when the relay holds none (404).
    func relayCacheSnapshot(pathAndQuery: String) async throws -> (data: Data, cachedAtMs: UInt64?)? {
        try await relayCacheSend(pathAndQuery: pathAndQuery, json: nil, missing: true)
    }

    private func relayCacheSend(
        pathAndQuery: String, json: String?, missing: Bool
    ) async throws -> (data: Data, cachedAtMs: UInt64?)? {
        #if canImport(CmuxMobileLinkFFI)
        // A nearer cache host, when one is set and measured faster (``RelayCacheServer``).
        let origin = await RelayCacheServer.shared.origin(service: baseURL)
        if origin != baseURL {
            do {
                return try await relayCacheSend(origin: origin, pathAndQuery: pathAndQuery, json: json, missing: missing)
            } catch {
                await RelayCacheServer.shared.ownFailed(service: baseURL)
            }
        }
        #endif
        return try await relayCacheSend(origin: baseURL, pathAndQuery: pathAndQuery, json: json, missing: missing)
    }

    private func relayCacheSend(
        origin: URL, pathAndQuery: String, json: String?, missing: Bool
    ) async throws -> (data: Data, cachedAtMs: UInt64?)? {
        let parts = pathAndQuery.split(separator: "?", maxSplits: 1)
        var components = URLComponents(url: origin.appending(path: String(parts.first ?? "")), resolvingAgainstBaseURL: false)
        if parts.count == 2 { components?.percentEncodedQuery = String(parts[1]) }
        guard let url = components?.url else { throw Failure(status: 0, code: "bad_request", message: "relay cache path") }
        var request = URLRequest(url: url)
        request.timeoutInterval = origin == baseURL ? 15 : 5
        if let json {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(json.utf8)
        } else {
            request.httpMethod = "GET"
        }
        try buildSpace.apply(to: &request)
        for forceRefresh in [false, true] {
            request.setValue("Bearer \(try await accessToken(forceRefresh))", forHTTPHeaderField: "Authorization")
            let (data, response) = try await send(request)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if status == 401, !forceRefresh { continue }
            if status == 404, missing { return nil }
            guard (200..<300).contains(status) else {
                throw Self.failure(status: status, data: data, requestID: Self.requestID(http))
            }
            return (data, (http?.value(forHTTPHeaderField: "x-cmux-cache-at")).flatMap { UInt64($0) })
        }
        throw Failure(status: 401, code: "unauthorized", message: "token refresh failed")
    }

    /// The request ``call(_:_:body:)`` sends, before its bearer.
    func makeRequest(_ method: String, _ path: String, body: [String: Any]? = nil) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.timeoutInterval = 15
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        try buildSpace.apply(to: &request)
        return request
    }

    func call(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        var request = try makeRequest(method, path, body: body)
        // A rejected token (expired while the app slept) is refreshed once.
        for forceRefresh in [false, true] {
            request.setValue("Bearer \(try await accessToken(forceRefresh))", forHTTPHeaderField: "Authorization")
            let (data, response) = try await send(request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401, !forceRefresh { continue }
            guard (200..<300).contains(status) else {
                throw Self.failure(status: status, data: data, requestID: Self.requestID(response as? HTTPURLResponse))
            }
            return data
        }
        throw Failure(status: 401, code: "unauthorized", message: "token refresh failed")
    }

    /// How long the first try of an idempotent request waits for bytes before it is sent again on a fresh session
    /// (``APISessions``): a stale pooled connection answers nothing, so its full 15 s was 15 s of a blank list.
    static let firstTryTimeout: TimeInterval = 8

    static func isIdempotent(_ request: URLRequest) -> Bool {
        ["GET", "HEAD", "PUT", "DELETE", "OPTIONS"].contains((request.httpMethod ?? "GET").uppercased())
    }

    static func firstTry(_ request: URLRequest) -> URLRequest {
        guard isIdempotent(request) else { return request }
        var first = request
        first.timeoutInterval = min(request.timeoutInterval, firstTryTimeout)
        return first
    }

    /// `request` on the current session. After a stale-connection failure (``APISessions``) later requests use a
    /// fresh session, and an idempotent request, or one that never left, is sent once more there at its full timeout.
    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let session = sessions.session
        do {
            return try await session.data(for: Self.firstTry(request))
        } catch let error where APISessions.isStale(error) {
            let fresh = sessions.renew(after: session)
            guard Self.isIdempotent(request) || APISessions.wasNotSent(error) else { throw error }
            return try await fresh.data(for: request)
        }
    }

    static func failure(status: Int, data: Data, requestID: String? = nil) -> Failure {
        struct Envelope: Decodable {
            struct Body: Decodable { var code: String; var message: String }
            var error: Body
        }
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
            return Failure(status: status, code: envelope.error.code, message: envelope.error.message, requestID: requestID)
        }
        return Failure(status: status, code: "http_\(status)", message: String(decoding: data.prefix(200), as: UTF8.self), requestID: requestID)
    }

    /// The request id the service's edge stamps on every response.
    static func requestID(_ response: HTTPURLResponse?) -> String? {
        guard let response else { return nil }
        for name in ["X-Request-Id", "CF-Ray"] {
            if let value = response.value(forHTTPHeaderField: name), !value.isEmpty { return value }
        }
        return nil
    }

    static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

/// Signaling frames the app reads (PROTOCOL.md "Signaling WebSocket").
public enum SignalFrame: Equatable, Sendable {
    case hello(you: String, macs: [LiveAPI.Mac])
    case presence(LiveAPI.Mac)
    case error(code: String, message: String)
    case other

    public static func parse(_ data: Data) -> SignalFrame? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        let decoder = JSONDecoder()
        switch type {
        case "hello":
            guard let macs = object["macs"], let raw = try? JSONSerialization.data(withJSONObject: macs),
                  let list = try? decoder.decode([LiveAPI.Mac].self, from: raw) else { return nil }
            return .hello(you: object["you"] as? String ?? "", macs: list)
        case "presence":
            guard let mac = object["mac"], let raw = try? JSONSerialization.data(withJSONObject: mac),
                  let value = try? decoder.decode(LiveAPI.Mac.self, from: raw) else { return nil }
            return .presence(value)
        case "error":
            return .error(code: object["code"] as? String ?? "error", message: object["message"] as? String ?? "")
        default:
            return .other
        }
    }
}

extension LiveAPI {
    /// What a failed device removal tells the user. Never names the
    /// service's vendors; quotes the Request ID when the service sent one.
    /// Removing a device is the person's own action with a side effect on the service, so its
    /// copy may name a retry: whether to remove it again is theirs to decide.
    public static func removalMessage(for error: any Error) -> ServiceFailureMessage {
        if let failure = error as? Failure {
            let text: String
            switch (failure.status, failure.code) {
            case (403, "not_owner"):
                text = "This device belongs to another account. Only the account it's signed in to can remove it."
            case (401, _):
                // retry-prompt-ok: a real step first (sign in); the removal is the person's to repeat.
                text = "Your session expired. Sign in again, then try again."
            case (429, _):
                // retry-prompt-ok: the service enforces the wait; the removal is the person's to repeat.
                text = "Too many requests. Wait a moment and try again."
            case (500..., _), (0, _):
                // retry-prompt-ok: the person's own removal, refused by the service.
                text = "The Cloud service couldn't remove it. Try again in a moment."
            default:
                // retry-prompt-ok: the person's own removal, refused by the service.
                text = UserFacingError.isProse(failure.message)
                    ? "The Cloud service refused: \(failure.message)"
                    : "The Cloud service couldn't remove it. Try again in a moment."
            }
            return ServiceFailureMessage(text: text, requestID: failure.requestID)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                // retry-prompt-ok: the person's own removal never reached the service.
                return ServiceFailureMessage(text: "You're offline. Connect to the internet and try again.")
            case .timedOut:
                // retry-prompt-ok: the person's own removal; the service may not have seen it.
                return ServiceFailureMessage(text: "Can't reach the cmux Cloud service right now. Try again in a moment.")
            default:
                // retry-prompt-ok: the person's own removal never reached the service.
                return ServiceFailureMessage(text: "Couldn't reach the Cloud service. Try again in a moment.")
            }
        }
        // retry-prompt-ok: the person's own removal failed.
        return ServiceFailureMessage(text: UserFacingError.message(error, fallback: "Couldn't remove it. Try again."))
    }
}

/// What a person reads for a failed service call: never the HTTP status, the code
/// or the type. The service's own message shows when it reads as a sentence. Shown for loads
/// (retried on their own) and actions alike, so only a server-enforced wait names a retry.
extension LiveAPI.Failure: LocalizedError, LinkServiceFailure {
    public var errorDescription: String? {
        switch status {
        case 401: return "Your session expired. Sign in again."
        // retry-prompt-ok: the service enforces the wait (rate limit).
        case 429: return "Too many requests. Wait a moment and try again."
        case 500...: return "The Cloud service isn't available right now."
        default: break
        }
        if UserFacingError.isProse(message) { return message.trimmingCharacters(in: .whitespacesAndNewlines) }
        switch status {
        case 403: return "You don't have access to that."
        case 404: return "That isn't available anymore."
        default: return "The Cloud service couldn't do that."
        }
    }
}
