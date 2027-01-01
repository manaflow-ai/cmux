import AppKit
import CmuxNextDesign

/// The window of a Chromium tab's DevTools when it is not docked. It holds
/// the same `CEFHostView` the docked DevTools uses, so moving between a
/// dock side and this window only reparents that view: the Chromium
/// DevTools child window follows it (fork parent-view tracking) and keeps
/// its frontend state (console, selection, open panel). Before, a move into
/// or out of a window closed DevTools and opened a new one in Chromium's own
/// top-level window.
///
/// A panel, not a cmux window: it never joins cmux's window list, layout or
/// session, and it closes with its page.
final class CEFDevToolsWindow: NSPanel, WindowKeyClosing {
    /// The title bar's close button: the tab closes DevTools.
    var onClose: (() -> Void)?
    private(set) var reparentCount = 0

    /// `owner` is the cmux window the page shows in: DevTools takes its
    /// theme scope (room) for the title bar's light or dark appearance.
    init(frame: CGRect, owner: NSWindow? = nil) {
        super.init(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        level = .normal
        collectionBehavior = [.fullScreenAuxiliary]
        animationBehavior = .none
        minSize = NSSize(width: 360, height: 240)
        let content = NSView(frame: CGRect(origin: .zero, size: frame.size))
        content.wantsLayer = true
        setAccessibilityIdentifier("browser.devtools.window")
        install(kind: .devTools, content: content, scope: owner?.themeScope ?? .app, activeLook: owner?.backdropActiveLook)
        // The initializer places the rect relative to the main screen; set
        // the global frame so the window opens over the cmux window's screen.
        setFrame(frame, display: false)
    }

    /// Puts `host` in the window, filling it.
    func adopt(_ host: NSView) {
        guard let content = installedContent else { return }
        if host.superview !== content {
            host.removeFromSuperview()
            content.addSubview(host)
            reparentCount += 1
        }
        if host.frame != content.bounds { host.frame = content.bounds }
        if host.autoresizingMask != [.width, .height] { host.autoresizingMask = [.width, .height] }
    }

    override func performClose(_ sender: Any?) {
        onClose?()
    }

    /// Orders this window out without fade and hides any attached page/bubble child windows (never sheets or AppKit chrome).
    func orderOutWithChildren() {
        if animationBehavior != .none { animationBehavior = .none }
        for child in childWindows ?? [] where child.sheetParent == nil && (WindowOverlayHost.isPageWindow(child) || child.isChromiumBubbleWindow) {
            if child.animationBehavior != .none { child.animationBehavior = .none }
            child.orderOut(nil)
        }
        orderOut(nil)
    }

    override func close() {
        orderOutWithChildren()
        super.close()
    }

    /// The close key hides the inspector through its owner, as the close button does (``performClose(_:)``).
    func closeFromKey() {
        onClose?()
    }

    /// Where the window opens: over the cmux window, inset (AppKit screen
    /// coordinates), or a default size on the main screen.
    static func frame(near window: NSWindow?) -> CGRect {
        if let window {
            let frame = window.frame.insetBy(dx: 40, dy: 40)
            if frame.width >= 400, frame.height >= 300 { return frame }
        }
        let screen = window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        return CGRect(x: screen.midX - 450, y: screen.midY - 300, width: 900, height: 600)
    }
}
