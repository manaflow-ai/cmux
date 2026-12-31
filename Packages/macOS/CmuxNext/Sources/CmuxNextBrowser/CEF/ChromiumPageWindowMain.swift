import AppKit
import ObjectiveC

/// Keeps Chromium's page windows (`CefNSWindow`: a page, docked or undocked
/// DevTools) from becoming the main window. Each one sits inside a cmux
/// window as a child window and takes key so the page gets the keyboard
/// (IME too). AppKit makes a key window main as well when it can be main,
/// and the cmux window then draws inactive while the user works in its own
/// page: grey traffic lights, grey Liquid Glass, dimmed tabs and sidebar
/// selection. The cmux window has to stay main, as it does for its panels
/// (palette, notifications, group editor). Chromium's own dialogs and
/// bubbles say no to main the same way, so key without main is a path
/// Chromium already runs. The page window still becomes key; nothing else
/// changes. `NSApp.mainWindow` also stays the cmux window, which the
/// sheet and dialog fallbacks expect.
nonisolated enum ChromiumPageWindowMain {
    /// Overrides `canBecomeMainWindow` on `pageClass` (and its subclasses)
    /// to answer no. Safe to call again.
    @discardableResult
    static func keepOutOfMain(_ pageClass: AnyClass) -> Bool {
        let selector = #selector(getter: NSWindow.canBecomeMain)
        guard let inherited = class_getInstanceMethod(NSWindow.self, selector) else { return false }
        let never: @convention(block) (NSWindow) -> Bool = { _ in false }
        class_replaceMethod(pageClass, selector, imp_implementationWithBlock(never), method_getTypeEncoding(inherited))
        return true
    }

    /// Installs every page window rule on `pageClass`. Safe to call again. `offScreen` keeps the Space answer of its
    /// windows that are not on screen (``ChromiumPageWindowVisibility/followParentWindow(_:offScreen:)``).
    @discardableResult
    static func installPageRules(on pageClass: AnyClass, offScreen: ChromiumOffScreenPageSpace? = nil) -> Bool {
        let main = keepOutOfMain(pageClass)
        let occlusion = ChromiumPageWindowOcclusion.keepOutOfOcclusionChecks(pageClass)
        let visibility = ChromiumPageWindowVisibility.followParentWindow(pageClass, offScreen: offScreen)
        return main && occlusion && visibility
    }

    /// Installs the page window rules on `CefNSWindow` once CEF's classes exist. `offScreen` is the runtime's kept
    /// Space answer for the page windows that are not on screen.
    @discardableResult
    static func install(offScreen: ChromiumOffScreenPageSpace? = nil) -> Bool {
        guard let pageClass = NSClassFromString("CefNSWindow") else { return false }
        return installPageRules(on: pageClass, offScreen: offScreen)
    }
}
