import CmuxNextControl
import CmuxNextSettings

/// `debug.live_probe`: what a live code patch changes, read back by scripts/measure/live-probe.py. The app answers
/// with the result of `liveCodeProbe()`, the function the harness patches, so a patch is seen running in the app
/// and not only found in a dylib.
enum LiveCodeProbeControl {
    static var method: ControlMethod { .mainActor("debug.live_probe") { _ in .value(.string(liveCodeProbe())) } }
}

func liveCodeProbe() -> String { "built" }
