public import CMUXAuthCore
public import Foundation

/// The person's own calls on the cmux-next API Worker (`ownerAPIBaseURL`; cx-kvmz), outside the op path: the
/// GitHub App routes and the Slack integration.
///
/// Every call but the keyed start is the daemon's `cloud.owner.*` (cmux-cloud-api `owner.rs`, through the bundled
/// cmux's `cmux cloud api`; ``daemon(_:_:timeout:)``): the requests, their deadlines and every refusal's reading are
/// Rust's, and this type only forwards.
public struct CloudOwnerAPIClient: Sendable {
    public typealias AccessToken = @Sendable () async throws -> String
    /// The cmux team (`team_…`) whose machine this is: the install token's team claim.
    public typealias TeamID = @Sendable () async -> String?

    public let baseURL: URL
    let accessToken: AccessToken
    let teamID: TeamID
    /// A tagged dev build's cloud data space (``CloudConfiguration/buildSpace``); none for nightly; a misconfigured dev build's requests throw.
    let buildSpace: CMUXBuildSpaceState

    /// The bundled cmux that runs the daemon's calls (``CloudAuth/machineIO``); nil: they answer "cmux is not available".
    let machineIO: CloudMachineIO?
    /// The `cmux cloud api` child's run (request on stdin, stdout back); nil: ``machineIO``'s. A test passes its own.
    var daemonCall: (@Sendable (_ input: Data, _ timeout: Duration) async throws -> Data)?

    public init(baseURL: URL, accessToken: @escaping AccessToken, teamID: @escaping TeamID, buildSpace: CMUXBuildSpaceState,
                machineIO: CloudMachineIO? = nil) {
        self.baseURL = baseURL
        self.accessToken = accessToken
        self.teamID = teamID
        self.buildSpace = buildSpace
        self.machineIO = machineIO
    }

    /// `cloud.<call>` with `args` on the daemon, as this person (`auth: owner`) in ``teamID``'s team: its body as JSON,
    /// or its failure as a ``CloudAPIError`` (``CloudDaemon/daemon(_:_:timeout:)``). `timeout` bounds the child; a
    /// misconfigured dev build refuses before anything runs.
    func daemon(_ call: String, _ args: [String: any Sendable], timeout: Duration, tail: Data? = nil) async throws -> Data {
        try buildSpace.check()
        let accessToken = accessToken
        var client = CloudDaemon.workerMachines(baseURL: baseURL, accessToken: { try await accessToken() }, teamID: teamID,
                                                   machineIO: machineIO, buildSpace: buildSpace)
        client.daemonCall = daemonCall
        return try await client.daemon(call, args, timeout: timeout, tail: tail)
    }

    /// The daemon's bound for a call whose own deadline (Rust's) is `deadline`: its answer comes back before the child is killed.
    static func bound(_ deadline: Duration) -> Duration { deadline + .seconds(10) }
}

/// The Slack integration's calls (Settings' Slack page): cmux-cloud-api's `owner.slack` and `owner.slack_awake`
/// (`slack.rs`) send them, wait 20 s and check the answers; the app only names the call.
extension CloudDaemon {
    /// One of the three fixed Slack routes by its HTTP method (`GET` the connection, `POST` an install link,
    /// `DELETE` the connection, answered `{}`), or "use your own bot name" (`ownBot`: `POST /v1/slack/apps`).
    /// Sent with this Mac's install token (auth `worker`). The configuration token goes to the daemon on stdin, in this
    /// one request; nothing here stores, caches or logs it, and a refusal of it carries no text the service wrote.
    public func slackRequest(method: String, ownBot: (configToken: String, name: String?)? = nil) async throws -> Data {
        var args: [String: any Sendable]
        if let ownBot {
            args = ["route": "create_app", "configToken": ownBot.configToken]
            if let name = ownBot.name { args["name"] = name }
        } else {
            switch method {
            case "GET": args = ["route": "connection"]
            case "POST": args = ["route": "install_link"]
            case "DELETE": args = ["route": "disconnect"]
            default: throw CloudAPIError.transport("unsupported Slack request method")
            }
        }
        return try await daemon("owner.slack", args, timeout: CloudOwnerAPIClient.bound(.seconds(20)), auth: "worker")
    }

    /// RFD 0123's owner setting: `GET /v1/chiefs/<chief>/slack-awake?days=7` when `allowance` is nil, else `PUT`
    /// `{allowance_seconds}` (`.some(nil)`: back to the 2 h default), with the person's own Stack session (auth `owner`).
    /// `chief` is an `agent_` id; anything else never leaves the app. Answers the reply's `value`.
    public func slackAwake(chief: String, allowance: Int?? = nil) async throws -> Data {
        guard Self.isChiefID(chief) else { throw CloudAPIError.transport("not a Chief id") }
        var args: [String: any Sendable] = ["chief": chief]
        if case .some(let seconds) = allowance { args["allowance"] = seconds.map { $0 as any Sendable } ?? NSNull() }
        return try await daemon("owner.slack_awake", args, timeout: CloudOwnerAPIClient.bound(.seconds(20)), auth: "owner")
    }

    /// A Chief id: `agent_` and 26 Crockford base32 digits (cmux-cloud-api checks it again).
    static func isChiefID(_ id: String) -> Bool {
        id.range(of: #"^agent_[0-9A-HJKMNP-TV-Z]{26}$"#, options: .regularExpression) != nil
    }
}
