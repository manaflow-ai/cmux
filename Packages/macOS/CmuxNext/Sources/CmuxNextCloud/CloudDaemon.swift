public import CMUXAuthCore
public import CmuxNextDaemon
public import Foundation
import CmuxNextCompat

public struct CloudDaemon: Sendable {
    public typealias Tokens = @Sendable () async throws -> (access: String, refresh: String)
    public typealias TeamID = @Sendable () async -> String?

    public let baseURL: URL
    var tokens: Tokens
    private(set) var teamID: TeamID
    let appVersion: String
    /// A tagged dev build's cloud data space (``CloudConfiguration/buildSpace``); a misconfigured dev build's calls throw.
    let buildSpace: CMUXBuildSpaceState
    /// A Worker machines daemon's install token, for the call that takes an install, not a session (``listNetworks()``).
    var installToken: (@Sendable () async throws -> String)?
    /// The sign-in client sends its Stack team with every call (``pinningTeam(_:)`` fixes it); a Worker client keeps its cmux team.
    let sendsStackSession: Bool
    /// The bundled cmux that runs `cmux cloud api` and `cmux carrier secrets`; nil: no cmux is available.
    var machineIO: CloudMachineIO?
    /// The `cmux cloud api` child's run (request on stdin, stdout back); nil: ``machineIO``'s. A test passes its own.
    var daemonCall: (@Sendable (_ input: Data, _ timeout: Duration) async throws -> Data)?

    init(baseURL: URL, tokens: @escaping Tokens, teamID: @escaping TeamID, appVersion: String, sendsStackSession: Bool,
         buildSpace: CMUXBuildSpaceState = .nightly) {
        self.baseURL = baseURL
        self.tokens = tokens
        self.teamID = teamID
        self.appVersion = appVersion
        self.sendsStackSession = sendsStackSession
        self.buildSpace = buildSpace
    }

    /// The sign-in daemon: classic Cloud's origin (``CloudConfiguration/apiBaseURL``) with the Stack session and
    /// team, for sandboxed Runs only; a machine call on it answers 501 at once and runs nothing.
    public init(configuration: CloudConfiguration, tokens: @escaping Tokens, teamID: @escaping TeamID, appVersion: String = "cmux-next") {
        self.init(baseURL: configuration.apiBaseURL, tokens: tokens, teamID: teamID, appVersion: appVersion, sendsStackSession: true,
                  buildSpace: configuration.buildSpace)
    }

    /// Classic cmux.com's `/api/vm` for the person's cmux Cloud classic VMs (`classic.vm`, cmux-cloud-api `classic.rs`):
    /// the build's sign-in web origin (``CloudConfiguration/authWebOrigin``: cmux.com in production), the Stack
    /// session (access and refresh) and team, run by `machineIO`'s `cmux cloud api`. `run` stands in for it in a test.
    public static func classic(configuration: CloudConfiguration, tokens: @escaping Tokens, teamID: @escaping TeamID,
                               machineIO: CloudMachineIO?,
                               run: (@Sendable (_ input: Data, _ timeout: Duration) async throws -> Data)? = nil) -> CloudDaemon {
        var daemon = CloudDaemon(baseURL: configuration.authWebOrigin, tokens: tokens, teamID: teamID, appVersion: "cmux-next",
                                 sendsStackSession: true, buildSpace: configuration.buildSpace)
        daemon.machineIO = machineIO
        daemon.daemonCall = run
        return daemon
    }

    /// The team calls go to now.
    public func currentTeam() async -> String? { await teamID() }

    /// The daemon as one owner credential with no Stack session (the feed's `cloud.owner.op`: the person's session
    /// or this Mac's install token). `run` stands in for the `cmux cloud api` child (a test's); nil: `machineIO`'s.
    public static func owner(baseURL: URL, credential: @escaping @Sendable () async throws -> String,
                             teamID: @escaping TeamID, machineIO: CloudMachineIO?,
                             run: (@Sendable (_ input: Data, _ timeout: Duration) async throws -> Data)? = nil) -> CloudDaemon {
        var daemon = CloudDaemon(baseURL: baseURL, tokens: { (try await credential(), "") }, teamID: teamID,
                                 appVersion: "cmux-next", sendsStackSession: false)
        daemon.machineIO = machineIO
        daemon.daemonCall = run
        return daemon
    }

    /// This daemon with its team fixed to `team`: every request of a create and its retries goes to the same team
    /// whatever the app switches to meanwhile. A Worker client keeps its cmux team: `team` is the app's (Stack) team id.
    public func pinningTeam(_ team: String?) -> CloudDaemon {
        guard sendsStackSession else { return self }
        var copy = self
        copy.teamID = { team }
        return copy
    }

    // MARK: Transport

    /// `cloud.<call>` with `args`: answers its body as JSON, or throws its failure as a ``CloudAPIError``.
    /// No bundled cmux is `transport` ("cmux is not available"); there is no HTTP fallback. `timeout` bounds the
    /// child (a child past it is killed: `timedOut`, since the call may have run).
    /// `auth` is the credential's kind as cmux-cloud-api reads it: `owner` (the Stack session) or `worker`
    /// (this Mac's install token). A misconfigured dev build refuses before anything runs.
    public func daemon(_ call: String, _ args: [String: any Sendable], timeout: Duration, auth: String = "owner", tail: Data? = nil) async throws -> Data {
        try buildSpace.check()
        let run: @Sendable (Data, Duration) async throws -> Data
        if let daemonCall {
            run = daemonCall
        } else if let machineIO {
            run = { input, timeout in try await machineIO.cloudAPI(input, timeout: timeout) }
        } else {
            throw CloudAPIError.transport("cmux is not available")
        }
        let pair: (access: String, refresh: String)
        do { pair = try await tokens() } catch { throw CloudAPIError.notSignedIn }
        var request: [String: any Sendable] = ["call": call, "api": baseURL.absoluteString, "auth": auth, "credential": pair.access,
                                               "app_version": appVersion, "args": args]
        // Stack auth (classic's `/api/vm`) sends the refresh token beside the access token (`X-Stack-Refresh-Token`).
        if auth == "stack", !pair.refresh.isEmpty { request["refresh"] = pair.refresh }
        if let team = await teamID() { request["team"] = team }
        let output: Data
        do {
            var input = try JSONSerialization.data(withJSONObject: request)
            if let tail { input.append(0x0A); input.append(tail) }
            output = try await run(input, timeout)
        } catch let noAnswer as CloudMachineIO.NoAnswer {
            // Never started: nothing ran. Started and then killed or crashed: the call may have run.
            if noAnswer.dispatched { throw CloudAPIError.timedOut("cloud.\(call)") }
            throw CloudAPIError.transport("cmux is not available")
        }
        guard let line = output.split(separator: UInt8(ascii: "\n")).last(where: { !$0.isEmpty }),
              let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
            throw CloudAPIError.transport("cmux did not answer cloud.\(call)")
        }
        guard object["ok"] as? Bool == true else { throw machineIO.noting(Self.daemonFailure(object["error"] as? [String: Any] ?? [:], call: call, baseURL: baseURL), of: call, object["error"]) }
        return try JSONSerialization.data(withJSONObject: object["body"] ?? NSNull(), options: .fragmentsAllowed)
    }
}
