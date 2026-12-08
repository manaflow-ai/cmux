#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextCompat
import CmuxNextAgentPane
import CmuxNextSettings
import CmuxNextWakeups

/// How DEBUG automation (`debug.key`, `debug.agent_pane click`) delivers a synthesized native
/// event so that it is input as the app sees a real one, local event monitors included (the agent
/// pane's gesture monitor records the user's gesture there, ``AgentPaneUserGestures``).
///
/// - The target window is the key window: `NSApp.sendEvent`, the path of a real event.
/// - Any other window (a no-activate agent run has no key window): AppKit would drop a key there
///   (it sends keys only to the key window) and hold back a first click (`acceptsFirstMouse`), so
///   the caller delivers the event itself; first this runs the gesture monitor handler of each
///   agent pane in that window on it, as the local monitor would.
@MainActor
enum DebugNativeInput {
    /// Whether `window` gets events by the real AppKit path.
    static func usesAppKitPath(_ window: NSWindow) -> Bool { NSApp.keyWindow === window }

    /// The real path: the events go through `CmuxApplication.sendEvent` and its local monitors.
    static func sendThroughApp(_ events: [NSEvent]) {
        SyntheticInput.register(events)
        for event in events { NSApp.sendEvent(event) }
    }

    /// `debug.input_dispatch`, read by a bench around the input it synthesizes: the dispatch context's report, whether
    /// the interactivity policy holds background work for input now (its local event monitor), and the focus moves the
    /// active window counted as the person's. Input that entered where a person's does moves all three.
    static func report(_ services: AppServices) -> JSONValue? {
        var report = services.inputDispatch.debugReport
        report["interacting"] = Interactivity.isInteracting
        report["person_intents"] = Int(services.windows.active?.focus.personIntents.count ?? 0)
        return JSONValue(foundation: report)
    }

    /// The agent panes' gesture monitors in `window`, on `event` (each pane decides by its own
    /// focus and bounds at this moment, as for a real event). `window` may also be a Chromium page
    /// window (`debug.key {target: page}`), a child of the panes' window: each pane there judges it,
    /// as a real key there, and only the pane whose Chromium page it covers takes it (`judgeChromium`).
    static func runPaneMonitors(_ event: NSEvent, in window: NSWindow, services: AppServices) {
        for view in services.agentTabs.views.values where view.window != nil && (view.window === window || view.window === window.parent) {
            // As the local monitor runs for a real event, with the window it was delivered to (a synthesized
            // event's own window can be unresolved).
            view.judge(event, eventWindow: window)
        }
    }
}
#endif
