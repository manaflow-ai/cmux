#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextCompat
import CmuxNextSignposts

/// The flight recorder of DEBUG and bench builds (`PerfRecorder`), started at launch: the launch's jsonl under
/// `~/Library/Logs/<bundle id>/perf/`, and the app's and its windows' activation marks (the "first gesture after an
/// activation" the resize steps flag). The app keeps one for its life (`AppProcessRoot`); `debug.perf` reads it:
///
/// ```sh
/// cmux app call debug.perf '{"summary_only": true}'
/// cmux app call debug.perf '{"since_ms": 60000, "kinds": ["gesture", "busy"]}'
/// ```
///
/// cmuxterm-hq `tools/perf-recorder/perf_pull.py` reads the jsonl of a whole launch.
@MainActor
public final class PerfRecording {
    /// The one per-app adapter of the four activation notices: each tells the recorder only.
    private var observations: [MainActorObservation] = []
    /// The main run loop's busy-span observers, kept for the launch.
    private let busySpans: PerfBusySpans?

    /// Starts the recorder and its activation marks; keep the value for the life of the app.
    public init(bundleID: String?) {
        let id = bundleID ?? Bundle.main.bundleIdentifier ?? "cmux-next"
        let home = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        let directory = home.appending(path: "Library/Logs/\(id)/perf", directoryHint: .isDirectory)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let info = Bundle.main.infoDictionary ?? [:]
        let header: [String: String] = [
            "bundle": id, "version": info["CFBundleShortVersionString"] as? String ?? "",
            "build": info["CFBundleVersion"] as? String ?? "", "commit": info["CMUXCommit"] as? String ?? "",
        ]
        let recorder = PerfRecorder.shared
        let launch = "\(format.string(from: Date()))-\(ProcessInfo.processInfo.processIdentifier)"
        busySpans = recorder.start(directory: directory, launch: launch, header: header)
        // In the poster's own call (`atOnce`): a mark queued behind the activation's own work could come after the
        // first step of a drag begun at once, which would then not count as the first gesture since the activation.
        let notices: [(Notification.Name, String, activates: Bool, window: Bool)] = [
            (NSApplication.didBecomeActiveNotification, "app_active", true, false),
            (NSApplication.didResignActiveNotification, "app_inactive", false, false),
            (NSWindow.didBecomeKeyNotification, "window_key", true, true),
            (NSWindow.didResignKeyNotification, "window_resign_key", false, true),
        ]
        // A panel (a menu, popover or palette) turning key is marked, but is no activation: only the app and its
        // windows start a new "first gesture".
        for (name, label, activates, window) in notices {
            observations.append(MainActorObservation(name, atOnce: true, read: { note in
                ((note.object as? NSWindow)?.windowNumber ?? 0, note.object is NSPanel)
            }) { seen in
                recorder.mark(label, window: window ? seen.0 : 0, activates: activates && !seen.1)
            })
        }
    }
}
#endif
