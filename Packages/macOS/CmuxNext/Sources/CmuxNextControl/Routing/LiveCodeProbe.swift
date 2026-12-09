public import CmuxNextSettings

/// `debug.live_probe` (a debug build only: ControlRouter drops `debug.*` elsewhere): the result of `liveCodeProbe()`,
/// the function scripts/measure/live-probe.py patches with a live code patch and reads back from the running app, so
/// a patch is seen running and not only found in a dylib.
extension ControlRouter {
    static var liveProbeMethod: ControlMethod { .snapshot("debug.live_probe") { _ in .string(liveCodeProbe()) } }
}

func liveCodeProbe() -> String { "built" }
