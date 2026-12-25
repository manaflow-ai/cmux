public import CMUXAuthCore
public import Foundation

/// The Cloud control plane's account routes as the signed-in person: what the plan's included models are
/// (`GET /v1/model-route/inference`), the data tier's switch (`PUT /v1/model-route/retention`), the billing area's
/// usage (`GET /v1/account/usage`) and a credit pack's payment page (`POST /v1/model-route/credits/checkout`).
///
/// Cloud is one address on the API the sign-in names, `<api origin>/v1/cloud/v2` (``mount``), the same one the Cloud
/// bridge talks to. Every call is the daemon's `cloud.owner.account` (cmux-cloud-api `account.rs`, through the bundled
/// cmux's `cmux cloud api`): Rust checks the route, sends the person's cmux access token as the bearer and again as the
/// account token the control plane reads the plan with, the team when one is named and a tagged dev build's space,
/// uncached and within ``init(baseURL:buildSpace:bearer:team:timeout:machineIO:run:)``'s deadline. This type only
/// forwards. The refresh token is never sent.
///
/// The answers are the backend's own JSON: this type models none of it, so what the plan offers changes on the server
/// with no app release.
public struct CloudAccountAPI: Sendable {
    /// The person's cmux access token, or a throw when signed out.
    public typealias Bearer = @Sendable () async throws -> String
    /// The team the calls are for; nil sends none (the backend then uses the account's own). Throws when the active
    /// team cannot be used (for example a managed-team restriction).
    public typealias Team = @Sendable () async throws -> String?
    /// The `cmux cloud api` child's run: the request on its stdin, its answer line back (a fake in tests).
    public typealias Run = @Sendable (_ input: Data, _ timeout: Duration) async throws -> Data

    /// Where Cloud is mounted on the API origin.
    public static let mount = "v1/cloud/v2"
    /// A person's own control plane (one run on this computer), in place of the API origin's.
    public static let overrideVariable = "CMUX_CLOUD_V2_URL"

    /// The control plane's address, with no trailing slash.
    public let baseURL: URL
    private let buildSpace: CMUXBuildSpaceState
    private let bearer: Bearer
    private let team: Team
    private let timeout: Duration
    private let machineIO: CloudMachineIO?
    private let run: Run?

    /// - Parameters:
    ///   - baseURL: The control plane (``baseURL(apiOrigin:environment:)``).
    ///   - buildSpace: The build's cloud data space; a misconfigured dev build's calls throw before anything is sent.
    ///   - bearer: The person's cmux access token.
    ///   - team: The active team.
    ///   - timeout: How long one call may take (Rust holds it to 1 to 60 s).
    ///   - machineIO: The bundled cmux that runs the daemon's call (``CloudAuth/machineIO``); nil: no call can run.
    ///   - run: Stands in for the `cmux cloud api` child; nil runs ``machineIO``'s.
    public init(baseURL: URL, buildSpace: CMUXBuildSpaceState, bearer: @escaping Bearer, team: @escaping Team,
                timeout: Duration = .seconds(15), machineIO: CloudMachineIO? = nil, run: Run? = nil) {
        self.baseURL = baseURL
        self.buildSpace = buildSpace
        self.bearer = bearer
        self.team = team
        self.timeout = timeout
        self.machineIO = machineIO
        self.run = run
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

    /// One call, `method` on `path` (`v1/account/usage`) with `body` as JSON: the HTTP status and the body as the
    /// backend sent it. Throws when signed out, when the build has no usable data space, for a route Rust does not
    /// send, on a transport failure and past the deadline (``CloudAPIError``), and when ``Team`` throws (before
    /// anything is sent); an HTTP refusal is an answer, not a throw.
    @concurrent public func send(_ method: String, _ path: String, body: Data? = nil) async throws -> (status: Int, body: Data) {
        try buildSpace.check()
        var args: [String: any Sendable] = ["method": method, "path": path, "timeout_ms": Int(timeout / .milliseconds(1))]
        if let body { args["body_json"] = String(decoding: body, as: UTF8.self) }
        // The team is read once, before the daemon: a team that cannot be used throws here and nothing is sent.
        let named = try await team()?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty // a blank team names none
        var daemon = CloudDaemon.workerMachines(baseURL: baseURL, accessToken: bearer, teamID: { named },
                                                machineIO: machineIO, buildSpace: buildSpace)
        daemon.daemonCall = run
        struct Reply: Decodable { var status: Int; var body: String }
        let data = try await daemon.daemon("owner.account", args, timeout: CloudOwnerAPIClient.bound(timeout))
        let reply = try CloudMachineRules().answer(data, as: Reply.self, context: "cloud.owner.account")
        return (reply.status, Data(reply.body.utf8))
    }
}
