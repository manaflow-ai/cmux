import AppKit

extension CmuxToastButton {
    /// Names `toast`'s close button: its stable id for agents and UI tests, and, for a prompt whose close
    /// means something (``CmuxToast/closeTitle``: Not now), that meaning as its tooltip and VoiceOver label.
    func nameAsClose(of toast: CmuxToast) {
        setAccessibilityIdentifier("cmux.toast.\(toast.id).close")
        guard let title = toast.closeTitle else { return }
        setAccessibilityLabel(title)
        themedToolTip = title
    }
}
