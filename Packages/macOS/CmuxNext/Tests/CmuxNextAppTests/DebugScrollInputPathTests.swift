import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextSettings
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// A bench drives the app with debug verbs that synthesize input. The wheel verbs (`debug.sidebar_wheel`,
/// `debug.mouse {scroll}`) handed their event to the view under the point, past the application's `sendEvent`: the
/// sidebar wheel's never reached the input dispatch context (work the app holds back while a person's input is under
/// way ran through the bench's scroll), and no local event monitor saw either (a hover card a real scroll dismisses
/// stayed up and was laid out again on every event of the run: 10 to 17 ms a wheel event against 1.5 ms). Each debug
/// scroll now enters where a real one does, before the verb replies.
@MainActor @Suite(.serialized)
struct DebugScrollInputPathTests {
    /// One hover target over the window's sidebar, whose card shows on the first move onto it.
    @MainActor private final class Source: HoverCardSource {
        let window: NSWindow
        let anchor: CGRect
        let target: HoverTarget
        init(window: NSWindow) {
            self.window = window
            anchor = CGRect(x: window.frame.minX + 20, y: window.frame.maxY - 110, width: 180, height: 30)
            target = HoverTarget(id: HoverTargetID("test:row"), window: window.windowNumber, delay: .zero)
        }
        var hoverCardWindow: NSWindow? { window }
        func hoverCardHit(at point: CGPoint) -> HoverCardHit? {
            anchor.contains(point) ? HoverCardHit(target: target, anchor: anchor) : nil
        }
        func hoverCardAnchor(for id: HoverTargetID) -> CGRect? { id == target.id ? anchor : nil }
        func hoverCardBody(for id: HoverTargetID) -> HoverCardBody? {
            HoverCardBody(view: NSTextField(labelWithString: "A card over the sidebar"), placement: .below, themeAnchor: nil) {}
        }
        func hoverCardActivated(_: HoverTargetID) {}
        func hoverCardDeactivated(_: HoverTargetID) {}
    }

    /// A window with a sidebar, and hover cards that hit-test it whatever the real pointer and app are doing.
    private struct Harness {
        let services: AppServices
        let controller: WindowController
        let window: NSWindow
        let cards: HoverCardCoordinator
        let source: Source
        /// Where the verbs scroll: over the sidebar, in content view points from the top left, below the card.
        let point = (x: 120.0, y: 600.0)

        func tearDown() {
            cards.dismiss(.action)
            ([cards.panel] + cards.retiring).forEach { $0?.closeAfterTest() }
            cards.unregister(source)
            controller.teardown()
            controller.window?.close()
        }

        /// One wheel notch of `verb` at ``point``; the verb's reply.
        func scroll(_ verb: String) -> [String: JSONValue] {
            let reply = verb == "debug.sidebar_wheel"
                ? DebugSidebarWheel.post(["x": .number(point.x), "y": .number(point.y), "dy": .number(-3)], services: services)
                : DebugMouse.send(["action": .string("scroll"), "x": .number(point.x), "y": .number(point.y), "dy": .number(-30),
                                   "hover": .bool(false)], services: services)
            if case .object(let object) = reply { return object }
            return [:]
        }
    }

    private static func harness() throws -> Harness {
        let (services, controller) = try FreshGroupUngroupTests.window()
        let window = try #require(controller.window)
        let cards = HoverCardCoordinator(clock: ManualClock())
        cards.appIsActive = { true }
        cards.hoverCardsEnabled = { true }
        cards.mouseButtonDown = { false }
        cards.windowNumberAt = { [weak window] _ in window?.windowNumber }
        // A still real mouse: the coordinator takes each pointer event's own point.
        cards.pointerLocation = { .zero }
        let source = Source(window: window)
        cards.register(source)
        return Harness(services: services, controller: controller, window: window, cards: cards, source: source)
    }

    nonisolated static let verbs = ["debug.sidebar_wheel", "debug.mouse"]

    @Test(arguments: verbs)
    func aDebugScrollPassesTheLocalMonitorsInsideTheInputDispatchContext(verb: String) throws {
        let h = try Self.harness()
        defer { h.tearDown() }
        let context = h.services.inputDispatch
        // What each local monitor saw: the event names the window, and the context has it in dispatch.
        var seen: [Bool] = []
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [window = h.window] event in
            seen.append(event.window === window && context.event === event)
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        let scrolls = context.debugCounts.scrolls
        let reply = h.scroll(verb)
        #expect(reply["error"] == nil, "\(verb) failed: \(reply)")
        #expect(seen == [true], "\(verb)'s scroll reached the local monitors as \(seen) (want one event, in dispatch)")
        #expect(context.debugCounts.scrolls == scrolls + 1, "\(verb)'s scroll never reached the input dispatch context")
        #expect(context.scrollUnderWay, "no scroll is under way right after \(verb)'s event")
        if verb == "debug.sidebar_wheel" { #expect(reply["routes"] == .array([.string("app")])) }
    }

    @Test(arguments: verbs)
    func aDebugScrollOverTheSidebarDismissesAShownHoverCard(verb: String) throws {
        let h = try Self.harness()
        defer { h.tearDown() }
        h.cards.pointerMoved(to: CGPoint(x: h.source.anchor.midX, y: h.source.anchor.midY))
        try #require(h.cards.isShowing(h.source.target.id), "the move onto the target showed no card: \(h.cards.machine.phase)")
        let card = try #require(h.cards.panel?.cardFrame)
        let height = h.window.contentView?.bounds.height ?? h.window.frame.height
        let onScreen = h.window.convertPoint(toScreen: NSPoint(x: h.point.x, y: height - h.point.y))
        try #require(!card.contains(onScreen), "the scroll's point \(onScreen) is on the card \(card): the card would take it")

        let reply = h.scroll(verb)
        #expect(reply["error"] == nil, "\(verb) failed: \(reply)")
        #expect(!h.cards.isShowing(h.source.target.id),
                "\(verb)'s scroll left the hover card up: it did not pass the hover cards' event monitor, as a real one does")
    }
}
