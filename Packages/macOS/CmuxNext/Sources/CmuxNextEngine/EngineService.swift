public import Foundation

/// What a connection to the engine needs: the endpoint of a running engine and a bearer token for
/// it. ``EngineService`` is the app's; a test passes its own.
public nonisolated protocol EngineConnectionSource: Sendable {
    /// The endpoint of the running engine; starts it when it is not running.
    func ready() async throws -> EngineEndpoint
    /// A bearer for the running engine. `refresh` drops the kept one first (after an HTTP 401).
    func bearer(refresh: Bool) async throws -> String
}

/// The app's one engine: its process (``EngineSidecar``) and the bearer this app holds for it.
///
/// The bearer is kept in memory per engine run: a restarted engine (a new launch secret) gets a
/// new exchange, and so does an HTTP 401 (``bearer(refresh:)``). Concurrent callers share one
/// exchange.
public actor EngineService: EngineConnectionSource {
    public nonisolated let sidecar: EngineSidecar
    private let session: URLSession

    private var kept: (value: EngineAuth.Bearer, generation: Int)?
    private var exchanging: Task<(EngineAuth.Bearer, Int), any Error>?

    /// - Parameters:
    ///   - sidecar: The engine process.
    ///   - session: Carries the token exchange; an ephemeral session without cookies by default.
    public init(sidecar: EngineSidecar, session: URLSession = EngineService.makeSession()) {
        self.sidecar = sidecar
        self.session = session
    }

    /// An ephemeral session that keeps no cookies, cache or credentials, and never uses a proxy
    /// (the engine is on loopback).
    public nonisolated static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    public func ready() async throws -> EngineEndpoint {
        try await sidecar.start()
    }

    public func bearer(refresh: Bool) async throws -> String {
        let generation = await sidecar.readyGeneration
        if refresh {
            kept = nil
        } else if let kept, kept.generation == generation,
                  kept.value.refreshAfter.map({ $0 > Date() }) ?? true {
            return kept.value.token
        }
        if let exchanging { return try await exchanging.value.0.token }
        let sidecar = sidecar, session = session
        let task = Task {
            let (endpoint, token, generation) = try await sidecar.credentials()
            let bearer = try await EngineAuth.exchange(desktopToken: token, endpoint: endpoint, session: session)
            return (bearer, generation)
        }
        exchanging = task
        defer { exchanging = nil }
        let (value, runGeneration) = try await task.value
        kept = (value, runGeneration)
        return value.token
    }

    /// Stops the engine and forgets the bearer.
    public func stop() async {
        kept = nil
        await sidecar.stop()
    }
}
