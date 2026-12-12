#if DEBUG
import Foundation

/// The dev knobs' own texts (a Debug compile only): palette rows, the HUD's title, the frame time
/// overlay and the notes the appliers add beside the plan's. English developer text, as every Debug
/// Settings section (plans/cmux-next/debug-settings.md); a DEV build is never localized.
enum DevKnobsStrings {
    // MARK: Palette

    static var paletteOff: String { "Dev Knobs: Off" }
    static var paletteHighLoad: String { "Dev Knobs: High Load" }
    static var paletteOffline: String { "Dev Knobs: Airplane Mode" }
    static var paletteFlakyNetwork: String { "Dev Knobs: Flaky Network" }
    static var paletteSlowDaemon: String { "Dev Knobs: Slow Daemon" }
    static var paletteShowHUD: String { "Dev Knobs: Show HUD" }
    static var paletteFrameOverlay: String { "Dev Knobs: Toggle Frame Time Overlay" }
    static var paletteOpen: String { "Open Dev Knobs" }

    // MARK: Panels

    static var hudTitle: String { "Dev Knobs" }
    /// The frame time overlay's line: frames per second, then the p50 and p95 frame time in ms.
    static func frameLine(fps: Double, p50: Double, p95: Double) -> String {
        String(format: "%.0f fps  p50 %.1f ms  p95 %.1f ms", fps, p50, p95)
    }
    static var frameWaiting: String { "measuring frames…" }

    // MARK: Notes

    static var noteNetworkReach: String {
        "Network knobs shape the app's own HTTP requests; web pages, WebSockets, the terminal daemon and the agent daemon keep the real network."
    }
    static var noteDiskReach: String {
        "Slow Disk and Disk Full reach an agent daemon this DEV build started after launch; one started earlier, or by another app, needs a restart of the agent daemon."
    }
    static func noteDaemon(_ reason: String) -> String {
        String(format: "The terminal daemon did not take the faults (dev.faults.set): %@", reason)
    }
    static var noteDaemonOffline: String { "The terminal daemon is not connected: its faults apply once it is." }
    static var notePaintFlash: String {
        "Flash Redraws has no app-wide redraw hook yet: no effect (a browser page has its own in Web Inspector: Rendering > Show Paint Flashing)."
    }
    static var noteClock: String {
        "Clock Offset has no effect yet: the app reads Date() in place, with no one clock to move."
    }
    static var noteLogLevels: String {
        "App and Agent Log have no effect yet: the app logs through os.Logger, which has no per-subsystem level an app can set."
    }
    static func noteProfile(_ wanted: String, _ running: String) -> String {
        String(format: "Data profile %@ starts at the next relaunch; this launch runs on %@.", wanted, running)
    }
    static var noteNoCLI: String { "This app has no bundled cmux CLI (Contents/Resources/bin/cmux): helper processes cannot start." }
    static func noteRelaunchFailed(_ reason: String) -> String {
        String(format: "Could not relaunch: %@", reason)
    }
}
#endif
