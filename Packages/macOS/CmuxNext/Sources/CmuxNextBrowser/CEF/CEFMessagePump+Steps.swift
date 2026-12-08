import CmuxNextDesign

/// Lever 4e of the in-tree page sync: at the start of each window or divider resize step, before its layout, the
/// message pump runs the work CEF already asked for (``CEFMessagePump/runIfDueAtStep()``). In a live resize the main
/// thread stays busy in cmux's steps, so the timer's passes came late, and a page's new size and the renderer's ack of
/// the last one waited behind the step. The judged 60 fps hold measured it (page-sync f4m, 2026-12-02) with draw-now
/// (fork API 40) and in-tree pages, so it runs only with both.
extension CEFMessagePump {
    /// `CMUX_NEXT_CEF_PUMP_AT_STEP=0` turns it off for a launch. A `CMUX_NEXT_` launch knob, so the launch strip keeps
    /// it (`LaunchIdentity.inheritedKeys`).
    nonisolated static let stepPassesKey = "CMUX_NEXT_CEF_PUMP_AT_STEP"
    /// The first fork API it runs with: draw-now's (`cmux_browser_in_tree_draw_now`, 40), which it was measured with.
    nonisolated static let stepPassesForkAPI: Int32 = CEFInTreeCalls.drawNowForkAPI

    /// Whether this launch runs the step passes: in-tree pages latched on at launch, an engine with the in-tree calls
    /// at fork API 40 or later, and the knob not `0`.
    static func runsAtSteps(shim: CEFShimLibrary, environment: [String: String]) -> Bool {
        let api = shim.forkAPIVersion()
        guard environment[stepPassesKey] != "0", api >= stepPassesForkAPI else { return false }
        return InTreePages.shared.isRequested && CEFInTreeCalls.support(shim: shim, apiVersion: api) == .supported
    }

    /// ``start()``, then the step passes when this launch runs them (``runsAtSteps(shim:environment:)``). Debug and
    /// bench builds: the firing journal reads the page lifecycle steps from here on (``journalPageSteps(of:)``).
    func start(shim: CEFShimLibrary, environment: [String: String]) {
        start()
        if Self.runsAtSteps(shim: shim, environment: environment) { runAtSteps() }
        #if DEBUG || CMUX_BENCH_HOOKS
        journalPageSteps()
        #endif
    }

    /// Main thread, once: each window and divider step's start runs one pass of the due work
    /// (``runIfDueAtStep()``), written as the step's `cef_pump` phase (`ran=1`; `in_flight=1` when an immediate
    /// request was on its way; `nested=N`, the steps and timed phases that ran inside it). Immediate requests from
    /// Chromium threads count as due work while on their way. A spring's frame (a split, a close, a zoom) runs none:
    /// the lever was measured on drags.
    func runAtSteps() {
        gate.countImmediateRequests()
        ResizeStepTimes.live.stepWillLayOut = { [weak self] kind in
            guard kind != .spring else { return }
            ResizeStepTimes.pass("cef_pump") { self?.runIfDueAtStep() }
        }
    }
}
