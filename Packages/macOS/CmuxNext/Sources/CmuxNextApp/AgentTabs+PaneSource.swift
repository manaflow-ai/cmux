import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextControl
import CmuxNextHomeEngine
import CmuxNextSettings
import Foundation

/// The agent tabs' pane page and agent host (outside AgentTabStore, which is at its size limit).
@MainActor struct AgentTabPaneSource {
    /// The engine host every agent pane shares, set by ``resolvePane(build:environment:showcase:)``;
    /// the app's quit stops it (``AppDelegate/applicationWillTerminate(_:)``).
    private(set) static var engineHost: EngineHost?
    /// Removes the Chief's engine endpoint file at the app's quit (``keepChiefEndpoint(_:build:environment:)``).
    private static var removeChiefEndpoint: (@Sendable () -> Void)?

    /// The agent pane page and its host: the cmux engine's web client in `Contents/Resources/engine`
    /// and the engine sidecar (``EngineHost``). Debug builds may point at another engine bundle
    /// (`CMUX_ENGINE_BUNDLE_DIR`). A build without the engine bundle loads no page, and its host
    /// refuses with "engine missing", which the pane shows. The engine's
    /// `CMUX_ENGINE_TELEMETRY` follows the person's analytics consent (``AnonymousTelemetryConsent``),
    /// read at each engine launch.
    static func resolvePane(build: BuildIdentity?, environment: [String: String], showcase: Bool)
        -> (source: AgentPaneSource?, host: any AgentPaneHostProviding) {
        #if DEBUG
        let allowsOverride = true
        #else
        let allowsOverride = false
        #endif
        let consentKey = AnonymousTelemetryConsent.preferenceKey
        let host = engineHost ?? EngineHost.resolve(
            bundleResources: Bundle.main.resourceURL, tag: build?.tag, allowsOverride: allowsOverride,
            environment: environment, telemetry: { UserDefaults.standard.bool(forKey: consentKey) }
        )
        if engineHost == nil, !showcase { keepChiefEndpoint(host, build: build, environment: environment) }
        engineHost = host
        return (host.pageSource, host)
    }

    /// The Chief drives its agents through this engine (optchat-chief's engine port): when this
    /// build can start a Chief host, the engine starts now, even with no agent pane open, and its
    /// address and a bearer stay current in the Chief home's endpoint file
    /// (``ChiefHome/engineEndpointFile``, the home the app passes as `CMUX_CHIEF_HOME`).
    /// The home is the one the Chief host runs in (`HomeService`, `CMUX_CHIEF_HOME`), which
    /// `LaunchIdentity.tag` names: the bundle id's tag first, then the shipped one. `build.tag` puts
    /// the shipped tag first, so a copy whose bundle id carries another tag (a capture slot's
    /// `<tag>.capslotN`) wrote the file into a home no host reads, and the Chief exited at once.
    private static func keepChiefEndpoint(_ host: EngineHost, build: BuildIdentity?, environment: [String: String]) {
        guard let engine = host.engine else { return }
        let tag = ControlSocketPath.shared.bundleTag(build?.bundleID) ?? build?.tag
        let file = ChiefHome.resolve(tag: tag, environment: environment).engineEndpointFile
        removeChiefEndpoint = engine.keepChiefEndpoint(file: file) {
            HomeBrainHost.canStart(environment: environment)
        }
    }

    /// Stops the engine sidecar at the app's quit (a SIGTERM; the quit cannot await) and removes
    /// the Chief's engine endpoint file.
    static func terminateForAppExit() {
        removeChiefEndpoint?()
        engineHost?.terminateForAppExit()
    }
}
