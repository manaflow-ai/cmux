import AppKit
import ObjectiveC

/// Makes a window AppKit opened for the helper (a popover's, a sheet's, an alert's) read as the key window while it
/// has the pane's keyboard, as ``RemoteLayerWindow`` does for the pane's own: such a window never becomes key for
/// real (the helper is never the active app, and the window server would then send it the person's keys), so its
/// default button drew gray, its text field showed no caret and no focus ring.
///
/// The window gets a subclass of its own class made at run time, which overrides `isKeyWindow` alone and answers
/// `class` with the class it had (the way key-value observing gives an object a subclass). Nothing private is called.
/// A window whose class is already such a run-time subclass of key-value observing's is left as it is.
@MainActor
enum RemoteLayerOverlayKeying {
    /// The overlay window that has the pane's keyboard now.
    static weak var key: NSWindow?
    /// The pane has cmux's keyboard in an active cmux.
    static var hostKey = false

    private static let prefix = "CmuxRemoteLayerKey_"

    /// Whether `window` reads its key state from here now.
    @discardableResult
    static func adopt(_ window: NSWindow) -> Bool {
        guard let original = object_getClass(window) else { return false }
        let name = NSStringFromClass(original)
        if name.hasPrefix(prefix) { return true }
        guard !name.hasPrefix("NSKVONotifying_") else { return false }
        guard let subclass = subclass(of: original, named: prefix + name) else { return false }
        object_setClass(window, subclass)
        return true
    }

    private static func subclass(of original: AnyClass, named name: String) -> AnyClass? {
        if let made = NSClassFromString(name) { return made }
        let isKey = #selector(getter: NSWindow.isKeyWindow)
        guard let method = class_getInstanceMethod(original, isKey), let types = method_getTypeEncoding(method),
              let made = objc_allocateClassPair(original, name, 0) else { return nil }
        let reads: @convention(block) (NSWindow) -> Bool = { window in
            guard Thread.isMainThread else { return false }
            // main-proof: checked on the line above (AppKit reads a window's key state on the main thread)
            return MainActor.assumeIsolated { RemoteLayerOverlayKeying.hostKey && RemoteLayerOverlayKeying.key === window }
        }
        class_addMethod(made, isKey, imp_implementationWithBlock(reads), types)
        // `-class` answers the class the window had, so code that compares classes sees no difference.
        let ownClass = sel_registerName("class")
        if let classMethod = class_getInstanceMethod(original, ownClass), let classTypes = method_getTypeEncoding(classMethod) {
            let answers: @convention(block) (AnyObject) -> AnyClass = { _ in original }
            class_addMethod(made, ownClass, imp_implementationWithBlock(answers), classTypes)
        }
        objc_registerClassPair(made)
        return made
    }
}
