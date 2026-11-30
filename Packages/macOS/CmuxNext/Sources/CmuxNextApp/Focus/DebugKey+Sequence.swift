#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextControl
import CmuxNextFocusUI
import CmuxNextSettings

/// `debug.key {"sequence": [...]}` (DEBUG builds): a keyboard's raw
/// transitions, in order and with their gaps, as a remapper such as
/// Karabiner's virtual keyboard sends them (Leo 2026-10-12: left_command,
/// left_shift, close_bracket, ~5 ms apart; left_control, then tab ~270 ms
/// later, held ~175 ms). Each step is a virtual key code going down or up;
/// a modifier key is a flags-changed event (``DebugKeySequence``). Every event is built as a
/// `CGEvent` from the key code and the held modifiers, so the system layout
/// fills in its characters as for hardware (Shift-] types "}"), and is
/// posted to this app's event queue: it takes the path a real key does
/// (`nextEvent`, local monitors, `sendEvent`, the key window). Never posts
/// to another process.
///
/// `"key_window": "shell"`, `"page"` (with `pane`, default the focused pane) or a window's identifier first makes that
/// window the app's key window, without activating the app (as `debug.window.focus` does): the shell
/// window for a terminal, or the Chromium page window of the pane's selected page, as when a person
/// clicked into the page, so the keys take the path a key in a focused page takes. Without it the
/// keys go to whatever window is key (with `CMUX_NEXT_NO_ACTIVATE=1`, none; `address_when_inactive`: ``DebugKeySequence/Delivery``).
///
/// The sequence starts when this call runs (`base_s` in the reply, in `NSEvent.timestamp`'s seconds
/// since boot), and each event's timestamp is its intended press time, the base plus its offset,
/// whenever the main thread gets to post it (`player`, `AppControl`'s ``DebugKeySequencePlayer``).
/// Returns at once with the number of steps scheduled, the base, the duration (the last lands after
/// the sum of the gaps) and the key window. A new sequence cancels the one playing.
extension DebugKey {
    @MainActor static func sendSequence(_ params: [String: JSONValue], services: AppServices, player: DebugKeySequencePlayer) -> JSONValue {
        guard let steps = params["sequence"]?.arrayValue, let sequence = DebugKeySequence(steps) else {
            return .object(["error": .string("each step needs key_code and down")])
        }
        var keyWindow: String?, addressee: NSWindow?  // `addressee`: the window each event names (`addressed`)
        if let wanted = params["key_window"]?.stringValue {
            if let refusal = makeKey(wanted, params, services: services, addressee: &addressee) { return .object(["error": .string(refusal)]) }
            keyWindow = wanted
        }
        // The start in the event system's own units (``DebugKeySequence/Stamp``): the probe's, else the host clock.
        let source = CGEventSource(stateID: .privateState), probe = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        guard let stamp = DebugKeySequence.Stamp.start(probeTimestamp: probe?.timestamp ?? 0,
                                                       probeSeconds: probe.flatMap { NSEvent(cgEvent: $0)?.timestamp }) else {
            return .object(["error": .string("no event timestamp to start the sequence from")])
        }
        player.play(sequence, stamp: stamp, source: source, clock: ContinuousClock()) { [weak addressee] in NSEvent.postKey($0, addressedTo: addressee, ticksPerSecond: stamp.ticksPerSecond) }
        return sequence.scheduledReply(stamp: stamp, keyWindow: keyWindow, delivery: addressee == nil ? .keyWindow : .addressed)
    }

    /// Makes the `wanted` window (`shell`, the `page` window of `params["pane"]` or the focused pane, or a window's
    /// identifier such as `cmux.densityPlayground`) of `params["window"]` (default: the active window) the key window without
    /// activating the app (a never-activated app's `NSApp.keyWindow` can stay nil on macOS 27: the window's own flag counts); returns why not, or nil.
    @MainActor private static func makeKey(_ wanted: String, _ params: [String: JSONValue], services: AppServices, addressee: inout NSWindow?) -> String? {
        let windowID = params["window"]?.stringValue
        let controller = windowID.map { id in services.windows.controllers.first { $0.state.id == id } } ?? services.windows.active
        guard let controller, let shell = controller.window else { return "no window" }
        let window: NSWindow
        switch wanted {
        case "shell": window = shell
        case "page":
            guard let pane = params["pane"]?.stringValue ?? controller.focus.state.pane,
                  let page = pageWindow(of: pane, in: controller) else { return "no Chromium page window for pane" }
            window = page
        default:
            guard let other = NSApp.windows.first(where: { $0.identifier?.rawValue == wanted && $0.isVisible }) else { return "no visible window \(wanted)" }
            window = other
        }
        shell.orderFrontRegardless()
        window.makeKey()
        let delivery = DebugKeySequence.Delivery(becameKey: NSApp.keyWindow === window || window.isKeyWindow, appActive: NSApp.isActive,
                                                 addressWhenInactive: params["address_when_inactive"]?.boolValue == true)
        addressee = delivery == .addressed ? window : nil
        return delivery != nil ? nil : "the \(wanted) window did not become key (app active: \(NSApp.isActive))"
    }
}
#endif
