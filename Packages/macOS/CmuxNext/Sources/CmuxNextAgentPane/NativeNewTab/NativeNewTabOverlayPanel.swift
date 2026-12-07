import AppKit
import CmuxNextDesign

/// Borderless floating panel for the native Swift New Tab overlay.
///
/// Subclasses ``NativePopupPanel`` so ``ChildWindowPolicy`` admits it above Chromium page
/// windows without strict-mode faults, while keeping ``FullScreenFollowingChild`` Space
/// semantics and ``ActiveAppKeyPanel`` focus-steal protection.
final class NativeNewTabOverlayPanel: NativePopupPanel {
    var keyHandler: ((NSEvent) -> Bool)?
    /// Command key equivalents (`Cmd-1/2/3`, `Cmd-W`) captured before the main menu so they
    /// switch overlay kind or dismiss the overlay rather than acting on the background window.
    var capturesKeyEquivalent: ((NSEvent) -> Bool)?
    var onBecomeKey: (() -> Void)?
    var onResignKey: (() -> Void)?

    init(size: CGSize) {
        super.init(identifier: "cmux.newTabOverlay")
        ThemeScope.app.adopt(self)
        setContentSize(size)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = true
        setAccessibilityRole(.window)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, capturesKeyEquivalent?(event) == true, keyHandler?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyHandler?(event) == true { return }
        super.sendEvent(event)
    }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }

    override func cancelOperation(_ sender: Any?) {
        // Esc is handled by keyHandler; swallow responder-chain fallback so AppKit does not beep.
    }
}
