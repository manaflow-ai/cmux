#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextSettings

/// `debug.sidebar_wheel`: scroll events at a point over a main window, each sent where the app gets a real one
/// before the reply (the application's `sendEvent`: the input dispatch context and every local event monitor, then
/// the window's `sendEvent`, its hit test and `scrollWheel`), so a proof can page the sidebar's spaces with a wheel
/// or a trackpad gesture without fronting the app or moving the pointer, and a bench's scroll does the work a
/// person's does. The reply's `routes` says how they went in: `app`, or `hit` for an event with no address (the
/// view under the point got it, inside the dispatch context). Events posted from outside never reach a background app.
///
/// Params: `x`, `y` (content view points from the top left), `dy`, `dx` (lines for
/// a wheel, points per event for a trackpad), `count` (events, default 1),
/// `trackpad` (one gesture: began, changed..., ended), `window`.
/// `interval_ms` (default 16, a trackpad's event rate) spaces the events'
/// timestamps from the time of the call, so a swipe's release velocity and
/// a wheel's paging interval read as they do for real input.
@MainActor enum DebugSidebarWheel {
    static func post(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        let windowID = params["window"]?.stringValue
        guard let window = services.windows.controllers.first(where: { windowID == nil || $0.state.id == windowID })?.window else {
            return .object(["error": .string("no window")])
        }
        // `x`, `y` are from the top left of the content view, as `debug.sidebar_rows` reports
        // `window_frame` (a window with a title bar is taller than its content view).
        let contentHeight = window.contentView?.bounds.height ?? window.frame.height
        let point = NSPoint(x: params["x"]?.doubleValue ?? 100, y: contentHeight - (params["y"]?.doubleValue ?? 300))
        let screen = window.convertPoint(toScreen: point)
        let location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.y)
        let dy = Int32(params["dy"]?.intValue ?? 0), dx = Int32(params["dx"]?.intValue ?? 0)
        let count = max(1, params["count"]?.intValue ?? 1)
        let trackpad = params["trackpad"]?.boolValue ?? false
        let interval = UInt64(max(0, params["interval_ms"]?.intValue ?? 16)) * 1_000_000
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var sent = 0
        var routes: Set<String> = []
        let hit = window.contentView.flatMap { $0.hitTest($0.superview?.convert(point, from: nil) ?? point) }
        for index in 0..<count {
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: trackpad ? .pixel : .line,
                                      wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { continue }
            event.location = location
            event.timestamp = CGEventTimestamp(start + UInt64(index) * interval)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
            if trackpad {
                // kCGScrollPhaseBegan 1, Changed 2, Ended 4.
                let phase: Int64 = index == 0 ? 1 : (index == count - 1 && count > 1 ? 4 : 2)
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            }
            guard let nsEvent = NSEvent(cgEvent: event) else { continue }
            if DebugNativeInput.sendScroll(nsEvent, to: window, services: services) != nil {
                routes.insert("app")
            } else if let hit {
                DebugNativeInput.dispatching(nsEvent, services: services) { hit.scrollWheel(with: nsEvent) }
                routes.insert("hit")
            } else { continue }
            sent += 1
        }
        return .object([
            "sent": .number(Double(sent)), "routes": .array(routes.sorted().map(JSONValue.string)),
            "hit": hit.map { .string(String(describing: type(of: $0))) } ?? .null,
        ])
    }
}
#endif
