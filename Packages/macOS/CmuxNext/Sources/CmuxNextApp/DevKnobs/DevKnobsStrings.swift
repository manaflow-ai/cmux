#if DEBUG
import Foundation

/// The dev knobs' own texts (a Debug compile only): palette rows, the HUD's title, the frame time
/// overlay and the notes the appliers add beside the plan's.
enum DevKnobsStrings {
    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "Handlers", bundle: .module.inAppLanguage)
    }

    private static func format(_ key: StaticString, _ value: String.LocalizationValue, _ arguments: any CVarArg...) -> String {
        String(format: text(key, value), arguments: arguments)
    }

    // MARK: Palette

    static var paletteOff: String { text("devKnobs.palette.off", "Dev Knobs: Off") }
    static var paletteHighLoad: String { text("devKnobs.palette.highLoad", "Dev Knobs: High Load") }
    static var paletteOffline: String { text("devKnobs.palette.offline", "Dev Knobs: Offline") }
    static var paletteFlakyNetwork: String { text("devKnobs.palette.flakyNetwork", "Dev Knobs: Flaky Network") }
    static var paletteSlowDaemon: String { text("devKnobs.palette.slowDaemon", "Dev Knobs: Slow Daemon") }
    static var paletteShowHUD: String { text("devKnobs.palette.showHUD", "Dev Knobs: Show HUD") }
    static var paletteFrameOverlay: String { text("devKnobs.palette.frameOverlay", "Dev Knobs: Toggle Frame Time Overlay") }
    static var paletteOpen: String { text("devKnobs.palette.open", "Open Dev Knobs") }

    // MARK: Panels

    static var hudTitle: String { text("devKnobs.hud.title", "Dev Knobs") }
    /// The frame time overlay's line: frames per second, then the p50 and p95 frame time in ms.
    static func frameLine(fps: Double, p50: Double, p95: Double) -> String {
        format("devKnobs.overlay.line", "%.0f fps  p50 %.1f ms  p95 %.1f ms", fps, p50, p95)
    }
    static var frameWaiting: String { text("devKnobs.overlay.waiting", "measuring frames…") }

    // MARK: Notes

    static var noteNetworkReach: String {
        text("devKnobs.note.networkReach", "Network knobs shape the app's own HTTP requests; web pages, WebSockets, the terminal daemon and the agent daemon keep the real network.")
    }
    static var noteDiskReach: String {
        text("devKnobs.note.diskReach", "Slow Disk and Disk Full reach an agent daemon this DEV build started after launch; one started earlier, or by another app, needs a restart of the agent daemon.")
    }
    static func noteDaemon(_ reason: String) -> String {
        format("devKnobs.note.daemon", "The terminal daemon did not take the faults (dev.faults.set): %@", reason)
    }
    static var noteDaemonOffline: String { text("devKnobs.note.daemonOffline", "The terminal daemon is not connected: its faults apply once it is.") }
    static var notePaintFlash: String {
        text("devKnobs.note.paintFlash", "Flash Redraws has no app-wide redraw hook yet: no effect (a browser page has its own in Web Inspector: Rendering > Show Paint Flashing).")
    }
    static var noteClock: String {
        text("devKnobs.note.clock", "Clock Offset has no effect yet: the app reads Date() in place, with no one clock to move.")
    }
    static var noteLogLevels: String {
        text("devKnobs.note.logLevels", "App and Agent Log have no effect yet: the app logs through os.Logger, which has no per-subsystem level an app can set.")
    }
    static func noteProfile(_ wanted: String, _ running: String) -> String {
        format("devKnobs.note.profile", "Data profile %@ starts at the next relaunch; this launch runs on %@.", wanted, running)
    }
    static var noteNoCLI: String { text("devKnobs.note.noCLI", "This app has no bundled cmux CLI (Contents/Resources/bin/cmux): helper processes cannot start.") }
    static func noteRelaunchFailed(_ reason: String) -> String {
        format("devKnobs.note.relaunchFailed", "Could not relaunch: %@", reason)
    }
}
#endif
