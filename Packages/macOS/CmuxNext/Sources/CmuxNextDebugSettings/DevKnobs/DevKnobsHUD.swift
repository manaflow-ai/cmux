#if DEBUG
import AppKit
import CmuxNextPages

/// Dev Knobs as a HUD in a DEV build (palette "Dev Knobs: Show HUD", the page's `cmux.debug.knobs.hud`):
/// a small floating panel above every window that hosts the Debug Settings page in its `hud` view (a
/// second ``DebugSettingsPageProvider`` with `view: "hud"`), so the knobs stay in reach while the app is
/// driven under load. It never activates the app; a click in a field makes it key for typing. Closing it
/// closes its page, which ends the page's subscriptions.
@MainActor
final class DevKnobsHUD: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var page: PageWebView?
    private let makePage: @MainActor () -> PageWebView?
    /// After the panel opens or closes.
    var onChange: @MainActor () -> Void = {}

    /// - Parameter makePage: The Debug Settings page in its `hud` view; nil when the page cannot be made.
    init(makePage: @escaping @MainActor () -> PageWebView?) {
        self.makePage = makePage
    }

    var isShown: Bool { panel?.isVisible == true }

    /// Opens the panel (or brings it to the front). False when the page could not be made.
    @discardableResult
    func show() -> Bool {
        if let panel {
            panel.orderFrontRegardless()
            return true
        }
        guard let page = makePage() else { return false }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 620),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = DevKnobsStrings.hudTitle
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 300, height: 320)
        panel.contentView = page
        panel.delegate = self
        if let screen = (NSApp.keyWindow ?? NSApp.mainWindow)?.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - panel.frame.width - 16, y: visible.maxY - 16))
        }
        self.panel = panel
        self.page = page
        panel.orderFrontRegardless()
        onChange()
        return true
    }

    func close() {
        panel?.close()
    }

    func windowWillClose(_ notification: Notification) {
        page?.close()
        page = nil
        panel?.delegate = nil
        panel = nil
        onChange()
    }
}
#endif
