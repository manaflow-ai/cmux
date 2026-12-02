public import CmuxNextDaemon
public import Foundation

/// One `cmux carrier dial --machine <vm_id> --service <service>` (design/cloud-carrier.md), run by the
/// bundled `cmux-tui` as a stdio bridge (``DaemonBridge``) with the platform origin, the person's
/// access token and the machine's team in its environment. Its stderr starts with one JSON answer line;
/// on `ok` its stdin and stdout carry the service. The dial resumes a paused machine, waits out its
/// park and writes its own `<state dir>/carrier/connect.log`; the app only spawns it.
/// - `desktop`: the machine's `cmux-rd` host (`cmux.rd/1`), which serves only the owner's grant.
/// - `mux`: the machine daemon's `cmux.protocol/2` lines; a Cloud session runs it through one
///   `cmux carrier serve` (``CloudCarrierServe``, run by `cmux carrier supervise`), which dials once per
///   connection to its socket.
public struct CloudCarrierDial: Equatable, Sendable {
    /// The carrier service a dial opens.
    public enum Service: String, Sendable {
        case desktop, mux
    }

    /// The dial's one deadline (the carrier's default): a paused machine resumes and registers inside it.
    static let deadlineMs = 180_000
    /// ``DaemonBridge`` waits for the answer line this much past the dial's deadline, so the dial's own
    /// refusal (`parked_timeout`) arrives instead of the bridge's "no answer".
    static let answerSlackMs = 2_000
    /// A daemon connection through `carrier serve`: its handshake and first connection wait out the
    /// carrier's dial of a cold machine, which serve allows 180 s per connection.
    public static let handshakeDeadline: Duration = .milliseconds(deadlineMs + answerSlackMs)

    /// The machine's id (`vm_…`).
    public let machine: String
    public let service: Service

    /// Nil for an empty id or one with characters an id never has.
    public init?(machine: String, service: Service) {
        guard !machine.isEmpty, machine.utf8.count <= 128,
              machine.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x7a).contains($0) || (0x41...0x5a).contains($0) || $0 == 0x5f || $0 == 0x2d })
        else { return nil }
        self.machine = machine
        self.service = service
    }

    /// The bridge's fixed argv (after the bundled `cmux-tui`).
    public var arguments: [String] {
        ["carrier", "dial", "--machine", machine, "--service", service.rawValue, "--deadline-ms", String(Self.deadlineMs)]
    }

    /// The dial's credential: `CMUX_CLOUD_API_URL` (the platform origin), `CMUX_CLOUD_ACCESS_TOKEN`, and
    /// `CMUX_CLOUD_TEAM` (the machine's team, sent as `x-cmux-team`) when the record names one; and
    /// `CMUX_TUI_STATE_DIR`, the build's daemon state directory (``DaemonLauncher/appNames(build:applicationSupport:log:)``),
    /// under which the dial writes `carrier/connect.log`.
    public static func environment(platform: URL, accessToken: String, team: String?, stateDirectory: URL? = nil) -> [String: String] {
        var environment = ["CMUX_CLOUD_API_URL": platform.absoluteString, "CMUX_CLOUD_ACCESS_TOKEN": accessToken]
        if let team, !team.isEmpty { environment["CMUX_CLOUD_TEAM"] = team }
        if let stateDirectory { environment["CMUX_TUI_STATE_DIR"] = stateDirectory.path }
        return environment
    }

    /// The bridge of one dial through the bundled `cli`: it waits for the answer line as long as the dial's deadline.
    /// A desktop dial also writes its progress lines before the answer (`CMUX_CARRIER_PROGRESS=1`): the step it
    /// waits on and how long is left, in the dial's own words, for the connecting card.
    public func bridge(cli: URL, environment: [String: String]) -> DaemonBridge {
        var environment = environment
        if service == .desktop { environment["CMUX_CARRIER_PROGRESS"] = "1" }
        return DaemonBridge(executable: cli.path, arguments: arguments, environment: environment,
                            replyTimeoutMs: Int32(Self.deadlineMs + Self.answerSlackMs))
    }

    /// `cmux carrier supervise`'s argv: the session's `cmux carrier serve` (a 0600 socket at `socket` that dials
    /// this machine's `mux` once per connection it accepts) and its whole lifecycle (``CloudCarrierServe``).
    public func superviseArguments(socket: String) -> [String] {
        ["carrier", "supervise", "--machine", machine, "--socket", socket]
    }

    /// A failed carrier socket ask of the Cloud app server (``CloudCredentialRelay/carrierSocketOp``) as the
    /// carrier step the server maps (first-party-apps/cloud/server/src/link/dial.rs): the code a refused
    /// start named, else `unavailable`. The message is the error's wording; no credential is in either.
    public static func carrierRefusal(_ error: any Error) -> CloudCredentialRelay.CarrierRefusal {
        let text = (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
        switch error as? CloudLinkError {
        case .failed(let code, let message)?:
            return .init(code: code, message: message.isEmpty ? text : message, retryable: code != "bad_request")
        case .helperRefused(let code, let message)?:
            // Asking again starts a helper that refuses the same way: only the person's Retry, after a fix, helps.
            return .init(code: code, message: message.isEmpty ? text : message, retryable: false)
        case .disconnected(let reason)? where reason == "relay":
            return .init(code: "relay", message: text, retryable: true)
        case .notUp(let state)? where state == "parked_timeout":
            return .init(code: "parked_timeout", message: text, retryable: true)
        case .helperNotRunning(let reason)?:
            return .init(code: "unavailable", message: reason.isEmpty ? text : reason, retryable: true)
        default:
            return .init(code: "unavailable", message: text, retryable: true)
        }
    }

    /// One machine's carrier for the signed-in person: the bundled CLI and the environment each child reads
    /// as it starts (a fresh access token), for the desktop dial and the session's `carrier serve`. A desktop
    /// connector made with ``CloudCarrierStreams`` holds its dials and streams there, fenced at the
    /// generation it was made in.
    public struct Connector: Sendable {
        /// The bundled `cmux-tui`.
        public let cli: URL
        public let dial: CloudCarrierDial
        public let environment: @Sendable () async throws -> [String: String]
        /// Where ``open()`` holds its dial child and stream, and the end it was made after.
        let streams: CloudCarrierStreams?
        let generation: Int
        let machineGeneration: Int
        /// Rebuilds the token environment after a machine-only carrier fence. The original environment
        /// closure captures the generation it was created with, so retaining it would fence every reconnect.
        private let environmentFactory: @Sendable (Int, Int) -> @Sendable () async throws -> [String: String]
        /// The `carrier supervise-hub` a serve opens its supervisor's session on (``CloudCarrierStreams``
        /// owns it); nil: the serve starts its own `carrier supervise`.
        let hub: CloudCarrierHub?

        /// Nil without the bundled CLI or for an id that is not a machine's.
        /// `stateDirectory`: the build's daemon state directory (nil: cmux-tui's default).
        /// Its children get a token only for the account signed in when it was made: after a sign-out or an
        /// account or team switch (or an end of `streams`), ``environment`` throws ``fenced``, so a carrier
        /// of the old account never gets the new account's token.
        @MainActor
        public init?(machine: String, service: Service, cli: URL?, auth: CloudAuth, platform: URL, team: String?, stateDirectory: URL?,
                     streams: CloudCarrierStreams? = nil) {
            guard let cli, let dial = CloudCarrierDial(machine: machine, service: service) else { return nil }
            let (generation, machineGeneration, account) = (streams?.generation ?? 0, streams?.generation(for: machine) ?? 0, auth.accountKey)
            let factory: @Sendable (Int, Int) -> @Sendable () async throws -> [String: String] = { generation, machineGeneration in
                {
                    let current: @Sendable () async -> Bool = {
                        await auth.accountKey == account && (streams?.generation ?? 0) == generation &&
                            (streams?.generation(for: machine) ?? 0) == machineGeneration
                    }
                    guard await current() else { throw Self.fenced }
                    let access: String
                    do { access = try await auth.tokens().access } catch { if await current() { throw error }; throw Self.fenced }
                    // Checked again after the read: a switch during it hands the token to no one.
                    guard await current() else { throw Self.fenced }
                    return CloudCarrierDial.environment(platform: platform, accessToken: access, team: team, stateDirectory: stateDirectory)
                }
            }
            (self.cli, self.dial, self.streams, self.generation, self.machineGeneration, self.environmentFactory) =
                (cli, dial, streams, generation, machineGeneration, factory)
            hub = streams?.hub(cli: cli)
            environment = factory(generation, machineGeneration)
        }

        init(cli: URL, dial: CloudCarrierDial, streams: CloudCarrierStreams? = nil, hub: CloudCarrierHub? = nil,
             environment: @escaping @Sendable () async throws -> [String: String]) {
            let generation = streams?.generation ?? 0
            let machineGeneration = streams?.generation(for: dial.machine) ?? 0
            (self.cli, self.dial, self.streams, self.hub, self.environment, self.generation, self.machineGeneration) =
                (cli, dial, streams, hub, environment, generation, machineGeneration)
            environmentFactory = { _, _ in environment }
        }

        /// Rebinds this machine's serve to the current machine generation after a daemon restart.
        func refreshed() -> Self {
            let generation = streams?.generation ?? self.generation
            let machineGeneration = streams?.generation(for: dial.machine) ?? self.machineGeneration
            return Self(cli: cli, dial: dial, streams: streams, hub: hub,
                        environment: environmentFactory(generation, machineGeneration), generation: generation,
                        machineGeneration: machineGeneration, environmentFactory: environmentFactory)
        }

        private init(cli: URL, dial: CloudCarrierDial, streams: CloudCarrierStreams?, hub: CloudCarrierHub?,
                     environment: @escaping @Sendable () async throws -> [String: String], generation: Int,
                     machineGeneration: Int,
                     environmentFactory: @escaping @Sendable (Int, Int) -> @Sendable () async throws -> [String: String]) {
            (self.cli, self.dial, self.streams, self.hub, self.environment, self.generation, self.machineGeneration,
             self.environmentFactory) = (cli, dial, streams, hub, environment, generation, machineGeneration, environmentFactory)
        }

        /// An account end is terminal for this connector. A machine end is restartable by a serve,
        /// which rebuilds its connector before the next socket request.
        var isAccountFenced: Bool { streams.map { $0.generation != generation } ?? false }
        var isMachineFenced: Bool { streams.map { $0.generation(for: dial.machine) != machineGeneration } ?? false }

        /// An end of ``streams`` came after this connector was made.
        var isFenced: Bool {
            isAccountFenced || isMachineFenced
        }

        /// The refusal of an open an end of ``streams`` fenced.
        static let fenced = CloudLinkError.disconnected(reason: "closed")

        /// Runs one dial and returns the connected stream; throws why the carrier refused it, or ``fenced``
        /// once ``CloudCarrierStreams/endAll()`` ran after this connector was made (the dial child, if one
        /// started, is killed then). `progress` gets the dial's progress text while it dials (a desktop dial's).
        public func open(progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> CloudCarrierStream {
            let (streams, generation, machineGeneration) = (self.streams, self.generation, self.machineGeneration)
            // A fenced open asks for no token and spawns nothing.
            guard !isFenced else { throw Self.fenced }
            let bridge = dial.bridge(cli: cli, environment: try await environment())
            guard !isFenced else { throw Self.fenced }
            let (stream, id) = try await Task.detached(priority: .userInitiated) { () throws -> (DaemonBridgeStream, Int?) in
                var id: Int?
                do {
                    let stream = try bridge.openStream(spawned: { kill in
                        id = streams?.hold(generation: generation, machine: dial.machine, machineGeneration: machineGeneration, stop: kill)
                    },
                                                       progress: progress)
                    return (stream, id)
                } catch {
                    if let id { streams?.release(id) }
                    if let streams, streams.generation != generation || streams.generation(for: dial.machine) != machineGeneration { throw Self.fenced }
                    throw error
                }
            }.value
            guard let streams else { return CloudCarrierStream(stream: stream) }
            // The dial child became a stream: an end now closes the stream (an end that came first already
            // killed the child, which may have answered just before).
            guard let id, streams.replace(id, stop: { [weak stream] in stream?.close() }) else {
                stream.close()
                throw Self.fenced
            }
            return CloudCarrierStream(stream: stream) { streams.release(id) }
        }
    }
}
