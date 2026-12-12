public import AppKit

/// What had the keyboard when a New Tab key hold opened. A hold that ends with no field ready gives its keys on to what
/// has the keyboard then, but never to this: when nothing took the keyboard since the opening, the person typed those
/// keys for the new page, and what would get them is the terminal he left. A typed line with Return ran there (a slow
/// page start in a pane that is not the focused one, a Cmd-N that failed; in the nightly from 2026-10-11).
///
/// One case has no such view: the new tab took the page view that had the keyboard at the opening (the page of a New
/// Tab tab that the person did not use). The person left nothing then, and the hold drops no key (``newTabTook(_:)``).
///
/// It also keeps whether the person put the keyboard somewhere himself after the opening (``leftByPerson``). A hold
/// gives its field the keyboard at the field's readiness, a moment the person does not see. After Cmd-T then Cmd-L the
/// address field had the keyboard and its card was open; the page's readiness came a few frames later, the hold gave
/// the page the keyboard, the field resigned and the card closed (2026-12-08). The hold of a window learns of his move
/// (``personMoved(to:atGate:)``) from the command that made it or from the window's responder gate, which finds the
/// hold on its window (``NewTabHoldWindow``), and its owner then ends it with no keyboard move.
@MainActor
public final class NewTabHoldKeyboard {
    /// What a responder stands for when its own object can be made again while the hold lives; nil: itself.
    public typealias StandIn = @MainActor (NSResponder) -> AnyObject?

    /// The opening was the person's (a key, a click, a menu), or it replaced a hold of such an opening.
    public let persons: Bool
    private weak var owner: AnyObject?
    /// The view that drew the owner at the opening, when the owner is a page window. It is read then and not later: a
    /// pane keeps the page views that it does not show at the same place, so after a show 2 views are under one window.
    private weak var ownerView: NSView?
    /// The window whose keys the hold has: its owner is a view (or a page window) of this window.
    private weak var window: NSWindow?
    private let standIn: StandIn
    /// The hold ended with no field ready. Its owner sets this before the keys go on.
    public var endedUnready = false
    /// The keys that were not given on. A count: the text of a key is never kept or logged.
    public private(set) var dropped = 0
    /// The person put the keyboard in a text input himself after the opening: Focus Location, or a key or click of his
    /// that made a text input the window's first responder. It never turns false again: from then on the hold has no
    /// right to move the keyboard, at its field's readiness, at a focus settle or at the store's answer.
    public private(set) var leftByPerson = false
    /// The app's input dispatch, and the event that was in dispatch at the opening (the New Tab key or click), if one.
    private let dispatch: InputDispatchContext?
    private let openedBy: NSEvent?

    /// `standIn`: a terminal makes its surface view again at a replay, so that view stands for the terminal's host view.
    /// `replaced`: the hold that this opening replaces in the window, if one lives.
    /// `keyWindow`: the app's key window at the opening. `drawn`: the view that shows a page window's page now (a page
    /// in Chromium has its keys in a child window); it is asked here, one time, for a page window that is the key window.
    /// `dispatch`: the app's input dispatch, for the event of the opening and of each later move (``personMoved(to:atGate:)``).
    public init(in window: NSWindow, persons: Bool = true, replacing replaced: NewTabHoldKeyboard? = nil, standIn: @escaping StandIn = { _ in nil },
                keyWindow: NSWindow? = NSApp.keyWindow, drawn: (NSWindow) -> NSView? = { _ in nil }, dispatch: InputDispatchContext? = nil) {
        self.standIn = standIn
        self.window = window
        self.persons = persons || replaced?.persons == true
        self.dispatch = dispatch
        openedBy = dispatch?.event
        (window as? any NewTabHoldWindow)?.newTabHold = self
        // An opening that is not the person's (a script, the CLI, an agent): the held keys are what the person types
        // in the view they are in. No owner is recorded, so no key is dropped: that view gets them at an unready end.
        guard self.persons else { return }
        // A script's opening that replaces a hold of the person is not a moment that the person chose: the owner
        // stays what had the keyboard at the person's opening (a page that took the keyboard since then gets its keys).
        // Only for a hold of this window: a New Window hold is found from every window, and its owner is in the window
        // of its opening. The keys of this hold run in THIS window, so what has the keyboard here is the owner (below):
        // a line that the person typed in the other window runs in no view of this one.
        if !persons, let replaced, replaced.window === window {
            owner = replaced.owner
            ownerView = replaced.ownerView
            leftByPerson = replaced.leftByPerson // nor does a script's opening give the keyboard back to a hold
            return
        }
        // A page in Chromium has the keys in its own window, a child of the shell.
        if let key = keyWindow, key !== window, key.parent === window {
            owner = key
            ownerView = drawn(key)
        } else {
            owner = whatStands(for: window.firstResponder)
        }
    }

    /// A field editor stands for its field: one editor serves every field of a window.
    private func whatStands(for responder: NSResponder?) -> AnyObject? {
        if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate { return field }
        if let responder, let stand = standIn(responder) { return stand }
        return responder
    }

    /// The new tab has the page view `view` now, a view that was there before the opening. When what had the keyboard
    /// at the opening is in that view, the person left nothing: the keys that he types go where the keyboard was, and
    /// that is the new tab. The hold has no owner from now on, so an end with no field ready drops no key, and that
    /// view gets each of them. The owner is in `view` when it is a view of it (a page's web view), or a page window
    /// whose page `view` showed at the opening (a page in Chromium, whose keys are in a child window): the same view,
    /// not a view at the same place. A page window whose page another view showed then stays the owner.
    /// The hold's own window is the owner when no view had the keyboard at the opening: it is no page window, it
    /// stays the owner, and it has no such view.
    public func newTabTook(_ view: NSView) {
        guard let owner else { return }
        if (owner as? NSView)?.isDescendant(of: view) == true || ownerView === view { self.owner = nil }
    }

    /// The person put the keyboard somewhere himself, and `responder` has it now. When `responder` is a text input he
    /// can type into (a field, a field's editor, a text view), the hold is left: the address field, a sidebar field, a
    /// find bar. A page or a terminal is not counted: the new tab's own page is where the hold sends the keyboard, and
    /// for another pane the hold's own rules decide (the focus model's pane).
    ///
    /// Two callers. His Focus Location (a key, a menu, the palette), after it ran: its field can have had the keyboard
    /// already, so no responder changed, and a command that moved nothing (before the new tab shows) leaves no hold.
    /// And the window's responder gate (`atGate`): the window made `responder` its first responder while an event of
    /// his was in dispatch, not by the focus model and not by a move that the system routed. At the gate the event
    /// must be a key or a button of his and not the event of the opening: the opening's own event shows its page, and
    /// a pointer move, a scroll or a key-up puts the keyboard nowhere.
    public func personMoved(to responder: NSResponder?, atGate: Bool = false) {
        if atGate, let event = dispatch?.event, event === openedBy || !Self.isKeyOrButton(event.type) { return }
        guard let view = responder as? NSView, !view.isHiddenOrHasHiddenAncestor else { return }
        if (view as? NSText)?.isEditable == true || (view as? NSTextField)?.isEditable == true { leftByPerson = true }
    }

    private static func isKeyOrButton(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .keyDown, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp: true
        default: false
        }
    }

    /// Whether a held key that `responder` would get is dropped. It counts the key.
    public func drops(keyFor responder: NSResponder?) -> Bool {
        guard endedUnready, let owner, whatStands(for: responder) === owner else { return false }
        dropped += 1
        return true
    }
}

/// A window that keeps the keyboard record of its newest New Tab key hold, so that its responder gate can tell that
/// hold of a move the person made (``ResponderMoveGate/moved(to:)``). The hold sets it at its opening.
@MainActor
public protocol NewTabHoldWindow: AnyObject {
    /// The newest hold's keyboard record. Keep it weak: it is gone when its hold ended.
    var newTabHold: NewTabHoldKeyboard? { get set }
}
