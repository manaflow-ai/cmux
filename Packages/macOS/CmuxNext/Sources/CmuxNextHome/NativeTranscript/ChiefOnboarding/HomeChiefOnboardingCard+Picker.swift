import AppKit

/// The Chief's model picker (``HomeChiefPickerController``): one floating panel for a Chief chat, centred under the
/// header's name pill ("Chief >"). That pill opens it, and so does the pill in Meet Chief's own messages
/// ("You can change the model here:"), which opens the same panel in the same place: the person learns where the
/// model is changed, and the chat under it never moves (the panel is its own window; the chat's layout does not
/// hear of it). A click outside it (the message box, the chat) or Esc closes it.
///
/// Meet Chief's view runs it because the picker draws in its ink and takes its layout keys; it works whether or
/// not Meet Chief shows. The host keeps its values current (``showPicker(_:)``) and runs its picks (`onAction`).
extension HomeChiefOnboardingCard {
    /// The picker's clicks and layout keys run through this view (once, as it is made).
    func wirePicker() {
        picker.onAction = { [weak self] action in self?.onAction(action) }
        picker.onKeyEquivalent = { [weak self] event in self?.takeStyleKey(event) ?? false }
    }

    /// The values the picker shows now: the Chief's engine, the startup check's answer and the permission mode. Nil
    /// for a chat with no picker (not a Chief's, or its engine is not this Mac's to set); an open picker closes.
    /// - Parameter state: The picker's values, nil for none.
    func showPicker(_ state: HomeChiefOnboardingState?) {
        pickerState = state
        refreshPicker()
    }

    /// What the picker can open with: its values once the startup check answered, the chat's ink, and the header's
    /// name pill while that is on screen.
    private var pickerLook: (anchor: NSView, context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk)? {
        guard let state = pickerState, state.setup.phase != .checking, let ink = pickerInk,
              let anchor = pickerAnchor, anchor.window != nil, !anchor.isHiddenOrHasHiddenAncestor else { return nil }
        return (anchor, HomeChiefPickerContext(state), ink)
    }

    /// An open picker takes the newest values and ink, or closes when there are none.
    func refreshPicker() {
        guard picker.isOpen else { return }
        guard let look = pickerLook else { return picker.close() }
        picker.update(context: look.context, ink: look.ink, solid: pickerIsSolid)
    }

    /// The name pill's click, and the click of the pill in Meet Chief's messages: the picker opens under the
    /// header's name pill, or closes when it is open.
    /// - Returns: False when this chat has no picker to open (the host shows the Chief's settings card instead).
    @discardableResult
    func togglePicker() -> Bool {
        guard let look = pickerLook else { return false }
        picker.toggle(from: look.anchor, style: .current, context: look.context, ink: look.ink, solid: pickerIsSolid)
        return true
    }

    /// Opens the picker in layout `style` (the DEV bar, Control-Option-1 to 4), in the old one's place.
    func openPicker(in style: HomeChiefPickerStyle) {
        guard let look = pickerLook else { return }
        picker.open(from: look.anchor, style: style, context: look.context, ink: look.ink, solid: pickerIsSolid)
    }
}
