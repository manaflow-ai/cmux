import CmuxEgress
public import CmuxNextCloud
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
@MainActor @Observable
public final class StaffFlagsService {
    public nonisolated struct Credentials: Sendable { public let baseURL: URL, bearer: String, team: String?, extraHeaders: [String: String]; public init(baseURL: URL, bearer: String, team: String?, extraHeaders: [String: String] = [:]) { self.baseURL = baseURL; self.bearer = bearer; self.team = team; self.extraHeaders = extraHeaders } }
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    public typealias CredentialsProvider = @MainActor () async throws -> Credentials?
    private nonisolated final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable { func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) } }
    private nonisolated struct PatchBody: Encodable, Sendable {
        let overrides: [String: StaffFlagValue?]
        func encode(to encoder: any Encoder) throws { var root = encoder.container(keyedBy: Root.self); var map = root.nestedContainer(keyedBy: DK.self, forKey: .overrides); for (k, v) in overrides { if let v { try map.encode(v, forKey: DK(stringValue: k)) } else { try map.encodeNil(forKey: DK(stringValue: k)) } } }
        private nonisolated enum Root: String, CodingKey { case overrides }
        private nonisolated struct DK: CodingKey { var stringValue: String; var intValue: Int? { nil }; init(stringValue: String) { self.stringValue = stringValue }; init?(intValue: Int) { nil } }
    }
    private nonisolated struct APIErr: Decodable, Sendable { let code: String?, message: String? }
    private nonisolated enum WireOutcome: Sendable { case ok(StaffFlagsSnapshot), refused(Int, String) }
    public private(set) var snapshot: StaffFlagsSnapshot?
    public private(set) var isLoading = false
    public private(set) var isSaving = false
    public private(set) var errorMessage: String?
    @ObservationIgnored public var onChange: (@MainActor () -> Void)?
    @ObservationIgnored private let credentials: CredentialsProvider
    @ObservationIgnored private let transport: Transport
    @ObservationIgnored private var refreshGen = 0
    @ObservationIgnored private var saveGen = 0
    @ObservationIgnored private var activeSaves = 0
    public var isVisible: Bool { snapshot?.staffEligible == true }; public var definitions: [StaffFlagsSnapshot.Definition] { isVisible ? (snapshot?.definitions ?? []) : [] }; public var overrideCount: Int { isVisible ? (snapshot?.personalOverrides.count ?? 0) : 0 }
    public func effectiveValue(for key: String) -> StaffFlagValue? { snapshot?.effective[key] }; public func personalOverride(for key: String) -> StaffFlagValue? { isVisible ? snapshot?.personalOverrides[key] : nil }
    public func source(for key: String) -> String? { isVisible ? snapshot?.sources?[key] : nil }; public func isKillSwitched(_ key: String) -> Bool { source(for: key) == "kill_switch" }
    public init(credentials: @escaping CredentialsProvider, transport: @escaping Transport = StaffFlagsService.defaultTransport) { self.credentials = credentials; self.transport = transport }
    public static func live(auth: CloudAuth, configuration: CloudConfiguration) -> StaffFlagsService { StaffFlagsService(credentials: { [weak auth] in guard let auth, auth.isSignedIn else { return nil }; return Credentials(baseURL: configuration.relayAPIBaseURL(), bearer: try await auth.tokens().access, team: try? auth.accessTokenTeam(requested: nil), extraHeaders: try configuration.buildSpace.headers()) }) }
    public static let defaultTransport: Transport = { let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 15; cfg.requestCachePolicy = .reloadIgnoringLocalCacheData; let s = CmuxEgress.session(site: "CmuxNextCloudUI.StaffFlagsService", configuration: cfg, delegate: NoRedirect()); return { req in let (stream, res) = try await s.bytes(for: req); guard let h = res as? HTTPURLResponse else { throw URLError(.badServerResponse) }; if h.expectedContentLength > 262_144 { throw URLError(.dataLengthExceedsMaximum) }; var data = Data(); for try await b in stream { if data.count >= 262_144 { throw URLError(.dataLengthExceedsMaximum) }; data.append(b) }; return (data, h) } }()
    public func clear() { refreshGen &+= 1; saveGen &+= 1; activeSaves = 0; snapshot = nil; errorMessage = nil; isLoading = false; isSaving = false; onChange?() }
    public func refresh() async {
        guard activeSaves == 0 else { return }; refreshGen &+= 1; let rGen = refreshGen, sGen = saveGen; isLoading = true; onChange?()
        defer { if refreshGen == rGen { isLoading = false; onChange?() } }
        do {
            guard let c = try await credentials() else { if refreshGen == rGen && saveGen == sGen && activeSaves == 0 { snapshot = nil; errorMessage = nil }; return }
            let outcome = try await Self.perform(method: "GET", creds: c, overrides: nil, transport: transport)
            guard refreshGen == rGen && saveGen == sGen && activeSaves == 0 else { return }
            if case let .ok(loaded) = outcome { snapshot = loaded.staffEligible ? loaded : nil; errorMessage = nil } else { snapshot = nil; errorMessage = nil }
        } catch { if refreshGen == rGen && saveGen == sGen && activeSaves == 0 { snapshot = nil; errorMessage = nil } }
    }
    public func setOverride(key: String, value: StaffFlagValue?) async { await mutate("PATCH", overrides: [key: value]) }; public func resetAll() async { await mutate("DELETE", overrides: nil) }
    private func mutate(_ method: String, overrides: [String: StaffFlagValue?]?) async {
        saveGen &+= 1; refreshGen &+= 1; let sGen = saveGen; activeSaves += 1; isSaving = true; isLoading = false; errorMessage = nil; onChange?()
        defer { activeSaves = max(0, activeSaves - 1); if activeSaves == 0 { isSaving = false }; onChange?() }
        var token = ""
        do {
            guard let c = try await credentials() else { if saveGen == sGen { snapshot = nil }; return }; token = c.bearer
            let outcome = try await Self.perform(method: method, creds: c, overrides: overrides, transport: transport)
            guard saveGen == sGen else { return }
            switch outcome { case let .ok(loaded): snapshot = loaded.staffEligible ? loaded : nil; errorMessage = nil; case let .refused(s, m): if s == 403 { snapshot = nil }; errorMessage = m }
        } catch { if saveGen == sGen { errorMessage = Self.redact(error.localizedDescription, bearer: token) } }
    }
    nonisolated private static func redact(_ text: String, bearer: String) -> String { bearer.isEmpty ? text : text.replacingOccurrences(of: bearer, with: "[redacted]") }
    @concurrent nonisolated private static func perform(method: String, creds: Credentials, overrides: [String: StaffFlagValue?]?, transport: Transport) async throws -> WireOutcome {
        let raw = creds.baseURL.absoluteString
        guard !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }), let p = URLComponents(url: creds.baseURL, resolvingAgainstBaseURL: false), let host = p.host?.lowercased(), !host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).isEmpty, p.user == nil, p.password == nil, p.query == nil, p.fragment == nil, (p.path.isEmpty || p.path == "/"), let sch = p.scheme?.lowercased(), (sch == "https" || (sch == "http" && ["127.0.0.1", "localhost", "::1"].contains(host))) else { throw URLError(.badURL) }
        var req = URLRequest(url: creds.baseURL.appending(path: "v1/me/flags")); req.httpMethod = method; req.setValue("Bearer \(creds.bearer)", forHTTPHeaderField: "Authorization"); req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let t = creds.team?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { req.setValue(t, forHTTPHeaderField: "x-cmux-team") }; for (k, v) in creds.extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if let overrides { req.httpBody = try JSONCoders.encode(PatchBody(overrides: overrides)); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, http) = try await transport(req)
        guard (200..<300).contains(http.statusCode) else { return .refused(http.statusCode, redact((try? JSONCoders.decode(APIErr.self, from: data))?.message ?? String(localized: "staffFlags.error.http", defaultValue: "Request failed (HTTP \(http.statusCode))", table: "Cloud", bundle: .localizedModule), bearer: creds.bearer)) }
        return .ok(try JSONCoders.decode(StaffFlagsSnapshot.self, from: data).normalized())
    }
}
