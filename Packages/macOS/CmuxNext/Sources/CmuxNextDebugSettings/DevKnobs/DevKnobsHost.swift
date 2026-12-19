#if DEBUG
public import CmuxNextCloud
public import CmuxNextDaemonService
public import CmuxNextPages
public import CmuxNextPalette
public import Foundation

/// What the dev knobs (``DevKnobsService``) need from the app, which Debug Settings' owner in the app provides:
/// where this build's Debug Settings file is, the terminal daemon, the feature flags, the control socket, the
/// Debug Settings page and window, and the Command Palette.
@MainActor
public protocol DevKnobsHost: AnyObject {
    /// This build's `debug-tunables.json` (`dev-knobs.json` goes beside it); nil before Debug Settings starts.
    var debugTunablesFile: URL? { get }
    /// The local terminal daemon (its `dev.faults.set`).
    var devKnobsDaemon: DaemonService { get }
    /// The feature flags (the dev knobs' Flag Overrides).
    var devKnobsFeatureFlags: CmuxFeatureFlagsStore { get }
    /// This app's control socket, for `cmux app perf sim --app-socket`.
    var devKnobsAppSocket: String? { get }
    /// The Debug Settings page in `view` over the shared model (the HUD's); nil when it cannot be made.
    func makeDebugSettingsPage(view: DebugSettingsPageProvider.View) -> PageWebView?
    /// Opens Debug Settings on its Dev Knobs section.
    func showDevKnobs()
    /// Adds the dev knobs' rows to the Command Palette.
    func addPaletteProvider(_ provider: any PaletteProvider)
    /// Supplies values that the app must pass explicitly to child daemons.
    func setDevKnobsChildEnvironment(_ values: [String: String])
}
#endif
