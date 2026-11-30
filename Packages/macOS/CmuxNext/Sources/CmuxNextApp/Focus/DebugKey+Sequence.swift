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
/// keys go to whatever window is key (with `CMUX_NEXT_NO_ACTIVATE=1`, none).
///
/// An app that was never activated has no key window on macOS 27 (`makeKey` sets none; cmux20 and cmux26,
/// 2026-11-29: every burst bench sequence was refused, so `tab_close.*` never measured). The call is then
/// refused ("... did not become key") unless it has `"address_when_inactive": true`: then each event is
/// addressed to the wanted window (its `window`), and the app's dispatch, which reads `keyWindow ?? event.window`,
/// routes it there: the router's shortcuts run as for the key window. A key the router leaves goes to AppKit,
/// which sends keys only to a key window, so plain typing and page keys still need a real key window. The
/// reply's `delivery` says which happened: `key_window` or `addressed` (``DebugKeySequence/Delivery``).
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
        var keyWindow: JSONValue = .null, delivery = DebugKeySequence.Delivery.keyWindow
        // The window each event is addressed to (`addressed`), nil for the key window's own path.
        var addressee: NSWindow?
        if let wanted = params["key_window"]?.stringValue {
            switch makeKey(wanted, params, services: services) {
            case .failure(let refusal): return .object(["error": .string(refusal.text)])
            case .success(let window):
                guard let how = DebugKeySequence.Delivery(becameKey: NSApp.keyWindow === window, appActive: NSApp.isActive,
                                                          addressWhenInactive: params["address_when_inactive"]?.boolValue == true) else {
                    return .object(["error": .string("the \(wanted) window did not become key")])
                }
                (delivery, addressee) = (how, how == .addressed ? window : nil)
            }
            keyWindow = .string(wanted)
        }
        // The start in the event system's own units (``DebugKeySequence/Stamp``): the probe's, else the host clock.
        let source = CGEventSource(stateID: .privateState), probe = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        guard let stamp = DebugKeySequence.Stamp.start(probeTimestamp: probe?.timestamp ?? 0,
                                                       probeSeconds: probe.flatMap { NSEvent(cgEvent: $0)?.timestamp }) else {
            return .object(["error": .string("no event timestamp to start the sequence from")])
        }
        let baseSeconds = Double(stamp.base) / stamp.ticksPerSecond
        player.play(sequence, stamp: stamp, source: source, clock: ContinuousClock()) { [weak addressee] cgEvent in
            guard let event = NSEvent(cgEvent: cgEvent) else { return }
            NSApp.postEvent(addressee.flatMap { addressed(event, to: $0) } ?? event, atStart: false)
        }
        return .object(["scheduled": .number(Double(sequence.steps.count)), "base_s": .number(baseSeconds),
                        "duration_ms": .number(sequence.durationSeconds * 1000), "key_window": keyWindow,
                        "delivery": .string(delivery.rawValue)])
    }

    /// `event` (a key-down, key-up or flags-changed made from a `CGEvent`, which names no window) as the same key
    /// in `window`: same time, key code, modifiers, characters and repeat flag. nil when AppKit makes none.
    @MainActor private static func addressed(_ event: NSEvent, to window: NSWindow) -> NSEvent? {
        // A flags-changed event has no characters (asking raises).
        let typed = event.type == .flagsChanged ? nil : (event.characters ?? "", event.charactersIgnoringModifiers ?? "")
        return NSEvent.keyEvent(with: event.type, location: .zero, modifierFlags: event.modifierFlags, timestamp: event.timestamp,
                                windowNumber: window.windowNumber, context: nil, characters: typed?.0 ?? "",
                                charactersIgnoringModifiers: typed?.1 ?? "", isARepeat: typed != nil && event.isARepeat, keyCode: event.keyCode)
    }

    /// Why ``makeKey(_:_:services:)`` found no window to make key.
    private struct KeyWindowRefusal: Error { let text: String }

    /// Makes the `wanted` window (`shell`, the `page` window of `params["pane"]` or the focused pane, or a window's
    /// identifier such as `cmux.densityPlayground`) of `params["window"]` (default: the active window) the key window without
    /// activating the app; returns that window (the caller checks that it became key), or why there is none.
    @MainActor private static func makeKey(_ wanted: String, _ params: [String: JSONValue], services: AppServices) -> Result<NSWindow, KeyWindowRefusal> {
        let windowID = params["window"]?.stringValue
        let controller = windowID.map { id in services.windows.controllers.first { $0.state.id == id } } ?? services.windows.active
        guard let controller, let shell = controller.window else { return .failure(KeyWindowRefusal(text: "no window")) }
        let window: NSWindow
        switch wanted {
        case "shell": window = shell
        case "page":
            guard let pane = params["pane"]?.stringValue ?? controller.focus.state.pane,
                  let page = pageWindow(of: pane, in: controller) else { return .failure(KeyWindowRefusal(text: "no Chromium page window for pane")) }
            window = page
        default:
            guard let other = NSApp.windows.first(where: { $0.identifier?.rawValue == wanted && $0.isVisible }) else { return .failure(KeyWindowRefusal(text: "no visible window \(wanted)")) }
            window = other
        }
        shell.orderFrontRegardless()
        window.makeKey()
        return .success(window)
    }
}
#endif
