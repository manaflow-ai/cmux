public import CmuxNextEngine
public import Foundation
import os

nonisolated private let engineHostLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.engine")

/// The agent pane's host on the cmux engine: the handshake gives the page the engine bridge
/// (``AgentPaneHandshake/engine(sessionId:)``), and the page's traffic goes through
/// ``EngineBridge`` with this host's ``engine``. The pane never holds the engine's address or token.
///
/// A build without the engine bundle still makes a host: its handshake refuses with
/// ``EngineHostRefusal/missing``, which the pane says as it is.
///
/// ```swift
/// let host = EngineHost.resolve(bundleResources: Bundle.main.resourceURL, tag: tag,
///                               allowsOverride: isDebugBuild, telemetry: { consent.allowed })
/// ```
public actor EngineHost: AgentPaneHostProviding {
    /// The engine, nil when this build has none.
    public nonisolated let engine: EngineService?
    /// Why there is no engine, nil when there is one.
    public nonisolated let unavailable: EngineUnavailable?

    public init(engine: EngineService) {
        self.engine = engine
        unavailable = nil
    }

    /// A host for a build without the engine.
    public init(unavailable: EngineUnavailable) {
        engine = nil
        self.unavailable = unavailable
    }

    /// The host for this app: its bundled engine (or the Debug override), with state in the tag's
    /// own folder, or a refusing host when the bundle is missing.
    ///
    /// - Parameters:
    ///   - bundleResources: The app's `Contents/Resources`.
    ///   - tag: The dev build's tag; nil for a release build.
    ///   - allowsOverride: True only in Debug builds (``EngineLocation/bundleOverrideVariable``).
    ///   - telemetry: Whether the person allows analytics, read at each engine launch.
    public nonisolated static func resolve(bundleResources: URL?, tag: String?, allowsOverride: Bool,
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               telemetry: @escaping @Sendable () -> Bool) -> EngineHost {
        do throws(EngineUnavailable) {
            let location = try EngineLocation.resolve(bundleResources: bundleResources, environment: environment,
                                                      allowsOverride: allowsOverride)
            let sidecar = EngineSidecar(location: location, stateDirectory: EngineLocation.stateDirectory(tag: tag),
                                        telemetry: telemetry, environment: environment)
            return EngineHost(engine: EngineService(sidecar: sidecar))
        } catch {
            engineHostLogger.error("\(error.description, privacy: .public)")
            return EngineHost(unavailable: error)
        }
    }

    public func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
        try await ensureEngine()
        return .engine(sessionId: sessionId)
    }

    public func prewarm() async throws {
        guard engine != nil else { return }
        try await ensureEngine()
    }

    /// The pane page for this host: the engine's web client, nil when this build has no engine.
    public nonisolated var pageSource: AgentPaneSource? {
        engine.map { .engine($0.sidecar.location.webRoot) }
    }

    /// SIGTERM to the engine now, for the app's synchronous quit (``EngineSidecar/terminateForAppExit()``).
    public nonisolated func terminateForAppExit() {
        engine?.sidecar.terminateForAppExit()
    }

    /// Stops the engine (the app quits, or the person turns the agent pane off).
    public func stop() async {
        await engine?.stop()
    }

    /// The engine started and ready, or the error the pane shows.
    private func ensureEngine() async throws {
        guard let engine else { throw EngineHostRefusal.missing }
        do {
            _ = try await engine.ready()
        } catch let failure as EngineLaunchFailure {
            throw Self.paneError(failure, logPath: engine.sidecar.logPath.path)
        }
    }

    /// `failure` as the pane says it.
    nonisolated static func paneError(_ failure: EngineLaunchFailure, logPath: String) -> any Error {
        switch failure {
        case .refused(.exited(78), _):
            return EngineHostRefusal.stateInUse
        case .refused(_, let log), .gaveUp(let log), .exitedBeforeReady(_, let log), .notReady(let log):
            return AgentPaneHostError.engineFailed(logPath: log)
        case .spawn:
            return AgentPaneHostError.engineFailed(logPath: logPath)
        case .stopped:
            return AgentPaneHostError.engineStarting
        }
    }
}

/// The engine host's own refusals, in the person's language.
public nonisolated enum EngineHostRefusal: LocalizedError, AgentPaneHostRefusal, Equatable, Sendable {
    /// This build has no engine bundle.
    case missing
    /// Another engine (another copy of this cmux) owns the engine's state folder.
    case stateInUse

    public var userMessage: String {
        switch self {
        case .missing:
            String(localized: "agentPane.engine.missing", defaultValue: "The agent engine is not in this build.", bundle: .localizedModule)
        case .stateInUse:
            // retry-prompt-ok: only quitting the other copy frees the folder
            String(localized: "agentPane.engine.stateInUse",
                   defaultValue: "Another copy of cmux is using the agent engine. Quit it, then try again.", bundle: .localizedModule)
        }
    }

    public var errorDescription: String? { userMessage }
}
