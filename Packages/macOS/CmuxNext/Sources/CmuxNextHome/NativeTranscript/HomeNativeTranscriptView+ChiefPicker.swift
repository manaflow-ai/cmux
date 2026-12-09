import AppKit

/// The Chief's model picker (``HomeChiefPickerController``): one floating panel for a Chief chat, centred under the
/// header's name pill ("Chief >"). That pill opens it, and so does the pill in Meet Chief's own messages
/// ("You can change the model here:"), which opens the same panel in the same place: the person learns where the
/// model is changed, and the chat under it never moves (the panel is its own window; the chat's layout does not
/// hear of it). A click outside it (the message box, the chat) or Esc closes it.
///
/// The host keeps its values current (``showChiefPicker(_:)``) and runs its picks (``onChiefOnboarding``), whether
/// or not Meet Chief shows.
extension HomeNativeTranscriptView {
    func wireChiefPicker() {
        chiefPicker.onAction = { [weak self] action in self?.chiefOnboardingClicked(action) }
        chiefPicker.onKeyEquivalent = { [weak self] event in self?.chiefOnboarding.takeStyleKey(event) ?? false }
        chiefOnboarding.pickerIsOpen = { [weak self] in self?.chiefPicker.isOpen ?? false }
        chiefOnboarding.onLook = { [weak self] in self?.refreshChiefPicker() }
        chiefOnboarding.onPicker = { [weak self] style in
            guard let self else { return }
            if let style { openChiefPicker(in: style) } else { toggleChiefPicker() }
        }
    }

    /// The values the picker shows now: the Chief's engine, the startup check's answer and the permission mode. Nil
    /// for a chat with no picker (not a Chief's, or its engine is not this Mac's to set); an open picker closes.
    /// - Parameter state: The picker's values, nil for none.
    public func showChiefPicker(_ state: HomeChiefOnboardingState?) {
        chiefPickerState = state
        refreshChiefPicker()
    }

    /// What the picker can open with: its values once the startup check answered, and the chat's ink.
    private var chiefPickerLook: (context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk, solid: Bool)? {
        guard let state = chiefPickerState, state.setup.phase != .checking, let ink = chiefOnboarding.pickerInk else { return nil }
        return (HomeChiefPickerContext(state), ink, chiefOnboarding.pickerIsSolid)
    }

    /// An open picker takes the newest values and ink, or closes when there are none.
    func refreshChiefPicker() {
        guard chiefPicker.isOpen else { return }
        guard let look = chiefPickerLook else { return chiefPicker.close() }
        chiefPicker.update(context: look.context, ink: look.ink, solid: look.solid)
    }

    /// The name pill's click, and the click of the pill in Meet Chief's messages: the picker opens under the
    /// header's name pill, or closes when it is open.
    /// - Returns: False when this chat has no picker to open (the host shows the Chief's settings card instead).
    @discardableResult
    public func toggleChiefPicker() -> Bool {
        guard let look = chiefPickerLook, window != nil, !namePill.isHiddenOrHasHiddenAncestor else { return false }
        chiefPicker.toggle(from: namePill, style: .current, context: look.context, ink: look.ink, solid: look.solid)
        return true
    }

    /// Opens the picker in layout `style` (the DEV bar, Control-Option-1 to 4), in the old one's place.
    func openChiefPicker(in style: HomeChiefPickerStyle) {
        guard let look = chiefPickerLook, window != nil, !namePill.isHiddenOrHasHiddenAncestor else { return }
        chiefPicker.open(from: namePill, style: style, context: look.context, ink: look.ink, solid: look.solid)
    }

    /// Whether the picker is on screen.
    public var isChiefPickerOpen: Bool { chiefPicker.isOpen }

    /// Closes the picker (the chat left the screen, or another popover of the header opens).
    public func closeChiefPicker() { chiefPicker.close() }
}
