import AppKit
@testable import CmuxNextDesign
import Testing

/// SECURITY: the person's press on Allow answers whatever its firmness, and a press that does not answer says why.
/// A firm press on a Force Touch trackpad is one click: past its second stage the system sends the Look Up request
/// (`quickLook`) while the button is still held. A press that first gives the card the keyboard has the button's hover
/// events around it. And a button's tracking loop can take the mouse-up inside the mouse-down's dispatch. A click that
/// came too soon, and one no person made, still answer nothing.
@MainActor struct PersonClickFirmPressTests {
    /// A card with one Allow that showed at uptime 0, with the real cards' half second.
    @MainActor final class Card {
        let click = CmuxDialogPersonClick(activationDelay: 0.5)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        let allow = NSButton(frame: NSRect(x: 20, y: 20, width: 80, height: 30))
        /// The event in hand after a dispatch (`NSApp.currentEvent`).
        var inHand: NSEvent?
        /// Whether the left button is still held when an event comes.
        var held = true
        private var posted: Set<ObjectIdentifier> = []
        private var number = 0
        private(set) var clock: TimeInterval = 10

        init() {
            _ = NSApplication.shared
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(allow)
            click.isPersonEvent = { [unowned self] in !posted.contains(ObjectIdentifier($0)) }
            click.eventInHand = { [unowned self] in inHand }
            click.leftButtonHeld = { [unowned self] _ in held }
            click.shown(at: 0)
        }

        /// One half of a click on Allow, `after` seconds past the last event; `byPerson` false: posted by a process.
        func mouse(_ type: NSEvent.EventType, after: TimeInterval, byPerson: Bool = true) throws -> NSEvent {
            number += 1
            clock += after
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 60, y: 35), modifierFlags: [], timestamp: clock,
                                                        windowNumber: window.windowNumber, context: nil, eventNumber: number,
                                                        clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            if !byPerson { posted.insert(ObjectIdentifier(event)) }
            return event
        }

        /// Dispatches `event` as a panel's `sendEvent` does (`inside`: the window's own dispatch); whether it answered Allow.
        @discardableResult func send(_ event: NSEvent, inside: () -> Void = {}) -> Bool {
            inHand = event
            return click.dispatch(event, allow: { [self] in allow }, in: window.windowNumber, inside)
        }

        /// The person's mouse-down, the events between, their mouse-up; whether the click answered Allow.
        func press(between: [NSEvent.EventType] = []) throws -> Bool {
            send(try mouse(.leftMouseDown, after: 2))
            for type in between { #expect(!send(PersonClickOtherEventsTests.typed(type)), "\(type.rawValue) answers nothing") }
            return send(try mouse(.leftMouseUp, after: 0.1))
        }
    }

    /// A light tap, a firm press (pressure changes, a drag that stays on the button) and a force click (the press past
    /// its second stage) each answer Allow, once.
    @Test(arguments: [[NSEvent.EventType](), [.pressure, .pressure, .leftMouseDragged, .pressure], [.pressure, .quickLook, .pressure]])
    func aPressOfAnyFirmnessAnswers(_ between: [NSEvent.EventType]) throws {
        let card = Card()
        #expect(try card.press(between: between))
        #expect(card.click.lastMiss == nil)
        #expect(!card.send(try card.mouse(.leftMouseUp, after: 0.1)), "one click answers once")
    }

    /// The press that gives the card the keyboard: the panel becomes key on the mouse-down, and AppKit wakes the button's
    /// hover area (`.activeInKeyWindow`) inside that dispatch or right after it.
    @Test func aPressThatTakesTheKeyboardAnswers() throws {
        let card = Card()
        card.send(try card.mouse(.leftMouseDown, after: 2)) { card.send(PersonClickOtherEventsTests.typed(.mouseEntered)) }
        #expect(card.send(try card.mouse(.leftMouseUp, after: 0.1)), "inside the mouse-down's dispatch")
        #expect(try card.press(between: [.appKitDefined, .mouseEntered, .cursorUpdate]), "after it")
    }

    /// A click that begins too soon after the card showed, or after the person's previous mouse-down, answers nothing
    /// and says so.
    @Test func aClickTooSoonAnswersNothingAndSaysWhy() throws {
        let card = Card()
        card.click.shown(at: card.clock)
        card.send(try card.mouse(.leftMouseDown, after: 0.2))
        #expect(!card.send(try card.mouse(.leftMouseUp, after: 0.1)), "200 ms after the card showed")
        #expect(card.click.lastMiss == "it came too soon after the prompt showed or after their previous click")
        card.send(try card.mouse(.leftMouseDown, after: 0.2))
        #expect(!card.send(try card.mouse(.leftMouseUp, after: 0.1)), "300 ms after the previous mouse-down")
        #expect(try card.press(), "a settled click answers")
    }

    /// A click no person made answers nothing, whatever comes between its halves.
    @Test func aClickNoPersonMadeAnswersNothing() throws {
        let card = Card()
        let between: [NSEvent.EventType] = [.pressure, .quickLook, .mouseEntered]
        for (down, up) in [(false, false), (false, true), (true, false)] {
            card.send(try card.mouse(.leftMouseDown, after: 2, byPerson: down))
            for type in between { card.send(PersonClickOtherEventsTests.typed(type)) }
            #expect(!card.send(try card.mouse(.leftMouseUp, after: 0.1, byPerson: up)), "person's down: \(down), up: \(up)")
        }
        #expect(try card.press(between: between), "the person's own click")
    }

    /// The button's tracking loop took the mouse-up inside the mouse-down's dispatch. With that mouse-up in hand the
    /// click answers. With a later event in hand (a trackpad's pressure change as the finger lifts) the mouse-up never
    /// reaches the check: the click answers nothing, and says so at once, as no later event would.
    @Test func aMouseUpTakenInsideTheMouseDownsDispatchAnswersOrSaysWhy() throws {
        let card = Card()
        var down = try card.mouse(.leftMouseDown, after: 2)
        let up = try card.mouse(.leftMouseUp, after: 0.1)
        #expect(card.send(down) { card.inHand = up }, "the mouse-up in hand")
        down = try card.mouse(.leftMouseDown, after: 2)
        #expect(!card.send(down) {
            card.held = false
            card.inHand = PersonClickOtherEventsTests.typed(.pressure)
        })
        #expect(card.click.lastMiss == "its mouse-up was taken inside the mouse-down's dispatch and never reached the check")
        // The button still held after the dispatch (the mouse-up comes as an event of its own): nothing is said yet.
        card.held = true
        #expect(try card.press())
        #expect(card.click.lastMiss == nil)
    }
}
