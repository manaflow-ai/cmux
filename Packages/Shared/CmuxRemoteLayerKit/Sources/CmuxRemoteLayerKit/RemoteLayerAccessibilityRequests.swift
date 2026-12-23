@preconcurrency import AppKit // its elements predate Sendable; these are used on the main thread, where they come
@preconcurrency import ObjectiveC

/// AppKit's private accessor for one accessibility attribute, which carries out an assistive app's request to set it.
/// Nothing conforms: the methods are looked up first (``RemoteLayerAccessibilityRequests``).
@objc protocol RemoteLayerAttributeAccessorMethods {
    @objc(setAttributeValueForObject:withValue:) func setAttributeValue(for object: Any?, withValue value: Any?) -> Bool
    @objc(attribute) func attribute() -> NSString?
}

/// Hears an assistive app set an attribute of one of the helper's elements. The app asks the helper's process
/// directly, so cmux does not see it, and two of those requests are not the helper's alone: a focused field also needs
/// cmux's keyboard, and a set text has to reach the app as typing does. AppKit sends every such request through one
/// method, which this listens on; the elements themselves are the app's and SwiftUI's, of any class.
@MainActor
enum RemoteLayerAccessibilityRequests {
    /// Starts listening, once per process. False when this macOS has no such method: the helper then keeps its elements
    /// to itself and cmux shows its copy of them, whose requests come over the socket.
    static let listening: Bool = {
        let selector = #selector(RemoteLayerAttributeAccessorMethods.setAttributeValue(for:withValue:))
        let named = #selector(RemoteLayerAttributeAccessorMethods.attribute)
        guard let kind = NSClassFromString("NSAccessibilityAttributeAccessorInfo"),
              let method = class_getInstanceMethod(kind, selector), let types = method_getTypeEncoding(method),
              String(cString: types).hasPrefix("B"), method_getNumberOfArguments(method) == 4,
              class_getInstanceMethod(kind, named) != nil else { return false }
        typealias Setter = @convention(c) (NSObject, Selector, AnyObject?, AnyObject?) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        // AppKit makes these requests on the main thread; one made anywhere else goes on as if nobody listened.
        let listener: @convention(block) (NSObject, AnyObject?, AnyObject?) -> Bool = { accessor, object, value in
            let attribute = accessor.perform(named)?.takeUnretainedValue() as? String
            // One made through the helper's own window is for the real elements.
            let object = RemoteLayerOwnWindowElement.real(object) as AnyObject?, value = RemoteLayerOwnWindowElement.real(value) as AnyObject?
            // Any object: SwiftUI's elements take these requests without declaring `NSAccessibilityProtocol`.
            guard Thread.isMainThread, let element = object as? NSObject else { return original(accessor, selector, object, value) }
            if attribute == "AXValue", let text = (value as? String) ?? (value as? NSAttributedString)?.string,
               // main-proof: checked above
               MainActor.assumeIsolated({ setText(text, of: element) }) { return true }
            guard attribute == "AXFocused", (value as? NSNumber)?.boolValue == true else { return original(accessor, selector, object, value) }
            // main-proof: checked above
            let before = MainActor.assumeIsolated { content(of: element)?.clientFocuses }
            let done = original(accessor, selector, object, value)
            // main-proof: checked above
            MainActor.assumeIsolated { focused(element, since: before) }
            return done
        }
        method_setImplementation(method, imp_implementationWithBlock(listener))
        return true
    }()

    /// The pane's view `element` is in: its own, or that of the nearest element above it that is one.
    static func content(of element: NSObject) -> RemoteLayerContentView? {
        var next: NSObject? = element
        // A bound, not a depth any view reaches: an app's own elements could name each other as parents.
        for _ in 0..<256 {
            guard let object = next else { return nil }
            if let view = object as? NSView ?? (object as? NSCell)?.controlView {
                return (view.window as? RemoteLayerWindow)?.stage
            }
            next = RemoteLayerAXElement(object)?.parent
        }
        return nil
    }

    private static func setText(_ text: String, of element: NSObject) -> Bool {
        guard let content = content(of: element), content.host != nil, let field = RemoteLayerAXElement(element) else { return false }
        return field.replaceText(with: text)
    }

    /// A request to focus `element` was carried out. AppKit passes a text field's on, from its cell to the field, as a
    /// second request inside the first: when that one asked for cmux's keyboard (`clientFocuses` is no longer `before`),
    /// this one does not wait for it again.
    private static func focused(_ element: NSObject, since before: Int?) {
        guard let content = content(of: element), content.host != nil, before == nil || content.clientFocuses == before else { return }
        content.clientFocuses += 1
        content.onClientFocus?()
    }
}
