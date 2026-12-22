public import AppKit

/// The pane for assistive apps: a group whose children are the helper's controls (``RemoteLayerAccessibilityMirror``).
extension RemoteLayerPaneView {
    public override func accessibilityChildren() -> [Any]? {
        accessibility.children(of: self)
    }

    public override func accessibilityLabel() -> String? {
        session?.tabTitle
    }

    /// The helper's control with its focus, while the pane has the keyboard: what is typed goes there.
    public override var accessibilityFocusedUIElement: Any? {
        window?.firstResponder === self ? accessibility.focusedElement ?? self : self
    }

    /// The helper's control under a point on screen, unless cmux's own card or Preview strip covers it there.
    public override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window else { return nil }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        guard bounds.contains(local), !status.covers(convert(local, to: status)) else { return super.accessibilityHitTest(point) }
        return accessibility.element(at: NSPoint(x: local.x, y: bounds.height - local.y)) ?? self
    }
}
