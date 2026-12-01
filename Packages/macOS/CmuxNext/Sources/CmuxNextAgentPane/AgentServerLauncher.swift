import CryptoKit
public import Darwin
public import Foundation
import os
import Security

/// Spawns `run-server.sh` with a one-line JSON `DesktopBackendBootstrap` payload
/// written to inherited file descriptor 3 (`--bootstrap-fd 3`) and waits until
/// the local HTTP server answers its readiness endpoint.
public nonisolated enum AgentServerLauncher {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-server.launcher")

    public nonisolated struct RunningServer: Equatable, Sendable {
        public let pid: pid_t
        public let port: UInt16
        public let bootstrapToken: String
        public let readinessSecret: String
        public let environment: AgentServerEnvironment

        public var loopbackOrigin: URL {
            URL(string: "http://127.0.0.1:\(port)")!
        }

        public var embedURL: URL {
            URL(string: "http://127.0.0.1:\(port)/?cmuxEmbed=1#token=\(bootstrapToken)")!
        }
    }

    public nonisolated enum Failure: Error, LocalizedError, Equatable, Sendable {
        case missingLauncher
        case portAllocationFailed(String)
        case randomBytesFailed
        case spawnFailed(String)
        case exitedEarly(pid: pid_t, logPath: String)
        case readinessTimedOut(logPath: String)

        public var errorDescription: String? {
            switch self {
            case .missingLauncher:
                return "Bundled cmux agent server (agent-server/run-server.sh) was not found."
            case .portAllocationFailed(let reason):
                return "Unable to allocate a local port for the agent server: \(reason)"
            case .randomBytesFailed:
                return "Unable to generate cryptographic bootstrap credentials."
            case .spawnFailed(let reason):
                return "Unable to launch the cmux agent server: \(reason)"
            case .exitedEarly(_, let logPath):
                return "The cmux agent server exited before becoming ready. See \(logPath)."
            case .readinessTimedOut(let logPath):
                return "Timed out waiting for the cmux agent server to become ready. See \(logPath)."
            }
        }
    }

    /// Bootstrap payload matching `DesktopBackendBootstrap` in `agent-engine`.
    /// `host` is intentionally omitted when `--lan` is passed so the server enables
    /// `privateNetworkOnly` protection while listening on `0.0.0.0`.
    nonisolated struct BootstrapEnvelope: Encodable, Sendable {
        let mode: String
        let noBrowser: Bool
        let port: UInt16
        let t3Home: String
        let desktopBootstrapToken: String
        let desktopReadinessSecret: String
        let tailscaleServeEnabled: Bool
        let tailscaleServePort: UInt16
    }

    /// Starts the local agent server and awaits authenticated HTTP readiness.
    public static func launch(
        _ environment: AgentServerEnvironment,
        readinessTimeout: Duration = .seconds(30)
    ) async throws -> RunningServer {
        try FileManager.default.createDirectory(at: environment.stateHome, withIntermediateDirectories: true)

        let port = try allocateEphemeralPort()
        let bootstrapToken = try randomHexToken(byteCount: 32)
        let readinessSecret = try randomHexToken(byteCount: 32)

        let envelope = BootstrapEnvelope(
            mode: "desktop",
            noBrowser: true,
            port: port,
            t3Home: environment.stateHome.path,
            desktopBootstrapToken: bootstrapToken,
            desktopReadinessSecret: readinessSecret,
            tailscaleServeEnabled: false,
            tailscaleServePort: 443
        )
        var payload = try JSONEncoder().encode(envelope)
        payload.append(0x0A) // single trailing newline for line-based fd 3 reader

        let pid = try spawnProcess(environment: environment, bootstrapJSONLine: payload)
        logger.info("agent-server spawned pid=\(pid) port=\(port) home=\(environment.stateHome.path, privacy: .public)")

        do {
            try await waitUntilReady(
                pid: pid,
                port: port,
                readinessSecret: readinessSecret,
                logPath: environment.logFile.path,
                timeout: readinessTimeout
            )
        } catch {
            terminate(pid: pid)
            throw error
        }

        return RunningServer(
            pid: pid,
            port: port,
            bootstrapToken: bootstrapToken,
            readinessSecret: readinessSecret,
            environment: environment
        )
    }

    /// Terminates a running agent-server process cleanly (`SIGTERM`), reaps it
    /// asynchronously, and escalates to `SIGKILL` if it fails to exit within 2s.
    public static func terminate(pid: pid_t) {
        guard pid > 0 else { return }
        _ = Darwin.kill(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            for _ in 0 ..< 40 {
                let result = Darwin.waitpid(pid, &status, WNOHANG)
                if result == pid || (result == -1 && errno == ECHILD) {
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            _ = Darwin.kill(pid, SIGKILL)
            _ = Darwin.waitpid(pid, &status, 0)
        }
    }

    // MARK: - Spawn helpers

    private static func spawnProcess(
        environment: AgentServerEnvironment,
        bootstrapJSONLine: Data
    ) throws -> pid_t {
        var bootstrapPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&bootstrapPipe) == 0 else {
            throw Failure.spawnFailed(String(cString: strerror(errno)))
        }
        defer {
            if bootstrapPipe[0] >= 0 { Darwin.close(bootstrapPipe[0]) }
            if bootstrapPipe[1] >= 0 { Darwin.close(bootstrapPipe[1]) }
        }
        guard fcntl(bootstrapPipe[0], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(bootstrapPipe[1], F_SETFD, FD_CLOEXEC) == 0 else {
            throw Failure.spawnFailed(String(cString: strerror(errno)))
        }

        let written = bootstrapJSONLine.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return 0 }
            return Darwin.write(bootstrapPipe[1], base, rawBuffer.count)
        }
        guard written == bootstrapJSONLine.count else {
            throw Failure.spawnFailed("unable to write DesktopBackendBootstrap payload to pipe")
        }
        Darwin.close(bootstrapPipe[1])
        bootstrapPipe[1] = -1

        let logFd = Darwin.open(
            environment.logFile.path,
            O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC,
            0o600
        )
        let devNullFd = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
        defer {
            if logFd >= 0 { Darwin.close(logFd) }
            if devNullFd >= 0 { Darwin.close(devNullFd) }
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0,
              posix_spawnattr_init(&attributes) == 0 else {
            throw Failure.spawnFailed("unable to initialize posix_spawn structures")
        }
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }

        if devNullFd >= 0 {
            posix_spawn_file_actions_adddup2(&actions, devNullFd, STDIN_FILENO)
        }
        if logFd >= 0 {
            posix_spawn_file_actions_adddup2(&actions, logFd, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&actions, logFd, STDERR_FILENO)
        }
        // Inherit bootstrap pipe read end strictly on fd 3.
        posix_spawn_file_actions_adddup2(&actions, bootstrapPipe[0], 3)

        let argvStrings = [
            environment.launcherScript.path,
            "--mode", "desktop",
            "--no-browser",
            "--bootstrap-fd", "3",
            "--lan",
            "--t3-home", environment.stateHome.path,
        ]
        var envVars = ProcessInfo.processInfo.environment
        envVars[AgentServerEnvironment.homeEnvKey] = environment.stateHome.path
        envVars[AgentServerEnvironment.telemetryEnvKey] = environment.telemetryEnabled ? "1" : "0"
        let envStrings = envVars.map { "\($0.key)=\($0.value)" }

        let cArgv = argvStrings.map { strdup($0) } + [nil]
        let cEnvp = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { if let ptr { free(ptr) } }
            for ptr in cEnvp { if let ptr { free(ptr) } }
        }

        var childPid: pid_t = 0
        let status = posix_spawn(
            &childPid,
            environment.launcherScript.path,
            &actions,
            &attributes,
            cArgv,
            cEnvp
        )
        guard status == 0 else {
            throw Failure.spawnFailed(String(cString: strerror(status)))
        }
        return childPid
    }

    private static func waitUntilReady(
        pid: pid_t,
        port: UInt16,
        readinessSecret: String,
        logPath: String,
        timeout: Duration
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.0
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var delayMs: UInt64 = 60
        while clock.now < deadline {
            try Task.checkCancellation()
            var waitStatus: Int32 = 0
            let reaped = Darwin.waitpid(pid, &waitStatus, WNOHANG)
            if reaped == pid {
                throw Failure.exitedEarly(pid: pid, logPath: logPath)
            }
            if await probeReadyWithProof(session: session, port: port, readinessSecret: readinessSecret) {
                return
            }
            try await Task.sleep(for: .milliseconds(delayMs))
            delayMs = min(delayMs + 60, 400)
        }
        throw Failure.readinessTimedOut(logPath: logPath)
    }

    /// Verifies that the listener on `127.0.0.1:<port>` belongs to this launch by checking
    /// `GET /.well-known/t3/desktop-readiness?challenge=<hex>` against HMAC-SHA256(readinessSecret, "t3-desktop-readiness:<challenge>").
    private static func probeReadyWithProof(
        session: URLSession,
        port: UInt16,
        readinessSecret: String
    ) async -> Bool {
        guard let challenge = try? randomHexToken(byteCount: 16),
              let url = URL(string: "http://127.0.0.1:\(port)/.well-known/t3/desktop-readiness?challenge=\(challenge)") else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !body.isEmpty else {
                return false
            }
            let expected = expectedReadinessProof(secret: readinessSecret, challenge: challenge)
            return constantTimeEqual(body, expected)
        } catch {
            return false
        }
    }

    static func expectedReadinessProof(secret: String, challenge: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("t3-desktop-readiness:\(challenge)".utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0 ..< a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private static func allocateEphemeralPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw Failure.portAllocationFailed(String(cString: strerror(errno)))
        }
        defer { Darwin.close(fd) }

        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw Failure.portAllocationFailed(String(cString: strerror(errno)))
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &boundLen)
            }
        }
        guard nameResult == 0 else {
            throw Failure.portAllocationFailed(String(cString: strerror(errno)))
        }
        return UInt16(bigEndian: bound.sin_port)
    }

    private static func randomHexToken(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw Failure.randomBytesFailed
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
