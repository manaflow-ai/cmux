import AppKit
import CmuxRemoteLayerWire

/// The pane's part of the helper window: it holds the app's view and has the pane's size. It tells the helper when
/// anything inside laid out, so the text state and the accessibility tree follow the view without polling. With a
/// ``host`` it is also an element of cmux's accessibility tree, below the pane, and everything in it with it.
final class RemoteLayerContentView: NSView {
    var onChange: (() -> Void)?
    /// An assistive app focused an element in it.
    var onClientFocus: (() -> Void)?
    /// cmux's pane, the parent of this element. Nil: the helper's elements are its own window's.
    var host: RemoteLayerRemoteElement?
    /// The window server's number of cmux's window, while the helper's elements stand in it.
    var hostWindowNumber: Int?
    private var searching = false
    /// How many focus requests of assistive apps asked for cmux's keyboard (``RemoteLayerAccessibilityRequests``).
    var clientFocuses = 0

    override func layout() {
        super.layout()
        onChange?()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        onChange?()
    }

    override func isAccessibilityElement() -> Bool { host != nil || super.isAccessibilityElement() }
    override func accessibilityRole() -> NSAccessibility.Role? {
        showToReader()
        return host == nil ? super.accessibilityRole() : .group
    }

    override func accessibilityChildren() -> [Any]? {
        showToReader()
        return super.accessibilityChildren()
    }

    override func accessibilityParent() -> Any? { host?.object ?? super.accessibilityParent() }

    /// The window an assistive app is told an element in here is in, by number. AppKit asks the element for this private
    /// method, then each parent, until one has it: `NSWindow` does. With the helper's window's own number, a
    /// computer-use tool that works in cmux's window took the elements for another window's, and pressed a tab of cmux in
    /// place of a checkbox (Peekaboo 4.11.0, 2026-12-22). Answered here and not by the window, which keeps its own: a tool
    /// aimed at the helper itself looks its window up by number.
    @objc(accessibilityWindowNumber) func numberForAssistiveApps() -> Int {
        (host == nil ? nil : hostWindowNumber) ?? window?.windowNumber ?? 0
    }

    /// The element at a point on screen. The search begins in cmux's window and comes here, where the helper's window
    /// goes on with it as it does for its own.
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        inWindow { $0.accessibilityHitTest(point) } ?? super.accessibilityHitTest(point)
    }

    /// The element with the helper's focus, for cmux's "what has the keyboard" while the pane does.
    override var accessibilityFocusedUIElement: Any? {
        inWindow { $0.accessibilityFocusedUIElement } ?? super.accessibilityFocusedUIElement
    }

    /// What the helper's window answers, or this element when it has nothing. Nil without a ``host``, and while the
    /// window asks this view in turn (where no other view is the answer).
    private nonisolated func inWindow(_ ask: (NSWindow) -> Any?) -> Any? {
        // main-proof: checked first
        guard Thread.isMainThread, let window = MainActor.assumeIsolated({ beginSearch() }) else { return nil }
        // main-proof: checked above
        defer { MainActor.assumeIsolated { searching = false } }
        return ask(window) ?? self
    }

    /// An assistive app reads the elements while cmux's window is covered, minimized or on another desktop, as it can
    /// any app's. The view is hidden then, so nothing draws, and AppKit leaves a hidden view's elements out: it shows
    /// again for the reader, until the pane is next seen and hidden.
    private func showToReader() {
        if host != nil { showToClient() }
    }

    /// Shows a hidden view to an assistive app that reads it or acts on it, through cmux's copy of the tree too: an
    /// action looks its element up in AppKit's tree, and one on a hidden view's element was dropped.
    func showToClient() {
        if isHidden { isHidden = false }
    }

    private func beginSearch() -> NSWindow? {
        guard host != nil, let window, !searching else { return nil }
        showToReader()
        searching = true
        return window
    }
}

extension RemoteLayerSurface {
    /// Puts the view's elements in cmux's tree, below the pane `host` names, and gives cmux the element for it. A macOS
    /// without the means answers nothing, and cmux shows its copy of the tree (``contentChanged()`` sends it either way:
    /// `cmux helper tree` reads it).
    func standInHost(_ host: RemoteLayerMessage.AccessibilityHost) {
        guard let pid = hostPID?(), RemoteLayerAccessibilityRequests.listening, RemoteLayerRemoteElement.serveRemotely(),
              let pane = RemoteLayerRemoteElement(token: host.parent, of: pid),
              let cmuxWindow = RemoteLayerRemoteElement(token: host.window, of: pid),
              let token = RemoteLayerRemoteElement.token(for: stage) else { return }
        pane.setWindow(cmuxWindow)
        stage.host = pane
        RemoteLayerRemoteElement.present(stage, by: pid)
        stage.hostWindowNumber = host.windowNumber.flatMap { $0 > 0 ? $0 : nil }
        send(.accessibilityElement(.init(token: token)))
    }

    /// An assistive app focused an element here: the keys it types next go to cmux, so the pane needs cmux's keyboard
    /// too. The app is answered only once the pane has it, or its first keys would go to the terminal beside the pane;
    /// 0.3 s at most (cmux refuses for a build in Preview or a pane not on screen).
    func takeHostKeyboard() {
        guard stage.host != nil, !window.hostFocused, !takingKeyboard else { return }
        takingKeyboard = true
        defer {
            takingKeyboard = false
            contentChanged()  // a tree that came due in the wait was left for now
        }
        send(.accessibilityFocus)
        let deadline = Date(timeIntervalSinceNow: 0.3)
        while !window.hostFocused, Date.now < deadline, RunLoop.main.run(mode: .default, before: deadline) {}
    }
}
