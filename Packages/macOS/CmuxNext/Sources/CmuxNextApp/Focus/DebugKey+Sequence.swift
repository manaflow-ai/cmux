#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextControl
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
/// keys go to whatever window is key (with `CMUX_NEXT_NO_ACTIVATE=1`, none). On macOS 27 a never-activated
/// app gets no key window at all, so there each key is addressed to that window instead (its `windowNumber`):
/// the app's dispatch acts in `keyWindow ?? event.window`, so the keys take the same route.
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
        var keyWindow: JSONValue = .null, addressed: NSWindow?
        if let wanted = params["key_window"]?.stringValue {
            let made = makeKey(wanted, params, services: services)
            if let refusal = made.refusal { return .object(["error": .string(refusal)]) }
            keyWindow = .string(wanted); addressed = made.addressed
        }
        // The start in the event system's own units (``DebugKeySequence/Stamp``): the probe's, else the host clock.
        let source = CGEventSource(stateID: .privateState), probe = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        guard let stamp = DebugKeySequence.Stamp.start(probeTimestamp: probe?.timestamp ?? 0,
                                                       probeSeconds: probe.flatMap { NSEvent(cgEvent: $0)?.timestamp }) else {
            return .object(["error": .string("no event timestamp to start the sequence from")])
        }
        let baseSeconds = Double(stamp.base) / stamp.ticksPerSecond
        player.play(sequence, stamp: stamp, source: source, clock: ContinuousClock()) { cgEvent in
            if let event = NSEvent(cgEvent: cgEvent) { NSApp.postEvent(address(event, to: addressed), atStart: false) }
        }
        return .object(["scheduled": .number(Double(sequence.steps.count)), "base_s": .number(baseSeconds),
                        "duration_ms": .number(sequence.durationSeconds * 1000), "key_window": keyWindow,
                        "addressed": .bool(addressed != nil)])
    }

    /// Makes the `wanted` window (`shell`, the `page` window of `params["pane"]` or the focused pane, or a window's
    /// identifier such as `cmux.densityPlayground`) of `params["window"]` (default: the active window) the key window without
    /// activating the app (a never-activated app's `NSApp.keyWindow` can stay nil on macOS 27: the window's own flag counts). Returns why
    /// not, or, when the app is not active and macOS kept the window from becoming key, that window to address each key to.
    @MainActor private static func makeKey(_ wanted: String, _ params: [String: JSONValue], services: AppServices) -> (refusal: String?, addressed: NSWindow?) {
        let windowID = params["window"]?.stringValue
        let controller = windowID.map { id in services.windows.controllers.first { $0.state.id == id } } ?? services.windows.active
        guard let controller, let shell = controller.window else { return ("no window", nil) }
        let window: NSWindow
        switch wanted {
        case "shell": window = shell
        case "page":
            guard let pane = params["pane"]?.stringValue ?? controller.focus.state.pane,
                  let page = pageWindow(of: pane, in: controller) else { return ("no Chromium page window for pane", nil) }
            window = page
        default:
            guard let other = NSApp.windows.first(where: { $0.identifier?.rawValue == wanted && $0.isVisible }) else { return ("no visible window \(wanted)", nil) }
            window = other
        }
        shell.orderFrontRegardless()
        window.makeKey()
        if NSApp.keyWindow === window || window.isKeyWindow { return (nil, nil) }
        return NSApp.isActive ? ("the \(wanted) window did not become key (app active: true)", nil) : (nil, window)
    }

    /// `event` as AppKit would deliver it to `window`: a key down or up rebuilt with that window's number (an event from a CGEvent
    /// has none, and a never-activated app has no key window to send it to); any other event, or no window, as it is.
    @MainActor static func address(_ event: NSEvent, to window: NSWindow?) -> NSEvent {
        guard let window, event.type == .keyDown || event.type == .keyUp else { return event }
        return NSEvent.keyEvent(with: event.type, location: event.locationInWindow, modifierFlags: event.modifierFlags,
                                timestamp: event.timestamp, windowNumber: window.windowNumber, context: nil,
                                characters: event.characters ?? "", charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                                isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
    }
}
#endif
