public import AppKit

/// Meet Chief (``HomeChiefOnboardingCard``) on the empty Chief chat: the host shows the state of the app's
/// ``ChiefOnboarding`` here and runs the clicks it reports (``onChiefOnboarding``). While it shows it takes the
/// first-run panel's place, between the header (and anything pinned under it) and the message box. The message box
/// stays live: the first message the person sends ends it, with Chief's greeting kept above that message.
extension HomeNativeTranscriptView {
    /// Meet Chief's view joins the chat, hidden, with its clicks, the message box and the keyboard wired (once, as
    /// the chat is made). A message typed in the box while it shows goes through it; Tab reaches its controls from
    /// the box, and Tab past the last one or Esc comes back.
    func wireChiefOnboarding() {
        chiefOnboarding.isHidden = true
        chiefOnboarding.onAction = { [weak self] action in self?.onChiefOnboarding(action) }
        chiefOnboarding.pickerAnchor = namePill
        transcript.onTakeSend = { [weak self] text in self?.chiefOnboarding.takeSend(text) ?? false }
        transcript.onComposerTab = { [weak self] backward in self?.chiefOnboarding.takeKeyboard(backward: backward) ?? false }
        chiefOnboarding.onLeaveKeyboard = { [weak self] in self?.transcript.focusPrimaryInputForTyping() }
        addSubview(chiefOnboarding)
    }

    /// The Chief's model picker (HomeChiefOnboardingCard+Picker.swift) shows `state`'s values; nil: this chat has none.
    public func showChiefPicker(_ state: HomeChiefOnboardingState?) { chiefOnboarding.showPicker(state) }
    /// The name pill's click: the picker opens under it, or closes. False: this chat has no picker to open.
    @discardableResult public func toggleChiefPicker() -> Bool { chiefOnboarding.togglePicker() }

    /// Shows Meet Chief at `state`, or removes it (nil). It rises in the first time it shows; a new state changes
    /// its content in place.
    /// - Parameter state: What Meet Chief shows, nil for none.
    public func showChiefOnboarding(_ state: HomeChiefOnboardingState?) {
        let appearing = chiefOnboarding.state == nil && state != nil
        if let state {
            chiefOnboarding.apply(state)
        } else if chiefOnboarding.state != nil {
            chiefOnboarding.clear()
        }
        chiefOnboarding.isHidden = state == nil
        // Meet Chief shows only its own messages: the chat's rows (an earlier conversation, when it was reopened
        // from the palette) hide while it shows and come back as they were when it ends (Lucas 2026-12-08).
        transcript.rowsHidden = state != nil
        updateFirstRun()
        needsLayout = true
        if appearing { chiefOnboarding.animateIn() }
    }

    /// Sends `text` to the Chief as the person's own message: the one Meet Chief took from the box, or a prompt
    /// clicked under Chief's messages. What the person typed in the box meanwhile stays there.
    /// - Parameter text: The message.
    public func sendChiefOnboardingHeld(_ text: String) {
        let typed = transcript.draftText
        chiefOnboarding.sendsHeld = true
        transcript.setDraft(text)
        let refused = transcript.sendDraft()
        chiefOnboarding.sendsHeld = false
        // Refused (the transcript is not ready): the text stays in the box for the person to send.
        if refused == nil { transcript.setDraft(typed) }
        transcript.focusPrimaryInputForTyping()
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Meet Chief is on screen (capture scenes settle on it).
    public var debugChiefOnboardingShown: Bool {
        !chiefOnboarding.isHiddenOrHasHiddenAncestor && chiefOnboarding.window != nil && chiefOnboarding.frame.height > 0
    }
    /// The state Meet Chief shows, nil for none.
    public var debugChiefOnboardingState: HomeChiefOnboardingState? { chiefOnboarding.state }
    #endif
}
