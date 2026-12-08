/// What `debug.live_probe` answers: the result of the function scripts/measure/live-probe.py patches with a live
/// code patch and reads back from the running app, so a patch is seen running and not only found in a dylib.
public func liveCodeProbe() -> String { "built" }
