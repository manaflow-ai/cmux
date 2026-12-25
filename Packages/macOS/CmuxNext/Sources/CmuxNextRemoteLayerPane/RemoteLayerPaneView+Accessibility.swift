public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxRemoteLayerWire

/// The pane for assistive apps: a group holding the helper's controls. They are the helper's own elements
/// (``RemoteLayerRemoteElement``): an assistive app goes from the pane into the helper's process, as if the app were
/// not in cmux. Where that cannot be, they are cmux's copies (``RemoteLayerAccessibilityMirror``): a build in Preview,
/// which an assistive app may read and not act on; a helper that is not answering, which would keep the app waiting;
/// an older helper, or a macOS without the means.
extension RemoteLayerPaneView {
    /// The helper's own element for its view, while assistive apps get that one: in the selected tab, whether or not
    /// cmux's window can be seen. An app that is covered, minimized or on another desktop has its elements too.
    var ownElement: NSObject? {
        guard let session, session.phase == .running, session.preview == nil, window != nil,
              !isHiddenOrHasHiddenAncestor, !isParkedOrHasParkedAncestor else { return nil }
        return helperElement?.object
    }

    /// The names of the pane and its window for the helper (``RemoteLayerMessage/AccessibilityHost``).
    func accessibilityHost() -> RemoteLayerMessage.AccessibilityHost? {
        guard let window, let pane = RemoteLayerRemoteElement.token(for: self),
              let token = RemoteLayerRemoteElement.token(for: window) else { return nil }
        return .init(parent: pane, window: token, windowNumber: window.windowNumber)
    }

    /// The helper gave an element for its view, or is gone (nil). `pid` is the process at the other end of its socket.
    func takeHelperElement(_ element: RemoteLayerMessage.AccessibilityElement?, of pid: pid_t?) {
        helperElement = element.flatMap { element in pid.flatMap { RemoteLayerRemoteElement(token: element.token, of: $0) } }
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    /// An assistive app asks the helper itself for an element's place, and cmux does not hear of it. So the helper is
    /// told whenever the pane is somewhere else on screen, while it has an element in cmux's tree: with the window
    /// moved, a click at the place it still answered with pressed another control (2026-12-22).
    ///
    /// The window, a split, the sidebar and a spring can all move the pane with no callback to it. Whichever did, it was
    /// in a pass of the main run loop, so the pane compares its place at the end of each, after the layout and before
    /// the commit. The pass wakes nothing, and sends nothing for a pane that is where it was.
    func followPlace() {
        guard helperElement != nil else { return placePass = nil }
        guard placePass == nil else { return }
        placePass = MainRunLoopObserver(activities: .beforeWaiting, order: 1_999_999) { [weak self] _ in
            guard let self, ownElement != nil else { return }
            reportGeometry()
            placeWhileHidden()
        }
    }

    /// An assistive app focused one of the helper's own elements: what it types next is for that element, so the
    /// pane gets the keyboard, as when the app focuses one of cmux's copies.
    func focusForHelperElement() {
        guard ownElement != nil else { return }
        FocusRoute(.person, "an assistive app focused a control in an any-content pane").moveKeyboard(in: window, to: self)
    }

    public override func accessibilityChildren() -> [Any]? {
        guard let ownElement else { return accessibility.children(of: self) }
        readerComes()
        return [ownElement]
    }

    public override func accessibilityLabel() -> String? {
        session?.tabTitle
    }

    /// The helper's control with its focus, while the pane has the keyboard: what is typed goes there.
    nonisolated public override var accessibilityFocusedUIElement: Any? {
        RemoteLayerPaneElement.onMain {
            window?.firstResponder === self ? shownElement(accessibility.focusedElement) : .copy(self)
        } ?? self
    }

    /// The helper's control under a point on screen, unless cmux's own card or Preview strip covers it there. For the
    /// helper's own elements this is the one of its view: the assistive app asks it the rest.
    nonisolated public override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        RemoteLayerPaneElement.onMain {
            guard let window else { return nil }
            let local = convert(window.convertPoint(fromScreen: point), from: nil)
            guard bounds.contains(local), !status.covers(convert(local, to: status)) else { return nil }
            return shownElement(accessibility.element(at: NSPoint(x: local.x, y: bounds.height - local.y)))
        } ?? super.accessibilityHitTest(point)
    }

    /// The helper's own element, or cmux's `copy`, or with neither the pane.
    private func shownElement(_ copy: RemoteLayerAccessibilityElement?) -> RemoteLayerPaneElement {
        guard ownElement != nil, let name = helperElement?.name else { return .copy(copy ?? self) }
        readerComes()
        return .helper(name)
    }

    /// An assistive app has the helper's own element and asks the helper next. Whichever way it came (the pane's
    /// children, the focus, a point), a helper that hangs is found, or it would keep the app waiting each time.
    private func readerComes() {
        session?.checkAnswering()
        placeWhileHidden()
    }
}
