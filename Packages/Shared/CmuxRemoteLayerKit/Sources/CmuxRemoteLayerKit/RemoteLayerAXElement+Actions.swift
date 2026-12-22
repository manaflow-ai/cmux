import AppKit
import CmuxRemoteLayerWire
import ObjectiveC

/// What an accessibility element takes, and doing it. Every AppKit view and SwiftUI node implements every action method,
/// so `responds(to:)` says nothing: a plain label answered press, increment and decrement. An element takes an action
/// when AppKit names it for the element, or when the app's own code implements its method.
extension RemoteLayerAXElement {
    typealias Verb = RemoteLayerMessage.AccessibilityVerb

    private static let methods: [(verb: Verb, method: Selector, name: String)] = [
        (.press, #selector(NSAccessibilityProtocol.accessibilityPerformPress), "AXPress"),
        (.increment, #selector(NSAccessibilityProtocol.accessibilityPerformIncrement), "AXIncrement"),
        (.decrement, #selector(NSAccessibilityProtocol.accessibilityPerformDecrement), "AXDecrement"),
        (.showMenu, #selector(NSAccessibilityProtocol.accessibilityPerformShowMenu), "AXShowMenu"),
    ]
    private static let scrollToVisible = "AXScrollToVisible"

    /// The view it stands for: itself, or the control of a control's cell (AppKit's element for a button, a text field
    /// or a slider is its cell).
    var view: NSView? {
        if let view = object as? NSView { return view }
        guard let cell = object as? NSCell, let control = cell.controlView as? NSControl, control.cell === cell else { return nil }
        return control
    }

    var verbs: [Verb] {
        // AppKit's own list for the element, which it gives an assistive app; asked by name, its Swift name is deprecated.
        let names = read(#selector(RemoteLayerAttributeMethods.actionNames)) as? [String] ?? []
        var verbs = Self.methods.filter { names.contains($0.name) || implements($0.method) }.map(\.verb)
        if names.contains(Self.scrollToVisible) { verbs.append(.scrollToVisible) }
        if view?.acceptsFirstResponder == true { verbs.append(.focus) }
        if takesText { verbs.append(.setValue) }
        return verbs
    }

    /// Whether the app's (or SwiftUI's) code, not AppKit's, implements `method`, and allows it on this element now. Not
    /// cached: 0.4 µs a call (2026-12-22).
    private func implements(_ method: Selector) -> Bool {
        let kind: AnyClass = type(of: object)
        guard let code = class_getMethodImplementation(kind, method), object.responds(to: method) else { return false }
        var definer: AnyClass = kind
        while let parent = class_getSuperclass(definer), class_getMethodImplementation(parent, method) == code { definer = parent }
        return Bundle(for: definer) != Bundle(for: NSView.self) && (object as AnyObject).isAccessibilitySelectorAllowed?(method) != false
    }

    /// Whether its whole text can be set: an editable text field or view, or an element of the app's own that says so.
    private var takesText: Bool {
        if let field = view as? NSTextField { return field.isEnabled && field.isEditable }
        if let text = view as? NSTextView { return text.isEditable && !text.isFieldEditor }
        let setter = #selector(NSAccessibilityProtocol.setAccessibilityValue(_:))
        return (role == "AXTextField" || role == "AXTextArea") && implements(setter)
    }

    /// Does `verb`, one of ``verbs``; `value` is the text of a `setValue`.
    func perform(_ verb: Verb, value: String?, in window: NSWindow) {
        switch verb {
        case .press where object is NSButton: (object as? NSButton)?.performClick(nil)
        case .focus: window.makeFirstResponder(view)
        case .setValue: setText(value ?? "")
        case .scrollToVisible: performNamed(Self.scrollToVisible)
        case .press, .increment, .decrement, .showMenu:
            guard let action = Self.methods.first(where: { $0.verb == verb }) else { return }
            if implements(action.method) { _ = object.perform(action.method) } else { performNamed(action.name) }
        }
    }

    private func performNamed(_ name: String) {
        let method = #selector(RemoteLayerAttributeMethods.performAction(_:))
        guard object.responds(to: method) else { return }
        _ = object.perform(method, with: name)
    }

    /// Replaces the element's text and tells the app, as typing over all of it would: a value set on AppKit's element
    /// changes what the field shows but tells neither its delegate nor SwiftUI's binding. No focus moves, the helper's
    /// or cmux's, as none does in an app of its own.
    private func setText(_ text: String) {
        if !replaceText(with: text) { _ = object.perform(#selector(NSAccessibilityProtocol.setAccessibilityValue(_:)), with: text) }
    }

    /// Replaces all of an AppKit text field's or view's text with `text` (SwiftUI's text fields are AppKit's) and tells
    /// the app. False, and nothing done, for any other element.
    func replaceText(with text: String) -> Bool {
        guard takesText else { return false }
        let editor: NSTextView
        if let field = view as? NSTextField {
            guard let typing = field.currentEditor() as? NSTextView else {
                field.stringValue = text
                // What a field posts for each change typed in it; its delegate and SwiftUI hear it from there. An app may
                // take the editor from it, and the window's own may be in use in another field.
                let editor = NSTextView(frame: field.bounds)
                editor.isFieldEditor = true
                editor.string = field.stringValue
                NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field, userInfo: ["NSFieldEditor": editor])
                return true
            }
            editor = typing
        } else if let view = view as? NSTextView {
            editor = view
        } else {
            return false
        }
        if editor.hasMarkedText() { editor.unmarkText() }
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        return true
    }
}
