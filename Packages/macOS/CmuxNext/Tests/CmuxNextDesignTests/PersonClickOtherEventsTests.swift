import AppKit
@testable import CmuxNextDesign
import Testing

/// SECURITY: the events AppKit sends a prompt between the two halves of the person's click on Allow. One that is no
/// input of its own (the pointer's tracking, a trackpad's touches, the window server's notices) leaves the click whole;
/// another press or key ends it.
@MainActor struct PersonClickOtherEventsTests {
    /// An event of any type: AppKit has no maker for a trackpad's.
    nonisolated final class Typed: NSEvent {
        var made = NSEvent.EventType.mouseMoved
        override var type: NSEvent.EventType { made }
        override var timestamp: TimeInterval { 0 }
        override var windowNumber: Int { 0 }
        override var subtype: NSEvent.EventSubtype { .mouseEvent }
    }

    static func typed(_ type: NSEvent.EventType) -> NSEvent {
        let event = Typed()
        event.made = type
        return event
    }

    nonisolated static let noInput: [NSEvent.EventType] = [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate, .appKitDefined,
                                               .applicationDefined, .periodic, .gesture, .beginGesture, .endGesture,
                                               .pressure, .leftMouseDragged]
    nonisolated static let input: [NSEvent.EventType] = [.rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .keyDown, .keyUp, .flagsChanged,
                                             .scrollWheel, .magnify, .swipe, .rotate, .smartMagnify, .quickLook,
                                             .directTouch, .changeMode, .systemDefined]

    /// A prompt with one Allow, and the person's clicks on it.
    @MainActor final class Prompt {
        let click = CmuxDialogPersonClick()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        var allow = NSButton(frame: NSRect(x: 20, y: 20, width: 80, height: 30))
        private var number = 0
        private var others: Set<Int> = []
        private var current: NSEvent?
        var held = true

        init() {
            _ = NSApplication.shared
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(allow)
            click.isPersonEvent = { [weak self] in self?.others.contains(ObjectIdentifier($0).hashValue) == false }
            click.eventInHand = { [weak self] in self?.current }
            click.leftButtonHeld = { [weak self] _ in self?.held == true }
        }

        /// Draws Allow again, in the same place.
        func redraw() {
            let new = NSButton(frame: allow.frame)
            allow.removeFromSuperview()
            window.contentView?.addSubview(new)
            allow = new
        }

        /// Dispatches `event`; whether it answered Allow.
        @discardableResult func send(_ event: NSEvent, inside: () -> Void = {}) -> Bool {
            current = event
            return click.dispatch(event, allow: { [self] in allow }, in: window.windowNumber, inside)
        }

        /// One half of a click, on Allow or beside it.
        @discardableResult func half(_ type: NSEvent.EventType, posted: Bool = false, beside: Bool = false, inside: () -> Void = {}) throws -> Bool {
            number += 1
            let event = try #require(NSEvent.mouseEvent(with: type, location: beside ? NSPoint(x: 150, y: 80) : NSPoint(x: 60, y: 35), modifierFlags: [],
                                                        timestamp: TimeInterval(number), windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: number, clickCount: 1, pressure: 1))
            if posted { others.insert(ObjectIdentifier(event).hashValue) }
            defer { others = [] }
            return send(event, inside: inside)
        }
    }

    @Test(arguments: noInput) func anEventThatIsNoInputLeavesTheClickWhole(_ type: NSEvent.EventType) throws {
        let prompt = Prompt()
        try prompt.half(.leftMouseDown)
        #expect(!prompt.send(Self.typed(type)))
        #expect(try prompt.half(.leftMouseUp), "between the halves")
        #expect(try !prompt.half(.leftMouseUp), "one click answers once")
        // Sent while the mouse-down is still in dispatch (the panel takes the keyboard there).
        try prompt.half(.leftMouseDown) { prompt.send(Self.typed(type)) }
        #expect(try prompt.half(.leftMouseUp), "inside the mouse-down's dispatch")
    }

    @Test(arguments: input) func anotherInputEndsTheClick(_ type: NSEvent.EventType) throws {
        let prompt = Prompt()
        try prompt.half(.leftMouseDown)
        prompt.send(Self.typed(type))
        #expect(try !prompt.half(.leftMouseUp))
        #expect(prompt.click.lastMiss == "input of type \(type.rawValue) came between its two halves")
    }

    /// The window server's notice of a mouse button's change comes with a click and leaves it whole; a media key's does not.
    @Test func onlyTheButtonNoticeOfTheSystemLeavesTheClickWhole() throws {
        let prompt = Prompt()
        let notice = { (subtype: Int16) throws -> NSEvent in
            try #require(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                            subtype: subtype, data1: 1, data2: 1))
        }
        for (subtype, whole) in [(Int16(7), true), (8, false), (1, false)] {
            try prompt.half(.leftMouseDown)
            prompt.send(try notice(subtype))
            #expect(try prompt.half(.leftMouseUp) == whole, "subtype \(subtype)")
        }
    }

    /// A mouse-up that never came: the pointer moves, or enters or leaves a button (all the prompts' buttons ask for),
    /// with the button up, and the click is over. With the button still held the same event leaves the click whole.
    @Test(arguments: [NSEvent.EventType.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate])
    func thePointersEventWithTheButtonUpEndsTheClick(_ type: NSEvent.EventType) throws {
        let prompt = Prompt()
        try prompt.half(.leftMouseDown)
        prompt.send(Self.typed(type))
        #expect(try prompt.half(.leftMouseUp), "the button still held")
        try prompt.half(.leftMouseDown)
        prompt.held = false
        prompt.send(Self.typed(type))
        #expect(try !prompt.half(.leftMouseUp))
        #expect(prompt.click.lastMiss == "the button came up during it, with no mouse-up sent")
        // A new click works.
        prompt.held = true
        try prompt.half(.leftMouseDown)
        #expect(try prompt.half(.leftMouseUp))
    }

    /// A move from before the mouse-up, read late (the button is up by then, its mouse-up still to come), is no lost one.
    @Test func theButtonIsReadAsOfTheEvent() {
        #expect(CmuxDialogPersonClick.leftButtonHeld(now: true, lastUp: 1, at: 5))
        #expect(CmuxDialogPersonClick.leftButtonHeld(now: false, lastUp: 6, at: 5))
        #expect(CmuxDialogPersonClick.leftButtonHeld(now: false, lastUp: 5, at: 5))
        #expect(!CmuxDialogPersonClick.leftButtonHeld(now: false, lastUp: 4.9, at: 5))
    }

    /// The prompt's window moves while the button is held: what the person aimed at is elsewhere, also when it moves back.
    @Test func aMoveOfThePromptEndsTheClick() throws {
        let prompt = Prompt()
        let origin = prompt.window.frame.origin
        try prompt.half(.leftMouseDown)
        prompt.window.setFrameOrigin(NSPoint(x: origin.x + 40, y: origin.y))
        #expect(try !prompt.half(.leftMouseUp))
        #expect(prompt.click.lastMiss == "the prompt showed or moved during it")
        try prompt.half(.leftMouseDown)
        prompt.window.setFrameOrigin(origin)
        prompt.send(Self.typed(.mouseMoved))
        prompt.window.setFrameOrigin(NSPoint(x: origin.x + 40, y: origin.y))
        #expect(try !prompt.half(.leftMouseUp), "moved and back")
        try prompt.half(.leftMouseDown)
        prompt.window.setFrame(prompt.window.frame, display: true)
        #expect(try prompt.half(.leftMouseUp), "placed again where it was")
    }

    /// With such events all around, nothing but the person's whole click on one enabled Allow answers.
    @Test func nothingElseAnswersWithThoseEventsBetween() throws {
        let prompt = Prompt()
        let between = { for type in Self.noInput { #expect(!prompt.send(Self.typed(type)), "\(type.rawValue)") } }
        between()
        #expect(try !prompt.half(.leftMouseUp), "no mouse-down")
        #expect(prompt.click.lastMiss == "no mouse-down of it reached the prompt")
        try prompt.half(.leftMouseDown, posted: true)
        between()
        #expect(try !prompt.half(.leftMouseUp), "a posted mouse-down")
        #expect(prompt.click.lastMiss == "its mouse-down was not the person's own input")
        try prompt.half(.leftMouseDown)
        between()
        #expect(try !prompt.half(.leftMouseUp, posted: true), "a posted mouse-up")
        #expect(try !prompt.half(.leftMouseUp), "a posted mouse-up ended the click")
        #expect(prompt.click.lastMiss == "a mouse-up that was not the person's own input ended it")
        try prompt.half(.leftMouseDown)
        try prompt.half(.leftMouseDown, posted: true)
        between()
        #expect(try !prompt.half(.leftMouseUp), "a posted mouse-down took the place of the person's")
        try prompt.half(.leftMouseDown, beside: true)
        between()
        #expect(try !prompt.half(.leftMouseUp), "begun beside Allow")
        #expect(prompt.click.lastMiss == "its mouse-down was not on an enabled Allow")
        try prompt.half(.leftMouseDown)
        between()
        #expect(try !prompt.half(.leftMouseUp, beside: true), "ended beside Allow")
        #expect(try !prompt.half(.leftMouseUp), "that click is over")
        prompt.allow.isEnabled = false
        try prompt.half(.leftMouseDown)
        prompt.allow.isEnabled = true
        between()
        #expect(try !prompt.half(.leftMouseUp), "begun while Allow was disabled")
        try prompt.half(.leftMouseDown)
        prompt.redraw()
        between()
        #expect(try !prompt.half(.leftMouseUp), "Allow was replaced")
        #expect(prompt.click.lastMiss == "Allow was drawn again or disabled during it")
        try prompt.half(.leftMouseDown)
        prompt.click.shown(at: 0)
        between()
        #expect(try !prompt.half(.leftMouseUp), "the prompt moved")
        try prompt.half(.leftMouseDown)
        between()
        #expect(try prompt.half(.leftMouseUp), "the person's own click")
        #expect(prompt.click.lastMiss == nil)
    }
}
