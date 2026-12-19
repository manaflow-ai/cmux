public import AppKit
public import CmuxNextControl
import CmuxNextDesign
import CmuxNextSettings

/// `window.record`: films this app's own windows as the window server composites them, every frame at the display's
/// rate (up to 240 fps), menus included, to a movie. Every build registers it, release NIGHTLY too: the ui-proof
/// look's video (scripts/cmux-next/hot-verify.py `Video`) runs through the product, at 120 Hz on a 120 Hz screen,
/// where Computer Use's `record` screenshots at most 30 times a second. Leo, 2026-12-14: 120 Hz videos on every UI PR.
///
/// The recorder is `debug.motion`'s `record_*` (``MotionScreenRecord``, which documents `start`, `stop` and `read`
/// and their params) with `windows: "app"` as the default. ScreenCaptureKit's `currentProcess` content needs no
/// Screen Recording grant and can film only this process's windows: never another app, the desktop or a window
/// only the person may see (`CaptureExcludedWindows`). It runs only on a control-socket call, ends by itself after
/// `seconds` (default 30, at most 600), and macOS shows its capture indicator while it runs.
///
///     cmux app call window.record '{"action": "start", "path": "/tmp/look.mov", "fps": 120, "seconds": 60}'
///     cmux app call window.record '{"action": "stop"}'
///     cmux app call window.record '{"action": "read"}'   # "written": true once the movie is closed
@MainActor
public final class WindowRecordControl {
    public static let name = "window.record"
    private let recorder = MotionScreenRecord(defaultWindows: "app")
    private let windows: @MainActor () -> [NSWindow]

    /// `windows` lists the app's windows (`window` in a start is an index into it).
    public init(windows: @escaping @MainActor () -> [NSWindow]) {
        self.windows = windows
    }

    public func method() -> ControlMethod {
        .mainActor(Self.name) { [self] call in
            let action = call.params["action"]?.stringValue ?? "read"
            let report = self.recorder.handle(action, call.params.mapValues(\.foundationObject), windows: self.windows())
            return .value(JSONValue(foundation: report) ?? .null)
        }
    }
}
