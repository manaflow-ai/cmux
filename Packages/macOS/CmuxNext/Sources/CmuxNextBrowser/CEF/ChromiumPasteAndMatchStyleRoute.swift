public import AppKit
import CmuxNextBrowserCore

/// Paste and Match Style (Cmd-Shift-V, `pasteAsPlainText:`) for a Chromium page.
///
/// AppKit's text views answer `pasteAsPlainText:`; Chromium's page view
/// (`RenderWidgetHostViewCocoa`) answers only `pasteAndMatchStyle:`, the
/// selector Chrome's own Edit menu sends for Cmd-Shift-V. Without this route the
/// menu item finds no target while a Chromium page has the keyboard, so it is
/// disabled and the chord does nothing (#27619). The app resolves every
/// nil-targeted paste action through its key router's paste target.
@MainActor
public struct ChromiumPasteAndMatchStyleRoute {
    static let action = #selector(NSTextView.pasteAsPlainText(_:))
    /// Chrome's selector (`-[RenderWidgetHostViewCocoa pasteAndMatchStyle:]`).
    static let chromiumAction = Selector(("pasteAndMatchStyle:"))

    public init() {}

    /// A forwarder to the key window's first responder when it answers only
    /// Chrome's selector, or nil to keep AppKit's target `found`.
    public func target(for action: Selector, found: AnyObject?, in window: NSWindow?) -> AnyObject? {
        guard action == Self.action, found == nil, let responder = window?.firstResponder else { return nil }
        if let page = Self.cmuxPage(holding: responder) { return CmuxPagePasteAndMatchStyle(page: page) }
        guard responder.responds(to: Self.chromiumAction) else { return nil }
        return ChromiumPasteAndMatchStyleForwarder(responder: responder)
    }

    /// ⇧⌘V or ⌥⇧⌘V that Chromium is about to give a cmux page and no app shortcut took: the page takes it here,
    /// before Chromium (`CEFRuntime.routeKey`). Given to Chromium, the key reached the page but never the Edit item with the
    /// keyboard on the agent chat's transcript (measured on macOS 27), so it pasted nothing there.
    public func takesKey(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard Self.isKey(event), let responder = window?.firstResponder, let page = Self.cmuxPage(holding: responder) else { return false }
        page.chromiumPasteAndMatchStyle()
        return true
    }

    /// ⇧⌘V and ⌥⇧⌘V: the V letter, else the V key's position where the layout types no Latin letter there (a
    /// non-Latin layout). On Dvorak that position types K: ⇧⌘K is not a paste.
    static func isKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .shift, .control]) == [.command, .shift] else { return false }
        let letter = event.charactersIgnoringModifiers?.lowercased() ?? ""
        return letter == "v" || (event.keyCode == 9 && !(letter.count == 1 && letter.allSatisfy { ("a"..."z").contains($0) }))
    }

    /// The cmux page (the agent chat, Home, New Tab) whose Chromium view holds `responder`: it takes the paste with the
    /// keyboard anywhere in it, as it takes Cmd-V (paste-anywhere), where Chromium's own command is off.
    static func cmuxPage(holding responder: NSResponder) -> (any ChromiumPasteAndMatchStyleHost)? {
        guard let held = responder as? NSView else { return nil }
        var view: NSView? = held
        while let current = view {
            if let page = current as? any ChromiumPasteAndMatchStyleHost { return page.showsChromium && held.isDescendant(of: page.focusView) ? page : nil }
            view = current.superview
        }
        return nil
    }
}

/// Paste and Match Style in a cmux page's Chromium view: Chromium's command with its key (``PageWebView/chromiumPasteAndMatchStyle()``).
@MainActor
final class CmuxPagePasteAndMatchStyle: NSObject, NSMenuItemValidation {
    private weak var page: (any ChromiumPasteAndMatchStyleHost)?

    init(page: any ChromiumPasteAndMatchStyleHost) {
        self.page = page
    }

    @objc func pasteAsPlainText(_ sender: Any?) {
        page?.chromiumPasteAndMatchStyle()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        page?.window != nil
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
