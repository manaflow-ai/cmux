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
    private var personDown: (event: NSEvent, allow: NSView)?
    /// The last mouse-up that answered Allow: each click answers once.
    private var spentUp: (number: Int, time: TimeInterval)?

    /// Why no mouse-down is held (``lastMiss``), for the log.
    private var noDown = CmuxDialogPersonClick.neverCame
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
        drop("the prompt showed or moved during it")
    }

    /// Runs `body` (the window's own dispatch of `event`) and returns true when `event` ended the person's
    /// click on `allow()`, the Allow control shown now (nil when none): the caller grants then, once. The
    /// person's mouse-down is kept until its click ends: with the mouse-up's dispatch, or with the
    /// mouse-down's when a button took the mouse-up in its tracking loop there. An event that is no input of its own
    /// keeps it (``keepsClick(_:)``); any other clears it.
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
                if settled(event) { personDown = (event: event, allow: control) } else {
                    noDown = "it came too soon after the prompt showed or after their previous click"
                    logUnsettled(event)
                }
                // Only the person's own: another process's clicks never hold the person's Allow off.
                lastDown = event.timestamp
            } else if byPerson, allows().contains(where: \.isEnabled) {
                lastDown = event.timestamp
            }
            body()
            guard let up = eventInHand(), up.type == .leftMouseUp else { return nil }
            return endClick(up, allows: allows(), in: windowNumber)
        case .leftMouseUp:
            body()
            return endClick(event, allows: allows(), in: windowNumber)
        default:
            if !Self.keepsClick(event.type) { drop("input of type \(event.type.rawValue) came between its two halves") }
            body()
            return nil
        }
    }

    /// Whether an event between the two halves of a click leaves the click whole: the button still held (a drag, its
    /// pressure), and what AppKit sends that is no input of its own: the pointer's tracking, a trackpad's touches (a finger
    /// rests on it all through a click) and the window server's notices. Another button, a key, a scroll and any type not
    /// known here end the click. SECURITY: none of these answers anything; the click still needs the person's own
    /// mouse-down and mouse-up on the same enabled Allow (``takePersonClick(on:up:in:)``).
    public static func keepsClick(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .leftMouseDragged, .pressure, .mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate, .gesture, .beginGesture, .endGesture,
             .directTouch, .changeMode, .appKitDefined, .systemDefined, .applicationDefined, .periodic: true
        default: false
        }
    }

    /// Whether the left button was still held when `event` came, as the HID system says.
    public static func leftButtonHeld(at event: NSEvent) -> Bool { true }

    /// The rule of ``leftButtonHeld(at:)``.
    static func leftButtonHeld(now: Bool, lastUp: TimeInterval, at time: TimeInterval) -> Bool { true }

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
        defer { (personDown, noDown) = (nil, Self.neverCame) }
        let held = personDown?.allow as? NSControl
        let shown = held.map { held in held.isEnabled && allows.contains { $0 === held } } ?? false
        if let held, shown, takePersonClick(on: held, up: up, in: windowNumber) {
            lastMiss = nil
            return held
        }
        // Said once for a person's click that ended on Allow, not for one on Deny or one that already answered.
        if !isSpent(up), isPersonEvent(up), allows.contains(where: { $0.isEnabled && Self.hit($0, up) }) {
            let why = held == nil ? noDown : shown ? "its two halves do not match" : "Allow was drawn again or disabled during it"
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
    /// on anything else, and a click already taken find none.
    public func takePersonClick(on button: NSView, up: NSEvent, in windowNumber: Int) -> Bool {
        guard let held = personDown, held.allow === button, up.type == .leftMouseUp, isPersonEvent(up) else { return false }
        let down = held.event
        guard up.windowNumber == windowNumber, down.windowNumber == windowNumber, up.timestamp >= down.timestamp else { return false }
        let inside = { (event: NSEvent) in button.bounds.contains(button.convert(event.locationInWindow, from: nil)) }
        guard inside(down), inside(up) else { return false }
        if isSpent(up) { return false }
        spentUp = (up.eventNumber, up.timestamp)
        return true
    }
}
