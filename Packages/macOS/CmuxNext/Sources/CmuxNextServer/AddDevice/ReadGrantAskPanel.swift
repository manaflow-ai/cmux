public import AppKit
public import CmuxNextDesign

/// The card for another of the person's machines asking this Mac (``ReadGrantAskModel``): a folder to
/// read, or one call that touches credentials or startup files. The cmux dialog card in the floating
/// dialog panel, as the join consent sheet (``JoinConsentAskPanel``): over every app, never taking the
/// keyboard or the frontmost app.
///
/// SECURITY: left out of every capture cmux makes and refused by Computer Use (`sharingType = .none`);
/// only the person's own click answers Allow (``CmuxDialogPersonClick``), never a key, an Accessibility
/// press or a program's click; once one was refused, Touch ID or the login password is the other way. Not now
/// takes any press: it grants nothing.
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
        sharingType = .none
    }

    override public func sendEvent(_ event: NSEvent) {
        dispatch(event) { super.sendEvent(event) }
    }

    /// SECURITY: Allow answers here, from the person's click itself, never from the button's action.
    func dispatch(_ event: NSEvent, _ body: () -> Void) {
        if dispatching == 0 { actionInDispatch = false }
        dispatching += 1
        let taken = personClick.dispatch(event, allow: { [content] in content.allow }, in: windowNumber, body)
        dispatching -= 1
        guard taken else {
            if let up = refusedClickOnAllow(event) {
                model?.allowRefused(why: isPersonEvent(up) ? "a click that began elsewhere, or too soon after the card showed"
                                                            : "a click that is not the HID system's own input (posted by a process or a remote driver)")
            } else if dispatching == 0, actionInDispatch, event.type == .keyDown {
                model?.allowRefused(why: "a key press on Allow")
            }
            return
        }
        // task-owner: one answer per click; the card hides at once and the write ends on its own
        Task { [weak model] in await model?.answer(allow: true) }
    }

    private var dispatching = 0
    private var actionInDispatch = false

    private func refusedClickOnAllow(_ event: NSEvent) -> NSEvent? {
        let up = event.type == .leftMouseDown ? eventInHand() : event
        guard let up, up.type == .leftMouseUp, up.windowNumber == windowNumber, let allow = content.allow, allow.isEnabled else { return nil }
        return allow.bounds.contains(allow.convert(up.locationInWindow, from: nil)) ? up : nil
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
/// Allow (person-only, no key).
@MainActor
public final class ReadGrantAskView: CmuxDialogHostView {
    weak var model: ReadGrantAskModel?
    var allow: NSControl? { card?.buttonView("allow") }

    public init(model: ReadGrantAskModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 432, height: 160))
        setAccessibilityIdentifier("cmux.readGrantAsk.content")
        rebuild()
    }

    func rebuild() {
        guard let model, let ask = model.ask else { return }
        let spec = CmuxDialogSpec(
            title: ReadGrantAskStrings.title(ask),
            lines: ReadGrantAskStrings.lines(ask),
            buttons: [
                CmuxDialogButton(id: "deny", title: ReadGrantAskStrings.notNow, role: .cancel),
            ] + CmuxDialogButton.ownerWay(after: model.askError) + [
                CmuxDialogButton(id: "allow", title: ask.kind == .owner ? ReadGrantAskStrings.allowOnce : ReadGrantAskStrings.allow,
                                 role: .default, personOnly: true),
            ],
            identifier: "cmux.readGrantAsk.card", error: model.askError)
        let card = draw(spec) { [weak self] id in
            if id == "deny" { self?.denyPressed() }
            if id == "allow" { (self?.window as? ReadGrantAskPanel)?.allowActionPressed() }
            // SECURITY: any press may ask; only Touch ID or the login password answers.
            if id == "owner" { self?.ownerPressed() }
        }
        card.buttonView("allow")?.onRefusedPress = { [weak self] in (self?.window as? ReadGrantAskPanel)?.allowActionPressed() }
        card.buttonView("allow")?.setAccessibilityIdentifier("cmux.readGrantAsk.allow")
        card.buttonView("deny")?.setAccessibilityIdentifier("cmux.readGrantAsk.deny")
        card.setButtonsEnabled(model.writing != true)
    }

    // task-owner: one answer per press; the card hides at once and the write ends on its own
    private func denyPressed() { Task { [weak model] in await model?.answer(allow: false) } }

    // task-owner: one answer per press, after the device owner's own check in the model
    private func ownerPressed() { Task { [weak model] in await model?.answer(allow: true) } }
}
