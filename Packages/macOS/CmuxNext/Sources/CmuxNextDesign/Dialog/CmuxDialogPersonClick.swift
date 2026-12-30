public import AppKit
internal import os

/// SECURITY: the Allow of a consent prompt that only the person at this Mac may answer (the join
/// consent sheet, the cookie import panel). As macOS's own privacy prompts take no posted input, the
/// grant comes from the person's own click on Allow, read from the click's events in the prompt
/// window's dispatch (`NSWindow.sendEvent`), never from the button's action: an Accessibility press,
/// a programmatic click, a key, or a click another process posts (CGEventPost: a computer-use agent,
/// a script) reaches no grant. ``isPersonEvent`` decides which events are the person's (the app's
/// strict HID-system check, `PersonInputCheck`); with none set, none is.
///
/// Like Chrome's permission prompts (`InputEventActivationProtector`), a click that begins less than
/// ``activationDelay`` after the prompt shows or moves (``shown(at:)``), or less than that after the
/// person's previous mouse-down (a run of fast clicks), is not taken: a click the person aimed at what was
/// there before the prompt never answers it.
@MainActor
public final class CmuxDialogPersonClick {
    /// Whether an event is the person's own input; with none set, none is.
    public var isPersonEvent: @MainActor (NSEvent) -> Bool = { _ in false }
    /// The event the app is handling now (tests set it).
    public var eventInHand: @MainActor () -> NSEvent? = { NSApp.currentEvent }
    /// Whether the left button was still held when an event came (tests set it).
    public var leftButtonHeld: @MainActor (NSEvent) -> Bool = CmuxDialogPersonClick.leftButtonHeld(at:)
    /// How long after the prompt shows, and after the previous mouse-down, a click is not taken
    /// (worked out at each click).
    public var activationDelay: TimeInterval { delay() }
    private let delay: @MainActor () -> TimeInterval
    /// When the prompt showed or last moved, in system uptime (`NSEvent.timestamp`).
    private var shownAt: TimeInterval?
    /// The person's previous mouse-down in the prompt (a run of fast clicks is not taken).
    private var lastDown: TimeInterval?
    /// The person's own mouse-down that began the click going on now, with the Allow control enabled when
    /// it came, held until the click ends: AppKit may hand a button the mouse-up in its tracking loop,
    /// inside the mouse-down's dispatch, or (a displayed, non-activating panel) dispatch the mouse-up as
    /// an event of its own (HQ#5121). A click begun while Allow was disabled holds none.
    private var personDown: (event: NSEvent, allow: NSView, place: NSPoint?)?
    /// The last mouse-up that answered Allow: each click answers once.
    private var spentUp: (number: Int, time: TimeInterval)?

    /// Why no mouse-down is held (``lastMiss``), for the log.
    private var noDown = CmuxDialogPersonClick.neverCame
    private static let moved = "the prompt showed or moved during it"
    private static let neverCame = "no mouse-down of it reached the prompt"
    /// Why the person's last mouse-up on an enabled Allow did not answer it; nil when it did. Fixed words and an event's
    /// type only: no place, no text.
    private(set) var lastMiss: String?

    /// - Parameter activationDelay: Chrome's guard against a click aimed at what was there before the
    ///   prompt; 0 takes a click at once (``shown(at:)`` is then not needed).
    public init(activationDelay: TimeInterval = 0) {
        delay = { activationDelay }
    }

    /// - Parameter activationDelay: the delay as of each click (one that follows a live setting,
    ///   such as the system's double-click interval).
    public init(activationDelay: @escaping @MainActor () -> TimeInterval) {
        delay = activationDelay
    }

    /// The prompt shows, or moves under the pointer, now: a click begun before `uptime` plus
    /// ``activationDelay`` is not taken, and a click held now is dropped.
    public func shown(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        shownAt = uptime
        drop(Self.moved)
    }

    /// Runs `body` (the window's own dispatch of `event`) and returns true when `event` ended the person's
    /// click on `allow()`, the Allow control shown now (nil when none): the caller grants then, once. The
    /// person's mouse-down is kept until its click ends: with the mouse-up's dispatch, or with the
    /// mouse-down's when a button took the mouse-up in its tracking loop there. An event that is no input of its own
    /// keeps it (``keepsClick(_:leftButtonHeld:)``); any other clears it, as does a move of the prompt.
    public func dispatch(_ event: NSEvent, allow: @MainActor () -> NSControl?, in windowNumber: Int, _ body: () -> Void) -> Bool {
        dispatch(event, allows: { allow().map { [$0] } ?? [] }, in: windowNumber, body) != nil
    }

    /// ``dispatch(_:allow:in:_:)`` for a prompt with several ways to allow (a device asking to control this Mac:
    /// Allow Once, Always Allow View Only, Always Allow Full Control): returns the one of `allows()` the person's
    /// click ended on, nil for none.
    public func dispatch(_ event: NSEvent, allows: @MainActor () -> [NSControl], in windowNumber: Int,
                         _ body: () -> Void) -> NSControl? {
        switch event.type {
        case .leftMouseDown:
            personDown = nil
            let byPerson = isPersonEvent(event)
            noDown = byPerson ? "its mouse-down was not on an enabled Allow" : "its mouse-down was not the person's own input"
            if byPerson, let control = allows().first(where: { $0.isEnabled && Self.hit($0, event) }) {
                if settled(event) { personDown = (event, control, Self.place(of: control)) } else {
                    noDown = "it came too soon after the prompt showed or after their previous click"
                    logUnsettled(event)
                }
                // Only the person's own: another process's clicks never hold the person's Allow off.
                lastDown = event.timestamp
            } else if byPerson, allows().contains(where: \.isEnabled) {
                lastDown = event.timestamp
            }
            body()
            guard let up = eventInHand(), up.type == .leftMouseUp else {
                saysALostMouseUp(after: event)
                return nil
            }
            return endClick(up, allows: allows(), in: windowNumber)
        case .leftMouseUp:
            body()
            return endClick(event, allows: allows(), in: windowNumber)
        default:
            // An Allow drawn again has left the window: the mouse-up refuses and names it (``endClick(_:allows:in:)``).
            if let held = personDown, held.allow.window != nil, !Self.isStill(held.allow, at: held.place) { drop(Self.moved) }
            if !Self.keepsClick(event, leftButtonHeld: leftButtonHeld) {
                drop(Self.pointerEvents.contains(event.type) ? "the button came up during it, with no mouse-up sent"
                    : "input of type \(event.type.rawValue) came between its two halves")
            }
            body()
            return nil
        }
    }

    /// Whether an event between the two halves of a click leaves the click whole. SECURITY: none of these answers
    /// anything; the click still needs the person's own mouse-down and mouse-up on the same enabled Allow, in the same
    /// place (``takePersonClick(on:up:in:)``). Any other event, and any type not known here, ends the click.
    /// - The held button's own: a drag, its pressure, and the Look Up request (`quickLook`) a Force Touch trackpad sends
    ///   when the same press goes past its second stage (a force click): a firm press is still one click.
    /// - The pointer's tracking (moved, entered, exited, cursor), only while the button is held (`leftButtonHeld`): with
    ///   it up, the mouse-up was lost and that click is over.
    /// - A trackpad's touches: a finger rests on it all through a click. A gesture made of them (magnify, swipe, rotate)
    ///   is an input of its own and ends it.
    /// - AppKit's and the app's own notices, and AppKit's timer.
    /// - Of `systemDefined`, only the window server's notice that a mouse button changed, which comes with each click
    ///   (another button's press is also an event of its own, which ends it). Its other kinds carry input (media keys).
    public static func keepsClick(_ event: NSEvent, leftButtonHeld: @MainActor (NSEvent) -> Bool) -> Bool {
        switch event.type {
        case .leftMouseDragged, .pressure, .quickLook, .gesture, .beginGesture, .endGesture, .appKitDefined, .applicationDefined, .periodic: true
        case _ where pointerEvents.contains(event.type): leftButtonHeld(event)
        case .systemDefined: event.subtype.rawValue == mouseButtonsNotice
        default: false
        }
    }

    private static let pointerEvents: Set<NSEvent.EventType> = [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate]
    /// IOKit's `NX_SUBTYPE_AUX_MOUSE_BUTTONS`.
    private static let mouseButtonsNotice: Int16 = 7

    /// Whether the left button was still held when `event` came, as the HID system says.
    public static func leftButtonHeld(at event: NSEvent) -> Bool {
        let sinceUp = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseUp)
        return leftButtonHeld(now: NSEvent.pressedMouseButtons & 1 != 0, lastUp: ProcessInfo.processInfo.systemUptime - sinceUp, at: event.timestamp)
    }

    /// The rule of ``leftButtonHeld(at:)``. The state is read when the event is handled: a busy app reads a move from
    /// before the mouse-up after the button came up, and that mouse-up is still to come. So the button counts as up only
    /// when it came up clearly before the event (the two clocks are read apart).
    static func leftButtonHeld(now: Bool, lastUp: TimeInterval, at time: TimeInterval) -> Bool {
        now || lastUp > time - 0.02
    }

    /// Where `view` is on the screen; nil outside a window.
    public static func place(of view: NSView) -> NSPoint? {
        view.window.map { $0.convertPoint(toScreen: view.convert(view.bounds, to: nil).origin) }
    }

    /// Whether `view` is where it was at `place`, to the point (a prompt that moved is not what the person aimed at).
    /// An Allow in no window has no place: still while it stays in none (a sheet's content not yet shown, as its tests
    /// drive it; no event of a window's reaches one).
    public static func isStill(_ view: NSView, at place: NSPoint?) -> Bool {
        guard let place, let now = Self.place(of: view) else { return place == nil && view.window == nil }
        return abs(now.x - place.x) < 1 && abs(now.y - place.y) < 1
    }

    /// The button's tracking loop took the mouse-up inside the mouse-down's dispatch and left another event in hand (a
    /// trackpad's pressure change as the finger lifts): that mouse-up never passes ``dispatch(_:allows:in:_:)``, so no
    /// later event would say the click was not taken. Said here, once; the click answers nothing (its mouse-up was
    /// never seen, so it cannot be checked).
    private func saysALostMouseUp(after down: NSEvent) {
        guard personDown != nil, let now = eventInHand(), now !== down, !leftButtonHeld(now) else { return }
        drop("its mouse-up was taken inside the mouse-down's dispatch and never reached the check")
        lastMiss = noDown
        Self.log.notice("a person's click on Allow was not taken: \(self.noDown, privacy: .public)")
    }

    private func drop(_ why: String) {
        if personDown != nil { noDown = why }
        personDown = nil
    }

    /// Whether `event` falls on `control`: of several Allows, the one the mouse-down is on holds it (a click
    /// begun off every Allow holds none, as ``takePersonClick(on:up:in:)`` would refuse it).
    private static func hit(_ control: NSControl, _ event: NSEvent) -> Bool {
        control.bounds.contains(control.convert(event.locationInWindow, from: nil))
    }

    /// Whether a mouse-down came late enough to be aimed at the prompt (Chrome's
    /// `IsPossiblyUnintendedInteraction`): not within ``activationDelay`` of the prompt showing, nor of the
    /// person's previous mouse-down. A prompt with a delay that never said it showed takes none.
    private func settled(_ down: NSEvent) -> Bool {
        let activationDelay = activationDelay
        guard activationDelay > 0 else { return true }
        guard let shownAt, down.timestamp >= shownAt + activationDelay else { return false }
        return lastDown.map { down.timestamp >= $0 + activationDelay } ?? true
    }

    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "person-click")

    /// A person's click on Allow not taken for coming too soon: how soon, so a prompt that seems slow to answer can be
    /// told from one whose clicks were dropped (no event content is logged).
    private func logUnsettled(_ down: NSEvent) {
        let delay = Int(activationDelay * 1000)
        guard let shownAt else { return Self.log.notice("a person's click on Allow came before the prompt said it showed: not taken") }
        let since = down.timestamp - max(shownAt, lastDown ?? 0)
        Self.log.notice("a person's click on Allow came \(Int(since * 1000), privacy: .public) ms after the prompt showed or their previous click (under \(delay, privacy: .public) ms): not taken")
    }

    private func endClick(_ up: NSEvent, allows: [NSControl], in windowNumber: Int) -> NSControl? {
        let byPerson = isPersonEvent(up)
        defer {
            if byPerson { noDown = Self.neverCame } else { drop("a mouse-up that was not the person's own input ended it") }
            personDown = nil
        }
        let held = personDown?.allow as? NSControl
        let shown = held.map { held in held.isEnabled && allows.contains { $0 === held } } ?? false
        if let held, shown, takePersonClick(on: held, up: up, in: windowNumber) {
            lastMiss = nil
            return held
        }
        // Said once for a person's click that ended on Allow, not for one on Deny or one that already answered.
        if !isSpent(up), byPerson, allows.contains(where: { $0.isEnabled && Self.hit($0, up) }) {
            let still = personDown.map { Self.isStill($0.allow, at: $0.place) } ?? true
            let why = held == nil ? noDown : !shown ? "Allow was drawn again or disabled during it"
                : still ? "its two halves do not match" : Self.moved
            lastMiss = why
            Self.log.notice("a person's click on Allow was not taken: \(why, privacy: .public)")
        }
        return nil
    }

    private func isSpent(_ up: NSEvent) -> Bool { spentUp.map { $0.number == up.eventNumber && $0.time == up.timestamp } ?? false }

    /// SECURITY: whether `up` ends a click on `button` that is the person's own, taken once: this holds the
    /// person's mouse-down on the button, taken while that same button was shown and enabled, and `up` is
    /// the person's mouse-up on it, not one taken before. A click another process (or DEBUG automation)
    /// posts, a click begun while Allow was disabled or on a button since rebuilt, a click begun or ended
    /// on anything else, a click the prompt moved under, and a click already taken find none.
    public func takePersonClick(on button: NSView, up: NSEvent, in windowNumber: Int) -> Bool {
        guard let held = personDown, held.allow === button, up.type == .leftMouseUp, isPersonEvent(up) else { return false }
        let down = held.event
        guard up.windowNumber == windowNumber, down.windowNumber == windowNumber, up.timestamp >= down.timestamp else { return false }
        let inside = { (event: NSEvent) in button.bounds.contains(button.convert(event.locationInWindow, from: nil)) }
        guard inside(down), inside(up), Self.isStill(button, at: held.place) else { return false }
        if isSpent(up) { return false }
        spentUp = (up.eventNumber, up.timestamp)
        return true
    }
}
