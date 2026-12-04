public import AppKit

/// Paste and Match Style (Cmd-Shift-V, `pasteAsPlainText:`) for a Chromium page.
///
/// AppKit's text views answer `pasteAsPlainText:`; Chromium's page view
/// (`RenderWidgetHostViewCocoa`) answers only `pasteAndMatchStyle:`, the
/// selector Chrome's own Edit menu sends for Cmd-Shift-V. Without this route the
/// menu item finds no target while a Chromium page has the keyboard, so it is
/// disabled and the chord does nothing (#27619). The app resolves every
/// nil-targeted paste action through its key router's paste target.
///
/// The page view that has the keyboard wins over any view above it that
/// answers AppKit's selector: AppKit hands a nil-targeted action to the first
/// responder in the chain that answers it, and the page view answers the same
/// command under Chrome's name. Before, an answer from above the page
/// (`found`) kept the command, so ⇧⌘V and ⌥⇧⌘V pasted nothing in any Chromium
/// page, the agent chat included, while Edit > Paste and Match Style showed enabled.
@MainActor
public struct ChromiumPasteAndMatchStyleRoute {
    static let action = #selector(NSTextView.pasteAsPlainText(_:))
    /// Chrome's selector (`-[RenderWidgetHostViewCocoa pasteAndMatchStyle:]`).
    static let chromiumAction = Selector(("pasteAndMatchStyle:"))

    public init() {}

    /// A forwarder to the key window's first responder when it answers only
    /// Chrome's selector, whatever AppKit found further up the chain (`found`);
    /// nil to keep `found`.
    public func target(for action: Selector, found: AnyObject?, in window: NSWindow?) -> AnyObject? {
        guard action == Self.action, let responder = window?.firstResponder, responder !== found,
              responder.responds(to: Self.chromiumAction), !responder.responds(to: Self.action) else { return nil }
        return ChromiumPasteAndMatchStyleForwarder(responder: responder)
    }

    /// The first responder in `window`'s chain that answers `action`, as AppKit's
    /// nil-targeted lookup walks it (the responder chain only), or nil.
    public static func chainTarget(for action: Selector, in window: NSWindow?) -> NSResponder? {
        var responder = window?.firstResponder
        while let current = responder {
            if current.responds(to: action) { return current }
            responder = current.nextResponder
        }
        return nil
    }
}

/// Sends Chrome's `pasteAndMatchStyle:` to the page view for AppKit's
/// `pasteAsPlainText:`. The menu item takes the page view's own validation of
/// Chrome's selector, so it is disabled where Chrome disables it.
@MainActor
final class ChromiumPasteAndMatchStyleForwarder: NSObject, NSMenuItemValidation {
    private weak var responder: NSResponder?

    init(responder: NSResponder) {
        self.responder = responder
    }

    @objc func pasteAsPlainText(_ sender: Any?) {
        _ = responder?.tryToPerform(ChromiumPasteAndMatchStyleRoute.chromiumAction, with: sender)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let responder, (responder as? NSView)?.window != nil else { return false }
        guard let validator = responder as? any NSUserInterfaceValidations else { return true }
        let probe = NSMenuItem(title: item.title, action: ChromiumPasteAndMatchStyleRoute.chromiumAction, keyEquivalent: "")
        return validator.validateUserInterfaceItem(probe)
    }
}
