import CmuxNextCloud
import CmuxNextProcessEnvironment
import CmuxNextRemote
public import Foundation

/// The route and completed WireGuard config returned by classic's attach and
/// enroll calls. The VM id is kept outside this value so callers cannot
/// accidentally replace the immutable machine identity with a daemon session.
public struct ClassicCloudMachineRoute: Sendable, Equatable {
    public let route: String
    public let wireguardConfig: String

    public init(route: String, wireguardConfig: String) {
        self.route = route
        self.wireguardConfig = wireguardConfig
    }
}

public enum ClassicCloudMachineLinkError: Error, Sendable, Equatable, CustomStringConvertible {
    case notConfigured
    case invalidRoute
    case missingBinary(String)
    case process(String)
    case stopped

    public var description: String {
        switch self {
        case .notConfigured: "classic Cloud VM link is not configured"
        case .invalidRoute: "classic Cloud VM returned an invalid remote route"
        case .missingBinary(let path): "cmux-tui not found at \(path)"
        case .process(let message): message
        case .stopped: "classic Cloud VM link was stopped"
        }
    }
}

/// Owns the classic VM's local WireGuard hub and its reconnecting remote
/// client. The daemon talks to the client's Unix socket, so reconnects do not
/// replace the app's `DaemonService` or the classic VM's stable id.
public actor ClassicCloudMachineLink {
    public nonisolated let machineID: String
    private let binary: URL
    private let paths: CloudPaths
    private let environment: [String: String]
    private var route: ClassicCloudMachineRoute?
    private var hub: ChildProcess?
    private var client: ChildProcess?
    private var hubToken: String?
    private var socket: String?
    private var generation = 0
    private var startup: Task<String, any Error>?
    private var startupGeneration: Int?

    public static func make(machineID: String, binary: URL, pathsRoot: URL) -> ClassicCloudMachineLink {
        ClassicCloudMachineLink(machineID: machineID, binary: binary, paths: CloudPaths(root: pathsRoot), environment: ProcessInfo.processInfo.environment)
    }

    init(machineID: String, binary: URL, paths: CloudPaths, environment: [String: String]) {
        self.machineID = machineID
        self.binary = binary
        self.paths = paths
        self.environment = environment
    }

    /// Replaces the attach result. A new route tears down the old helper pair
    /// before the next endpoint request starts it, avoiding a stale VM session.
    public func configure(_ route: ClassicCloudMachineRoute) {
        guard self.route != route else { return }
        generation += 1
        startup?.cancel()
        startup = nil
        startupGeneration = nil
        stopChildren()
        self.route = route
        socket = nil
    }

    public func configuredRoute() -> ClassicCloudMachineRoute? { route }

    /// Starts or resumes the helper pair and returns the local daemon socket.
    /// `DaemonService.start(remote:)` can call this closure again after a
    /// daemon disconnect, which reuses the hub and starts a fresh client when
    /// the previous client exited.
    public func socketPath() async throws -> String {
        if let startup, startupGeneration == generation { return try await startup.value }
        let attempt = generation
        let task = Task { [weak self] () throws -> String in
            guard let self else { throw ClassicCloudMachineLinkError.stopped }
            return try await self.startNow(generation: attempt)
        }
        startup = task
        startupGeneration = attempt
        do {
            let value = try await task.value
            if startupGeneration == attempt { startup = nil; startupGeneration = nil }
            return value
        } catch {
            if startupGeneration == attempt { startup = nil; startupGeneration = nil }
            throw error
        }
    }

    private func startNow(generation attempt: Int) async throws -> String {
        guard let route else { throw ClassicCloudMachineLinkError.notConfigured }
        if let socket, client?.isRunning == true, FileManager.checked.fileExists(atPath: socket) { return socket }
        guard FileManager.checked.isExecutableFile(atPath: binary.path) else {
            throw ClassicCloudMachineLinkError.missingBinary(binary.path)
        }
        try paths.prepare()
        do {
            let hubSocket = paths.linkSocket(machineID: "classic-hub:" + machineID)
            if hub == nil || hub?.isRunning != true {
                unlink(hubSocket)
                let token = Self.makeToken()
                let input = Data((token + "\n" + route.wireguardConfig).utf8)
                let process = ChildProcess(executable: binary,
                                           arguments: ["wg", "hub", "--config", "-", "--socket", hubSocket,
                                                       "--client-token-stdin", "--exit-with-parent"],
                                           environment: environment, input: input)
                hub = process
                hubToken = token
                try process.start()
                _ = try await process.firstLine(within: .seconds(45), label: "classic Cloud WireGuard hub") {
                    if case .hubReady = CloudLinkEvent.parse($0) { return true }
                    return false
                }
                guard generation == attempt else { throw ClassicCloudMachineLinkError.stopped }
                watchHub(process, generation: attempt)
                try await startClient(route: route.route, hubSocket: hubSocket, token: token, generation: attempt)
            } else if client == nil || client?.isRunning != true {
                guard let token = hubToken else {
                    throw ClassicCloudMachineLinkError.process("classic Cloud VM tunnel hub lost its client token")
                }
                try await startClient(route: route.route, hubSocket: hubSocket, token: token, generation: attempt)
            }
            guard let socket, client?.isRunning == true else {
                throw ClassicCloudMachineLinkError.process("classic Cloud VM remote client did not return a local socket")
            }
            return socket
        } catch is CancellationError {
            if self.generation == attempt { stopChildren() }
            throw CancellationError()
        } catch let error as ClassicCloudMachineLinkError {
            if self.generation == attempt { stopChildren() }
            throw error
        } catch {
            if generation == attempt { stopChildren() }
            throw ClassicCloudMachineLinkError.process(String(describing: error))
        }
    }

    /// Stops both helpers. Their `--exit-with-parent` flags are a safety net,
    /// but explicit teardown closes the remote session promptly on sign-out or
    /// when a classic VM is removed.
    public func disconnect() {
        generation += 1
        startup?.cancel()
        startup = nil
        startupGeneration = nil
        stopChildren()
        socket = nil
    }

    /// The running link's own requests (its port forwards); nil while no link runs.
    func linkAdmin() -> SSHLinkAdmin? { client?.isRunning == true ? socket.map { SSHLinkAdmin(localSocket: $0) } : nil }

    public func output() -> String? {
        let text = client?.stderrText ?? hub?.stderrText ?? ""
        return text.isEmpty ? nil : text
    }

    private func startClient(route: String, hubSocket: String, token: String, generation: Int) async throws {
        guard !route.isEmpty, URL(string: route)?.scheme != nil else { throw ClassicCloudMachineLinkError.invalidRoute }
        let localSocket = paths.linkSocket(machineID: "classic-client:" + machineID)
        unlink(localSocket)
        let process = ChildProcess(executable: binary,
                                   arguments: ["remote", "connect", route, "--headless", "--json",
                                               "--state-dir", paths.linkState.path,
                                               "--local-socket", localSocket, "--wireguard-hub", hubSocket,
                                               "--wireguard-hub-token-stdin", "--carrier", "--vm-kind", "owner",
                                               "--exit-with-parent"],
                                   environment: environment, input: Data((token + "\n").utf8))
        client = process
        try process.start()
        let connected = try await process.firstLine(within: .seconds(180), label: "classic Cloud remote client") {
            if case .connected(let socket) = CloudLinkEvent.parse($0) { return socket }
            return nil
        }
        guard self.generation == generation else {
            process.terminate()
            throw ClassicCloudMachineLinkError.stopped
        }
        socket = connected
        watchClient(process, generation: generation)
    }

    private func watchClient(_ process: ChildProcess, generation: Int) {
        Task { [weak self] in
            _ = await process.waitForExit()
            guard let self else { return }
            await self.clientExited(process, generation: generation)
        }
    }

    private func watchHub(_ process: ChildProcess, generation: Int) {
        Task { [weak self] in
            _ = await process.waitForExit()
            guard let self else { return }
            await self.hubExited(process, generation: generation)
        }
    }

    private func clientExited(_ process: ChildProcess, generation: Int) {
        guard client === process, self.generation == generation else { return }
        client = nil
        socket = nil
    }

    private func hubExited(_ process: ChildProcess, generation: Int) {
        guard hub === process, self.generation == generation else { return }
        client?.terminate()
        client = nil
        hub = nil
        hubToken = nil
        socket = nil
    }

    private func stopChildren() {
        client?.terminate()
        hub?.terminate()
        client = nil
        hub = nil
        hubToken = nil
        socket = nil
    }

    private static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<24).map { _ in String(format: "%02x", generator.next() & 0xff) }.joined()
    }
}

private nonisolated func unlink(_ path: String) {
    try? FileManager.checked.removeItem(atPath: path)
}
