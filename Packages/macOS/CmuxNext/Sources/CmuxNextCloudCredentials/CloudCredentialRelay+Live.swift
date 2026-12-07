public import CMUXAuthCore
public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation
import os

public nonisolated extension CloudCredentialRelay {
    /// One install-bound relay shared by the app provider and private link carrier.
    static func live(identity: MacInstallIdentity, baseURL: URL, buildSpace: CMUXBuildSpaceState, machineIO: CloudMachineIO?, capability: CloudPreApproval? = nil,
                     signedIn: @escaping @Sendable () async -> Bool,
                     allowedOps: @escaping @Sendable () async -> Set<String>,
                     carrierSocket: @escaping CarrierSocket = CloudCredentialRelay.noCarrier) -> CloudCredentialRelay {
        let transport = InstallHTTPTransport(baseURL: baseURL, buildSpace: buildSpace, machineIO: machineIO)
        let headers = identity.requestHeaders
        let backendOrigin = CloudCredentialRelay.normalizedOrigin(baseURL.absoluteString)
        return CloudCredentialRelay(
            // The person's pre-approval rides on every call (cmux-platform#1126); none held, the server checks in full.
            post: { path, body, bearer in
                let approved = capability?.headers(installToken: bearer.token, generation: bearer.generation) ?? [:]
                return try await transport.post(path, json: body, bearer: bearer.token, headers: headers.merging(approved) { $1 })
            },
            // The generation is read before the await: a drop while the token is minted makes this bearer stale.
            // Signed in but not bound yet (the first call of a launch): wait for the bind, well inside the relay's deadline.
            token: {
                let generation = capability?.generation()
                if await signedIn() {
                    return Bearer(token: try await identity.installToken(awaitingBind: .seconds(8)), generation: generation)
                }
                return Bearer(token: try await identity.installToken(), generation: generation)
            },
            invalidate: { capability?.drop(); await identity.invalidate() },
            session: {
                guard await signedIn() else { return Session(signedIn: false, team: nil) }
                // Bill the install token's backend team, never the Stack team ID.
                let token = try? await identity.installToken()
                return Session(signedIn: true, team: token.flatMap(MacInstallIdentity.team(ofToken:)), backend: backendOrigin)
            },
            // The relay's own checks never mint: a relayed op mints once, in its `token` step.
            signedIn: signedIn,
            allowedOps: allowedOps,
            carrierSocket: carrierSocket,
            backendOrigin: backendOrigin,
            tokenTeam: MacInstallIdentity.team(ofToken:))
    }
}

/// The person's signed Cloud pre-approval (cmux-platform#1126) on the relay's calls (Leo, 2026-11-09: "can't we just
/// pre-approve peopel sometimes? the handshakes themsleves take ms, no?"). Rust holds the token for this process and
/// makes every decision (cmux-cloud-start-core `capability`, ops `cloud_capability_header`, `_answer`, `_drop`); this
/// only makes the fetch Rust asks for. A call never waits on it: it goes with the token held, or with none.
public struct CloudPreApproval: Sendable {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")
    private let platform: URL
    private let headers: [String: String]
    private let buildSpace: CMUXBuildSpaceState
    private let machineIO: CloudMachineIO?

    /// `platform`: the origin that serves `POST /v1/cloud/capability`; `headers`: the install's request headers;
    /// `buildSpace`: a tagged dev build's cloud data space (``CloudConfiguration/buildSpace``); `machineIO`: the bundled cmux that sends.
    public init(platform: URL, headers: [String: String], buildSpace: CMUXBuildSpaceState, machineIO: CloudMachineIO?) {
        self.platform = platform
        self.headers = headers
        self.buildSpace = buildSpace
        self.machineIO = machineIO
    }

    /// The account generation, read in the same step as a bearer is captured (before its await); Rust refuses a
    /// call whose bearer was captured before the last drop.
    public func generation() -> Double? {
        struct Reply: Decodable { var generation: Double? }
        let request: JSONValue = .object(["team": .null, "nowMs": .number(Self.nowMs())])
        return CloudStartCore().call("cloud_capability_header", request, as: Reply.self)?.generation
    }

    /// The header for one call made with `installToken`, captured at `generation`; starts the fetch in the background
    /// when Rust says so.
    public func headers(installToken: String, generation: Double?) -> [String: String] {
        struct Reply: Decodable { var header: String?; var fetch: Bool; var fetchId: Double? }
        let team = MacInstallIdentity.team(ofToken: installToken)
        let request: JSONValue = .object(["team": team.map(JSONValue.string) ?? .null, "nowMs": .number(Self.nowMs()),
                                          "generation": generation.map(JSONValue.number) ?? .null])
        guard let reply = CloudStartCore().call("cloud_capability_header", request, as: Reply.self) else { return [:] }
        if reply.fetch, let team { fetch(team: team, installToken: installToken, id: reply.fetchId) }
        return reply.header.map { ["x-cmux-cloud-capability": $0] } ?? [:]
    }

    /// Asks for a token now (sign-in, the person typing in a Cloud composer) unless one is held or in flight.
    public func prefetch(_ identity: MacInstallIdentity) async {
        let generation = generation()
        guard let token = try? await identity.installToken() else { return }
        _ = headers(installToken: token, generation: generation)
    }

    /// The account or team changed, or the install token was refused: nothing is sent until a new token arrives.
    public func drop() { _ = CloudStartCore().call("cloud_capability_drop", JSONValue.object([:]), as: JSONValue.self) }

    /// `id`: Rust's id for this fetch; the answer names it, so an answer from before a drop is told apart by it,
    /// never by its time.
    private func fetch(team: String, installToken: String, id: Double?) {
        let sent = Self.nowMs()
        let transport = InstallHTTPTransport(baseURL: platform, buildSpace: buildSpace, machineIO: machineIO)
        // task-owner: fire and forget; bounded by the transport's own timeout, and its answer only reaches Rust.
        Task { [headers] in
            let answer: (status: Int, body: Data) = (try? await transport.post("v1/cloud/capability", json: Data("{}".utf8), bearer: installToken, headers: headers)) ?? (status: 0, body: Data())
            struct Reply: Decodable { var outcome: String }
            let body = (try? JSONDecoder().decode(JSONValue.self, from: answer.body)) ?? .null
            let request: JSONValue = .object(["team": .string(team), "fetchId": id.map(JSONValue.number) ?? .null,
                                              "sentMs": .number(sent), "nowMs": .number(Self.nowMs()),
                                              "status": .number(Double(answer.status)), "body": body])
            let outcome = CloudStartCore().call("cloud_capability_answer", request, as: Reply.self)?.outcome ?? "unread"
            Self.logger.info("cloud capability: \(outcome, privacy: .public)")
        }
    }

    private static func nowMs() -> Double { (Date().timeIntervalSince1970 * 1000).rounded(.down) }
}
