public import CMUXAuthCore
public import Foundation

/// The Cloud control plane's account routes as the signed-in person: what the plan's included models are
/// (`GET /v1/model-route/inference`), the data tier's switch (`PUT /v1/model-route/retention`), the billing area's
/// usage (`GET /v1/account/usage`) and a credit pack's payment page (`POST /v1/model-route/credits/checkout`).
///
/// Cloud is one address on the API the sign-in names, `<api origin>/v1/cloud/v2` (``mount``), the same one the Cloud
/// bridge talks to. Every request carries the person's cmux access token as the bearer and again as
/// ``accountTokenHeader`` (the control plane reads the plan as the account with it; a caller with no live connection
/// hands it on each call), the team in ``teamHeader`` and, for a tagged dev build, `X-Cmux-Build-Space`. The refresh
/// token is never sent. Requests are not cached (``Foundation/URLSession/cloudNoStore``) and each has a deadline.
///
/// The answers are the backend's own JSON: this type models none of it, so what the plan offers changes on the server
/// with no app release.
public struct CloudAccountAPI: Sendable {
    /// The person's cmux access token, or a throw when signed out.
    public typealias Bearer = @Sendable () async throws -> String
    /// The team the calls are for; nil sends none (the backend then uses the account's own). Throws when the active
    /// team cannot be used (for example a managed-team restriction).
    public typealias Team = @Sendable () async throws -> String?
    /// One HTTP exchange (a fake in tests).
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Where Cloud is mounted on the API origin.
    public static let mount = "v1/cloud/v2"
    /// The header the control plane takes the person's cmux account token in.
    public static let accountTokenHeader = "x-cmux-account-token"
    /// The header that names the team.
    public static let teamHeader = "x-cmux-team"
    /// A person's own control plane (one run on this computer), in place of the API origin's.
    public static let overrideVariable = "CMUX_CLOUD_V2_URL"

    /// The control plane's address, with no trailing slash.
    public let baseURL: URL
    private let buildSpace: CMUXBuildSpaceState
    private let bearer: Bearer
    private let team: Team
    private let timeout: Duration
    private let transport: Transport

    /// - Parameters:
    ///   - baseURL: The control plane (``baseURL(apiOrigin:environment:)``).
    ///   - buildSpace: The build's cloud data space; a misconfigured dev build's calls throw before anything is sent.
    ///   - bearer: The person's cmux access token.
    ///   - team: The active team.
    ///   - timeout: How long one call may take.
    ///   - transport: The HTTP exchange; nil sends on ``Foundation/URLSession/cloudNoStore``.
    public init(baseURL: URL, buildSpace: CMUXBuildSpaceState, bearer: @escaping Bearer, team: @escaping Team,
                timeout: Duration = .seconds(15), transport: Transport? = nil) {
        self.baseURL = baseURL
        self.buildSpace = buildSpace
        self.bearer = bearer
        self.team = team
        self.timeout = timeout
        self.transport = transport ?? { request in try await URLSession.cloudNoStore.data(for: request) }
    }

    /// Cloud on `apiOrigin` (``mount``), or the address ``overrideVariable`` names (the variable the Cloud bridge
    /// reads, so the app and its chats ask one backend) when that is https, or http on this computer. Any other
    /// value is ignored: the person's token goes nowhere else in the clear.
    public static func baseURL(apiOrigin: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        var named = environment[overrideVariable]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        while named.hasSuffix("/") { named.removeLast() }
        if !named.isEmpty, let url = URL(string: named), let host = url.host(),
           url.user == nil, url.query == nil,
           url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(host)) {
            return url
        }
        return apiOrigin.appending(path: mount)
    }

    /// The request for `method` on `path` (`v1/account/usage`), with `body` as JSON.
    public func request(_ method: String, _ path: String, body: Data? = nil, bearer: String, team: String?) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path), timeoutInterval: TimeInterval(timeout.components.seconds) + 1)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue(bearer, forHTTPHeaderField: Self.accountTokenHeader)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let team = team?.trimmingCharacters(in: .whitespacesAndNewlines), !team.isEmpty {
            request.setValue(team, forHTTPHeaderField: Self.teamHeader)
        }
        try buildSpace.apply(to: &request)
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    /// One call: the HTTP status and the body as the backend sent it. Throws when signed out, when the build has no
    /// usable data space, on a transport failure and past the deadline; an HTTP refusal is an answer, not a throw.
    public func send(_ method: String, _ path: String, body: Data? = nil) async throws -> (status: Int, body: Data) {
        try buildSpace.check()
        let prepared = try request(method, path, body: body, bearer: try await bearer(), team: try await team())
        let transport = transport
        let (data, response) = try await withDeadline(timeout, label: "\(method) \(path)") { try await transport(prepared) }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (http.statusCode, data)
    }
}
