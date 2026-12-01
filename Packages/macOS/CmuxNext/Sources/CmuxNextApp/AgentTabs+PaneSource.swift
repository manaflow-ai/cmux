import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextControl
import CmuxNextSettings
import Foundation

/// The agent tabs' pane page and agent host (outside AgentTabStore, which is at its size limit).
@MainActor struct AgentTabPaneSource {
    /// The engine host every agent pane shares, set by ``resolvePane(build:environment:showcase:)``;
    /// the app's quit stops it (``AppDelegate/applicationWillTerminate(_:)``).
    private(set) static var engineHost: EngineHost?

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
        engineHost = host
        return (host.pageSource, host)
    }

    /// Stops the engine sidecar at the app's quit (a SIGTERM; the quit cannot await).
    static func terminateForAppExit() {
        engineHost?.terminateForAppExit()
    }
}
