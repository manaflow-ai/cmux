public import Foundation
import Observation
import os

/// A minted mobile pairing link for scanning on iPhone over LAN or Tailscale.
public nonisolated struct AgentServerPairingLink: Equatable, Sendable {
    /// Deep link encoded in the QR code: `cmux://pair?pairingUrl=http://<host>:<port>/pair#token=<cred>`.
    public let deepLinkURL: URL
    /// Underlying HTTP pairing URL: `http://<host>:<port>/pair#token=<cred>`.
    public let pairingHTTPURL: URL
    /// Resolved LAN or Tailscale host (e.g. `100.x.y.z` or `192.168.x.y`).
    public let host: String
    /// Bound port of the local agent server.
    public let port: UInt16
    /// Expiration timestamp if returned by the server.
    public let expiresAt: String?

    public var hostDisplay: String {
        "\(host):\(port)"
    }
}

/// Supervises the per-build cmux `agent-server` child process, hands embed URLs
/// to `AgentPaneView`, and mints LAN/Tailscale pairing links for cmux iOS.
@Observable
@MainActor
public final class AgentServerHost {
    public static let shared = AgentServerHost()

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-server.host")

    public nonisolated enum State: Equatable, Sendable {
        case stopped
        case starting
        case running(AgentServerLauncher.RunningServer)
        case failed(String)
    }

    public private(set) var state: State = .stopped
    /// Supplies cmux's telemetry consent value (`true` -> `CMUX_TELEMETRY_ENABLED=1`).
    public var telemetryConsentProvider: @MainActor () -> Bool = { false }

    private var startupTask: Task<AgentServerLauncher.RunningServer, any Error>?
    private var launchGeneration: UInt64 = 0
    private var exitSource: (any DispatchSourceProcess)?
    private var cachedAccessToken: String?
    private var accessTokenTask: Task<String, any Error>?

    public init() {}

    /// Current running server if healthy.
    public var runningServer: AgentServerLauncher.RunningServer? {
        if case .running(let server) = state { return server }
        return nil
    }

    /// Loopback origin (`http://127.0.0.1:<port>`) when running.
    public var loopbackOrigin: URL? {
        runningServer?.loopbackOrigin
    }

    /// Embed URL loaded directly by `AgentPaneView` for the trajectory-only
    /// chat pane (no T3 sidebar or workspace chrome):
    /// `http://127.0.0.1:<port>/?cmuxEmbed=1[&cwd=...][&threadId=...]#token=<desktopBootstrapToken>`.
    public func embedURL(cwd: String? = nil, threadId: String? = nil) -> URL? {
        guard let server = runningServer else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(server.port)
        components.path = "/"
        var queryItems = [URLQueryItem(name: "cmuxEmbed", value: "1")]
        if let cwd, !cwd.isEmpty {
            queryItems.append(URLQueryItem(name: "cwd", value: cwd))
        }
        if let threadId, !threadId.isEmpty {
            queryItems.append(URLQueryItem(name: "threadId", value: threadId))
        }
        components.queryItems = queryItems
        components.fragment = "token=\(server.bootstrapToken)"
        return components.url
    }

    /// Ensures the local `agent-server` is running, coalescing concurrent callers.
    public func ensureRunning() async throws -> AgentServerLauncher.RunningServer {
        if case .running(let server) = state {
            return server
        }
        if let existing = startupTask {
            return try await existing.value
        }

        let telemetryEnabled = telemetryConsentProvider()
        guard let env = AgentServerEnvironment.resolve(telemetryEnabled: telemetryEnabled) else {
            let error = AgentServerLauncher.Failure.missingLauncher
            state = .failed(error.localizedDescription)
            throw error
        }

        launchGeneration &+= 1
        let generation = launchGeneration
        state = .starting
        cachedAccessToken = nil
        accessTokenTask?.cancel()
        accessTokenTask = nil

        let task = Task<AgentServerLauncher.RunningServer, any Error> {
            try await AgentServerLauncher.launch(env)
        }
        startupTask = task
        do {
            let server = try await task.value
            guard launchGeneration == generation, !Task.isCancelled else {
                AgentServerLauncher.terminate(pid: server.pid)
                throw CancellationError()
            }
            startupTask = nil
            state = .running(server)
            watchChildExit(pid: server.pid, generation: generation)
            Self.logger.info("agent-server ready on 127.0.0.1:\(server.port)")
            return server
        } catch {
            if launchGeneration == generation {
                startupTask = nil
                if !(error is CancellationError) {
                    state = .failed(error.localizedDescription)
                    Self.logger.error("agent-server failed to start: \(error.localizedDescription, privacy: .public)")
                }
            }
            throw error
        }
    }

    /// Stops the supervised `agent-server` child process cleanly.
    public func stop() {
        launchGeneration &+= 1
        startupTask?.cancel()
        startupTask = nil
        accessTokenTask?.cancel()
        accessTokenTask = nil
        cachedAccessToken = nil
        exitSource?.cancel()
        exitSource = nil
        if case .running(let server) = state {
            AgentServerLauncher.terminate(pid: server.pid)
        }
        state = .stopped
    }

    private func watchChildExit(pid: pid_t, generation: UInt64) {
        exitSource?.cancel()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            var waitStatus: Int32 = 0
            _ = Darwin.waitpid(pid, &waitStatus, WNOHANG)
            MainActor.assumeIsolated {
                guard let self else { return }
                source.cancel()
                guard self.launchGeneration == generation else { return }
                self.exitSource = nil
                self.cachedAccessToken = nil
                self.accessTokenTask?.cancel()
                self.accessTokenTask = nil
                if case .running(let server) = self.state, server.pid == pid {
                    Self.logger.error("agent-server pid=\(pid) exited unexpectedly (status=\(waitStatus))")
                    self.state = .stopped
                }
            }
        }
        exitSource = source
        source.resume()
    }

    /// Mints a short-lived pairing credential via `POST /api/auth/pairing-token`
    /// and formats `cmux://pair?pairingUrl=http://<lan-or-tailscale-ip>:<port>/pair#token=<cred>`
    /// for scanning on iPhone over LAN or Tailscale.
    public func mintPairingLink(label: String = "iPhone") async throws -> AgentServerPairingLink {
        let server = try await ensureRunning()
        let accessToken = try await ensureAccessToken(for: server)

        let endpoint = server.loopbackOrigin.appendingPathComponent("api/auth/pairing-token")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["label": label])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PairingError.invalidResponse
        }
        if http.statusCode == 401 {
            // Re-exchange bootstrap token once in case access token expired.
            cachedAccessToken = nil
            let refreshed = try await ensureAccessToken(for: server)
            request.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
            let (retryData, retryResponse) = try await URLSession.shared.data(for: request)
            guard let retryHTTP = retryResponse as? HTTPURLResponse,
                  (200 ..< 300).contains(retryHTTP.statusCode) else {
                throw PairingError.httpStatus((retryResponse as? HTTPURLResponse)?.statusCode ?? -1)
            }
            return try Self.decodePairingLink(from: retryData, port: server.port)
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw PairingError.httpStatus(http.statusCode)
        }
        return try Self.decodePairingLink(from: data, port: server.port)
    }

    public nonisolated enum PairingError: Error, LocalizedError, Equatable, Sendable {
        case invalidResponse
        case httpStatus(Int)
        case missingCredential
        case invalidURL
        case noReachableNetwork

        public var errorDescription: String? {
            switch self {
            case .invalidResponse:
                return "Agent server returned an invalid pairing response."
            case .httpStatus(let code):
                return "Agent server pairing request failed (HTTP \(code))."
            case .missingCredential:
                return "Agent server did not return a pairing credential."
            case .invalidURL:
                return "Unable to construct mobile pairing URL."
            case .noReachableNetwork:
                return "No LAN or Tailscale IP address found on this Mac. Connect to Wi-Fi, Ethernet, or Tailscale to pair your iPhone."
            }
        }
    }

    // MARK: - Auth token exchange

    private func ensureAccessToken(for server: AgentServerLauncher.RunningServer) async throws -> String {
        if let cached = cachedAccessToken, !cached.isEmpty {
            return cached
        }
        if let inflight = accessTokenTask {
            return try await inflight.value
        }

        let tokenEndpoint = server.loopbackOrigin.appendingPathComponent("oauth/token")
        let bootstrapToken = server.bootstrapToken
        let task = Task<String, any Error> {
            var request = URLRequest(url: tokenEndpoint)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

            let fields: [(String, String)] = [
                ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
                ("subject_token", bootstrapToken),
                ("subject_token_type", "urn:t3:params:oauth:token-type:environment-bootstrap"),
                ("requested_token_type", "urn:ietf:params:oauth:token-type:access_token"),
            ]
            request.httpBody = Self.encodeFormURLEncoded(fields).data(using: .utf8)

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                throw PairingError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
            }
            struct TokenResponse: Decodable {
                let access_token: String
            }
            let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
            return decoded.access_token
        }
        accessTokenTask = task
        do {
            let token = try await task.value
            accessTokenTask = nil
            cachedAccessToken = token
            return token
        } catch {
            accessTokenTask = nil
            throw error
        }
    }

    private static func encodeFormURLEncoded(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    private static func decodePairingLink(from data: Data, port: UInt16) throws -> AgentServerPairingLink {
        struct PairingResponse: Decodable {
            let credential: String
            let expiresAt: String?
        }
        let decoded = try JSONDecoder().decode(PairingResponse.self, from: data)
        guard !decoded.credential.isEmpty else {
            throw PairingError.missingCredential
        }
        let host = AgentServerEnvironment.preferredReachableHost()
        if host == "127.0.0.1" || host == "::1" || host == "localhost" {
            throw PairingError.noReachableNetwork
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encodedCredential = decoded.credential.addingPercentEncoding(withAllowedCharacters: allowed) ?? decoded.credential
        let rawPairingHTTP = "http://\(host):\(port)/pair#token=\(encodedCredential)"
        guard let pairingHTTPURL = URL(string: rawPairingHTTP) else {
            throw PairingError.invalidURL
        }
        var deepLinkComponents = URLComponents()
        deepLinkComponents.scheme = "cmux"
        deepLinkComponents.host = "pair"
        deepLinkComponents.queryItems = [
            URLQueryItem(name: "pairingUrl", value: pairingHTTPURL.absoluteString),
        ]
        guard let deepLinkURL = deepLinkComponents.url else {
            throw PairingError.invalidURL
        }
        return AgentServerPairingLink(
            deepLinkURL: deepLinkURL,
            pairingHTTPURL: pairingHTTPURL,
            host: host,
            port: port,
            expiresAt: decoded.expiresAt
        )
    }
}
