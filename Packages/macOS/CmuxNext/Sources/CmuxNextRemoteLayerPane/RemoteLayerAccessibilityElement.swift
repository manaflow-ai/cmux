import AppKit
import CmuxNextDesign
import CmuxRemoteLayerWire

/// One of the helper's accessible elements, in cmux's tree. Nonisolated like its AppKit superclass; the mirror sets its
/// properties on the main thread, where AppKit also asks for them.
nonisolated final class RemoteLayerAccessibilityElement: NSAccessibilityElement {
    var node = RemoteLayerMessage.AccessibilityNode(id: 0, parent: -1, role: "AXUnknown", x: 0, y: 0, width: 0, height: 0)
    /// Nil once the control is gone (``end()``).
    weak var pane: RemoteLayerPaneView?
    /// Its children, in the helper's order (the tree has no cycles: a child never holds its parent).
    var childElements: [RemoteLayerAccessibilityElement] = []

    /// The control left the helper's tree. An assistive app that still holds the element gets AppKit's invalid element
    /// error, and an action already on its way does nothing.
    func end() {
        pane = nil
        childElements = []
        setAccessibilityParent(nil)
        NSAccessibility.post(element: self, notification: .uiElementDestroyed)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { NSAccessibility.Role(rawValue: node.role) }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { node.subrole.isEmpty ? nil : NSAccessibility.Subrole(rawValue: node.subrole) }
    override func accessibilityIdentifier() -> String? { node.identifier }
    override func accessibilityLabel() -> String? { node.label.isEmpty ? nil : node.label }
    override func accessibilityValue() -> Any? { node.value.isEmpty ? nil : node.value }
    override func accessibilityHelp() -> String? { node.help.isEmpty ? nil : node.help }
    override func isAccessibilityEnabled() -> Bool { node.enabled }
    override func isAccessibilityFocused() -> Bool {
        let node = node, pane = pane
        // main-proof: AppKit serves accessibility requests to an element on the main thread
        return MainActor.assumeIsolated { node.focused && pane.map { $0.window?.firstResponder === $0 } == true }
    }
    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityChildren() -> [Any]? { childElements }

    /// The node's frame (points from the pane's top left) on screen.
    override func accessibilityFrame() -> NSRect {
        let node = node, pane = pane
        // main-proof: AppKit serves accessibility requests to an element on the main thread
        return MainActor.assumeIsolated {
            guard let pane, let window = pane.window else { return .zero }
            let local = NSRect(x: node.x, y: pane.bounds.height - node.y - node.height, width: node.width, height: node.height)
            return window.convertToScreen(pane.convert(local, to: nil))
        }
    }

    // MARK: Actions

    /// Whether an assistive app may ask `verb` of it now: the control takes it, and the helper takes the person's
    /// input (a build in Preview takes none).
    private func takes(_ verb: RemoteLayerMessage.AccessibilityVerb) -> Bool {
        let node = node, pane = pane
        // main-proof: AppKit serves accessibility requests to an element on the main thread
        return MainActor.assumeIsolated { pane.map { $0.session?.preview == nil } == true && node.takes(verb) }
    }

    @discardableResult
    private func perform(_ verb: RemoteLayerMessage.AccessibilityVerb, value: String? = nil) -> Bool {
        guard takes(verb) else { return false }
        let id = node.id, pane = pane
        // main-proof: AppKit serves accessibility requests to an element on the main thread
        return MainActor.assumeIsolated {
            // Focus is the keyboard's: it comes to this pane first. Left in a terminal beside it, what the assistive app
            // typed into the field went to that terminal.
            if verb == .focus, let pane, pane.session?.helloSent == true {
                guard FocusRoute(.person, "an assistive app focused a control in an any-content pane").moveKeyboard(in: pane.window, to: pane) else { return false }
            }
            return pane?.session?.send { .accessibilityAction(.init(seq: $0, id: id, verb: verb, value: value)) } ?? false
        }
    }

    /// The actions an assistive app sees. Without this list AppKit names every action the class has a method for.
    override func accessibilityActionNames() -> [NSAccessibility.Action] {
        let names: [(RemoteLayerMessage.AccessibilityVerb, NSAccessibility.Action)] =
            [(.press, .press), (.increment, .increment), (.decrement, .decrement), (.showMenu, .showMenu), (.scrollToVisible, Self.scrollToVisible)]
        return names.filter { takes($0.0) }.map(\.1)
    }

    private static let scrollToVisible = NSAccessibility.Action(rawValue: "AXScrollToVisible")

    override func accessibilityPerformPress() -> Bool { perform(.press) }
    override func accessibilityPerformIncrement() -> Bool { perform(.increment) }
    override func accessibilityPerformDecrement() -> Bool { perform(.decrement) }
    override func accessibilityPerformShowMenu() -> Bool { perform(.showMenu) }

    /// An action the control does not take has no method here. AppKit tells a client that an action worked whatever its
    /// method answers, so a tool that pressed a text field typed next, into the terminal that still had the keyboard.
    /// Without the method AppKit asks ``accessibilityPerformAction(_:)``, which can answer with an error.
    override func responds(to selector: Selector?) -> Bool {
        guard let selector, let verb = Self.verbs[selector], Thread.isMainThread else { return super.responds(to: selector) }
        return takes(verb)
    }

    private static let verbs: [Selector: RemoteLayerMessage.AccessibilityVerb] = [
        #selector(NSAccessibilityProtocol.accessibilityPerformPress): .press,
        #selector(NSAccessibilityProtocol.accessibilityPerformIncrement): .increment,
        #selector(NSAccessibilityProtocol.accessibilityPerformDecrement): .decrement,
        #selector(NSAccessibilityProtocol.accessibilityPerformShowMenu): .showMenu,
    ]

    /// AppKit's older call, for scrolling to the control (which has no method of its own) and for what the control does
    /// not take. The client gets the error a text field in a window of its own gives for a press. AppKit has only an
    /// exception for that; it catches it. Raised out here, never inside a main actor block.
    override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
        if action == Self.scrollToVisible, perform(.scrollToVisible) { return }
        NSException(name: NSExceptionName("NSAccessibilityException"), reason: "The control does not take \(action.rawValue)",
                    userInfo: [NSAccessibility.ErrorCodeExceptionInfo: Int(AXError.actionUnsupported.rawValue)]).raise()
    }

    /// What an assistive app may set; AppKit says yes for any attribute the class has a setter for.
    override func accessibilityIsAttributeSettable(_ attribute: NSAccessibility.Attribute) -> Bool {
        switch attribute {
        case .value: takes(.setValue)
        case .focused: takes(.focus)
        default: false
        }
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        if focused { perform(.focus) }
    }

    /// The longest text an assistive app may set, in UTF-8 bytes: well within one message (PROTOCOL.md, "Limits").
    static let maxValue = 1 << 20

    override func setAccessibilityValue(_ value: Any?) {
        guard let text = (value as? String) ?? (value as? NSAttributedString)?.string, text.utf8.count <= Self.maxValue else { return }
        perform(.setValue, value: text)
    }
}
