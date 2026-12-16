public import AppKit
public import CmuxNextDesign

/// The card for another of the person's machines asking this Mac (``ReadGrantAskModel``): a folder to
/// read, or one call that touches credentials or startup files. The cmux dialog card in the floating
/// dialog panel, as the join consent sheet (``JoinConsentAskPanel``): over every app, never taking the
/// keyboard or the frontmost app.
///
/// SECURITY: only the person's own click answers Allow (``CmuxDialogPersonClick``), never a key, an
/// Accessibility press or a program's click. Not now takes any press: it grants nothing.
///
/// A screenshot or a screen recording shows the card like any other window (the default sharing type, not
/// `.none`; Leo 2026-12-13: "i also want it to be screenshot/screen-recordable. right now i cant even take a
/// picture of it"). It holds no secret (who asks and for which folder), and seeing Allow does not answer it:
/// the click check above does.
@MainActor
public final class ReadGrantAskPanel: CmuxFloatingDialogPanel {
    /// Weak: the model's `present` owns this panel.
    weak var model: ReadGrantAskModel?
    let content: ReadGrantAskView
    let personClick = CmuxDialogPersonClick()
    /// Whether an event is the person's own input (the app's strict source check); with none set, none is.
    public var isPersonEvent: @MainActor (NSEvent) -> Bool {
        get { personClick.isPersonEvent }
        set { personClick.isPersonEvent = newValue }
    }
    /// The event the app is handling now (tests set it).
    var eventInHand: @MainActor () -> NSEvent? {
        get { personClick.eventInHand }
        set { personClick.eventInHand = newValue }
    }

    public init(model: ReadGrantAskModel) {
        self.model = model
        content = ReadGrantAskView(model: model)
        super.init(identifier: "cmux.readGrantAsk")
    }

    override public func sendEvent(_ event: NSEvent) {
        dispatch(event) { super.sendEvent(event) }
    }

    /// SECURITY: Allow answers here, from the person's click itself, never from the button's action.
    func dispatch(_ event: NSEvent, _ body: () -> Void) {
        if dispatching == 0 { actionInDispatch = false }
        dispatching += 1
        let control = personClick.dispatch(event, allows: { [content] in content.allows }, in: windowNumber, body)
        dispatching -= 1
        guard let control else {
            if let up = refusedClickOnAllow(event) {
                model?.allowRefused(why: isPersonEvent(up) ? "a click that began elsewhere, or too soon after the card showed"
                                                            : "a click that is not the HID system's own input (posted by a process or a remote driver)")
            } else if dispatching == 0, actionInDispatch, event.type == .keyDown {
                model?.allowRefused(why: "a key press on Allow")
            }
            return
        }
        let scope: ReadGrantScope = control === content.allowAll ? .all : .folder
        // task-owner: one answer per click; the card hides at once and the write ends on its own
        Task { [weak model] in await model?.answer(allow: true, scope: scope) }
    }

    private var dispatching = 0
    private var actionInDispatch = false

    private func refusedClickOnAllow(_ event: NSEvent) -> NSEvent? {
        let up = event.type == .leftMouseDown ? eventInHand() : event
        guard let up, up.type == .leftMouseUp, up.windowNumber == windowNumber else { return nil }
        let hit = content.allows.contains { $0.isEnabled && $0.bounds.contains($0.convert(up.locationInWindow, from: nil)) }
        return hit ? up : nil
    }

    /// Allow's action outside any click of this card grants nothing, and the card says why.
    func allowActionPressed() {
        guard dispatching == 0 else { return actionInDispatch = true }
        // task-owner: shows the reason after the action returns, so the rebuild never removes a button mid-action
        Task { [weak model] in model?.allowRefused(why: "a press of Allow that is not a click (Accessibility or a program)") }
    }

    /// Shows or hides the card (``ReadGrantAskModel/present``).
    public func setShown(_ shown: Bool) {
        guard shown, model?.ask != nil else { return hide() }
        content.rebuild()
        present(content)
    }
}

/// The card's content: who asks for which folder (or which call), what Allow does, Not now (Escape) and
/// Always Allow This Folder (person-only, no key); on a read ask, Allow All Reads (person-only) when acpmux takes it.
@MainActor
public final class ReadGrantAskView: CmuxDialogHostView {
    weak var model: ReadGrantAskModel?
    var allow: NSControl? { card?.buttonView("allow") }
    var allowAll: NSControl? { card?.buttonView("allowAll") }
    /// Every button that allows: only the person's own click on one answers.
    var allows: [NSControl] { [allow, allowAll].compactMap { $0 } }

    public init(model: ReadGrantAskModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 432, height: 160))
        setAccessibilityIdentifier("cmux.readGrantAsk.content")
        rebuild()
    }

    func rebuild() {
        guard let model, let ask = model.ask else { return }
        var buttons = [CmuxDialogButton(id: "deny", title: ReadGrantAskStrings.notNow, role: .cancel)]
        // Leo, 2026-12-13: "there should be a \"these are whitelisted files/folders and you dont have to keep asking\"".
        if ask.kind == .read, model.allowsAll {
            buttons.append(CmuxDialogButton(id: "allowAll", title: ReadGrantAskStrings.allowAll, role: .normal, personOnly: true))
        }
        buttons.append(CmuxDialogButton(id: "allow", title: ask.kind == .read ? ReadGrantAskStrings.allow : ReadGrantAskStrings.allowOnce,
                                        role: .default, personOnly: true))
        let spec = CmuxDialogSpec(
            title: ReadGrantAskStrings.title(ask),
            lines: ReadGrantAskStrings.lines(ask, allowsAll: model.allowsAll),
            buttons: buttons,
            identifier: "cmux.readGrantAsk.card", error: model.askError)
        let card = draw(spec) { [weak self] id in
            if id == "deny" { self?.denyPressed() }
            if id == "allow" || id == "allowAll" { (self?.window as? ReadGrantAskPanel)?.allowActionPressed() }
        }
        card.buttonView("allow")?.setAccessibilityIdentifier("cmux.readGrantAsk.allow")
        card.buttonView("allowAll")?.setAccessibilityIdentifier("cmux.readGrantAsk.allowAll")
        card.buttonView("deny")?.setAccessibilityIdentifier("cmux.readGrantAsk.deny")
        card.setButtonsEnabled(model.writing != true)
    }

    // task-owner: one answer per press; the card hides at once and the write ends on its own
    private func denyPressed() { Task { [weak model] in await model?.answer(allow: false) } }
}
