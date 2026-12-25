import AppKit
import ObjectiveC

/// Adopting a plain `NSApplication` that something already observes.
///
/// Key-value observing an object swaps its class for a hidden subclass of its own, and AppKit observes `NSApp` as soon
/// as a text field in a window is edited (an app may also observe it itself, for its appearance say). An app that did
/// so before its helper kept the plain application: its panes drew as an inactive app, with no key window
/// (2026-12-22). Giving such an object another class outright breaks it: its observers can no longer be removed, and
/// the first that tries raises an exception. So the object keeps its hidden class, and that class gets the SDK's
/// application as its parent in place of `NSApplication`; the SDK's adds no storage, so nothing in the object moves.
/// When the last observer leaves, Foundation gives the object its first class back, and
/// ``AppKit/NSApplication/observerLeft()`` makes it the SDK's again.
extension RemoteLayerApplication {
    private typealias SetSuperclass = @convention(c) (AnyClass, AnyClass) -> AnyClass

    /// `class_setSuperclass`, which Swift does not import. libobjc exports it.
    private static let setSuperclass: SetSuperclass? = {
        // RTLD_DEFAULT is the C macro ((void *)-2), which Swift does not import.
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "class_setSuperclass") else { return nil }
        return unsafeBitCast(address, to: SetSuperclass.self)
    }()

    /// False, and nothing changed, when `app` is not a plain `NSApplication` under a hidden class: an app's own
    /// subclass, observed or not, is kept.
    static func adoptObserved(_ app: NSApplication) -> Bool {
        guard let setSuperclass, app.classForCoder == NSApplication.self, let hidden = object_getClass(app),
              hidden != NSApplication.self, class_getSuperclass(hidden) == NSApplication.self else { return false }
        _ = setSuperclass(hidden, RemoteLayerApplication.self)
        return true
    }

    public override func removeObserver(_ observer: NSObject, forKeyPath keyPath: String) {
        super.removeObserver(observer, forKeyPath: keyPath)
        observerLeft()
    }

    public override func removeObserver(_ observer: NSObject, forKeyPath keyPath: String, context: UnsafeMutableRawPointer?) {
        super.removeObserver(observer, forKeyPath: keyPath, context: context)
        observerLeft()
    }
}

extension NSApplication {
    /// Foundation gives the object its plain class back when its last observer leaves; this gives it the SDK's again.
    ///
    /// Here and not in `RemoteLayerApplication`: in a method of a final class the compiler reads the class from the
    /// object itself, so `RemoteLayerApplication.self` there is the object's class of the moment, the plain one.
    fileprivate func observerLeft() {
        guard object_getClass(self) == NSApplication.self else { return }
        object_setClass(self, RemoteLayerApplication.self)
    }
}
