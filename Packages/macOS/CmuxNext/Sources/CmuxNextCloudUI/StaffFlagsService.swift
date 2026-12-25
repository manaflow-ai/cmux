public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation
import Observation
import CmuxNextCompat
/// JSON scalar value for `/v1/me/flags` (boolean or enum string).
public nonisolated enum StaffFlagValue: Sendable, Hashable, Codable {
    case bool(Bool), string(String)
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) } else if let s = try? c.decode(String.self) { self = .string(s) } else { throw DecodingError.typeMismatch(Self.self, .init(codingPath: decoder.codingPath, debugDescription: "expected bool or string")) }
    }
    public func encode(to encoder: any Encoder) throws { var c = encoder.singleValueContainer(); switch self { case let .bool(b): try c.encode(b); case let .string(s): try c.encode(s) } }
    public var displayText: String { switch self { case let .bool(b): b ? String(localized: "staffFlags.value.on", defaultValue: "On", table: "Cloud", bundle: .localizedModule) : String(localized: "staffFlags.value.off", defaultValue: "Off", table: "Cloud", bundle: .localizedModule); case let .string(s): s } }
}
/// Wire snapshot returned by `GET` / `PATCH` / `DELETE /v1/me/flags`.
public nonisolated struct StaffFlagsSnapshot: Sendable, Hashable, Codable {
    public nonisolated enum Kind: String, Sendable, Hashable, Codable { case boolean, `enum` }
    public nonisolated struct Definition: Sendable, Hashable, Identifiable, Codable { public let key: String, type: Kind, allowedValues: [String]?, defaultValue: StaffFlagValue, description: String?, staffOverridable: Bool?; public var id: String { key } }
    public let effective: [String: StaffFlagValue], staffEligible: Bool, personalOverrides: [String: StaffFlagValue], definitions: [Definition], sources: [String: String]?
    private nonisolated enum CodingKeys: String, CodingKey { case effective, definitions, sources; case staffEligible = "staff_eligible", personalOverrides = "personal_overrides" }
    public func normalized() -> Self { staffEligible ? self : Self(effective: effective, staffEligible: false, personalOverrides: [:], definitions: definitions, sources: nil) }
}
/// Server-verified `@cmux.com` Staff Flags state (`/v1/me/flags`). Trusts only server `staff_eligible == true`.
/// The calls themselves are Rust's: the bundled `cmux cloud flags-relay` (cmux-tui `cli/cloud_flags_relay.rs`), which
/// checks the origin, follows no redirect and keeps the token out of its errors.
@MainActor @Observable
public final class StaffFlagsService {
    public nonisolated struct Credentials: Sendable {
        public let baseURL: URL, bearer: String, team: String?
        public init(baseURL: URL, bearer: String, team: String?) { self.baseURL = baseURL; self.bearer = bearer; self.team = team }
    }
    /// Hands one JSON request to `cmux cloud flags-relay` and gives its one JSON answer line.
    public typealias Relay = @Sendable (Data) async throws -> Data
    public typealias CredentialsProvider = @MainActor () async throws -> Credentials?
    /// The relay's stdin. The credential goes there, never in argv.
    private nonisolated struct Envelope: Encodable, Sendable {
        let api: String, credential: String, team: String?, request: Request
    }
    nonisolated enum Request: Encodable, Sendable {
        case list, set([String: StaffFlagValue?]), reset
        private nonisolated enum Keys: String, CodingKey { case op, overrides }
        private nonisolated struct Flag: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        func encode(to encoder: any Encoder) throws {
            var root = encoder.container(keyedBy: Keys.self)
            switch self {
            case .list: try root.encode("list", forKey: .op)
            case .reset: try root.encode("reset", forKey: .op)
            case let .set(overrides):
                try root.encode("set", forKey: .op)
                var map = root.nestedContainer(keyedBy: Flag.self, forKey: .overrides)
                for (key, value) in overrides {
                    if let value { try map.encode(value, forKey: Flag(stringValue: key)) } else { try map.encodeNil(forKey: Flag(stringValue: key)) }
                }
            }
        }
    }
    private nonisolated struct Answer: Decodable, Sendable {
        struct Refusal: Decodable, Sendable { let message: String?, status: Int }
        let value: StaffFlagsSnapshot?, error: Refusal?
    }
    private nonisolated enum WireOutcome: Sendable { case ok(StaffFlagsSnapshot), refused(Int, String) }
    public private(set) var snapshot: StaffFlagsSnapshot?
    public private(set) var isLoading = false
    public private(set) var isSaving = false
    public private(set) var errorMessage: String?
    @ObservationIgnored public var onChange: (@MainActor () -> Void)?
    @ObservationIgnored private let credentials: CredentialsProvider
    @ObservationIgnored private let relay: Relay
    @ObservationIgnored private var refreshGen = 0
    @ObservationIgnored private var saveGen = 0
    @ObservationIgnored private var activeSaves = 0
    public var isVisible: Bool { snapshot?.staffEligible == true }; public var definitions: [StaffFlagsSnapshot.Definition] { isVisible ? (snapshot?.definitions ?? []) : [] }; public var overrideCount: Int { isVisible ? (snapshot?.personalOverrides.count ?? 0) : 0 }
    public func effectiveValue(for key: String) -> StaffFlagValue? { snapshot?.effective[key] }; public func personalOverride(for key: String) -> StaffFlagValue? { isVisible ? snapshot?.personalOverrides[key] : nil }
    public func source(for key: String) -> String? { isVisible ? snapshot?.sources?[key] : nil }; public func isKillSwitched(_ key: String) -> Bool { source(for: key) == "kill_switch" }
    public init(credentials: @escaping CredentialsProvider, relay: @escaping Relay) { self.credentials = credentials; self.relay = relay }
    public static func live(auth: CloudAuth, configuration: CloudConfiguration, cli: BundledExecutable) -> StaffFlagsService {
        let call = CloudCLICall(cli: cli)
        return StaffFlagsService(credentials: { [weak auth] in
            guard let auth, auth.isSignedIn else { return nil }
            return Credentials(baseURL: configuration.relayAPIBaseURL(), bearer: try await auth.tokens().access, team: try? auth.accessTokenTeam(requested: nil))
        }, relay: { try await call.run(["cloud", "flags-relay"], stdin: $0, timeout: .seconds(20)) })
    }
    public func clear() { refreshGen &+= 1; saveGen &+= 1; activeSaves = 0; snapshot = nil; errorMessage = nil; isLoading = false; isSaving = false; onChange?() }
    public func refresh() async {
        guard activeSaves == 0 else { return }; refreshGen &+= 1; let rGen = refreshGen, sGen = saveGen; isLoading = true; onChange?()
        defer { if refreshGen == rGen { isLoading = false; onChange?() } }
        do {
            guard let c = try await credentials() else { if refreshGen == rGen && saveGen == sGen && activeSaves == 0 { snapshot = nil; errorMessage = nil }; return }
            let outcome = try await Self.perform(.list, creds: c, relay: relay)
            guard refreshGen == rGen && saveGen == sGen && activeSaves == 0 else { return }
            if case let .ok(loaded) = outcome { snapshot = loaded.staffEligible ? loaded : nil; errorMessage = nil } else { snapshot = nil; errorMessage = nil }
        } catch { if refreshGen == rGen && saveGen == sGen && activeSaves == 0 { snapshot = nil; errorMessage = nil } }
    }
    public func setOverride(key: String, value: StaffFlagValue?) async { await mutate(.set([key: value])) }; public func resetAll() async { await mutate(.reset) }
    private func mutate(_ request: Request) async {
        saveGen &+= 1; refreshGen &+= 1; let sGen = saveGen; activeSaves += 1; isSaving = true; isLoading = false; errorMessage = nil; onChange?()
        defer { activeSaves = max(0, activeSaves - 1); if activeSaves == 0 { isSaving = false }; onChange?() }
        do {
            guard let c = try await credentials() else { if saveGen == sGen { snapshot = nil }; return }
            let outcome = try await Self.perform(request, creds: c, relay: relay)
            guard saveGen == sGen else { return }
            switch outcome { case let .ok(loaded): snapshot = loaded.staffEligible ? loaded : nil; errorMessage = nil; case let .refused(s, m): if s == 403 { snapshot = nil }; errorMessage = m }
        } catch { if saveGen == sGen { errorMessage = (error as? CloudCLICall.NoAnswer)?.description ?? error.localizedDescription } }
    }
    @concurrent nonisolated private static func perform(_ request: Request, creds: Credentials, relay: Relay) async throws -> WireOutcome {
        let stdin = try JSONCoders.encode(Envelope(api: creds.baseURL.absoluteString, credential: creds.bearer, team: creds.team, request: request))
        let answer = try JSONCoders.decode(Answer.self, from: try await relay(stdin))
        if let value = answer.value { return .ok(value.normalized()) }
        let status = answer.error?.status ?? 0
        return .refused(status, answer.error?.message ?? String(localized: "staffFlags.error.http", defaultValue: "Request failed (HTTP \(status))", table: "Cloud", bundle: .localizedModule))
    }
}
