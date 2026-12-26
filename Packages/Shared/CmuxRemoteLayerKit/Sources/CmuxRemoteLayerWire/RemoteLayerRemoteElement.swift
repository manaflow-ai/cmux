public import Foundation

/// The private AppKit methods ``RemoteLayerRemoteElement`` calls, declared once so each selector is spelled in one
/// place and taken with `#selector` (a class method's too). Nothing conforms: every call looks its method up first.
@objc protocol RemoteLayerRemoteElementMethods {
    /// `+[NSAccessibilityRemoteUIElement remoteTokenForLocalUIElement:]`.
    @objc(remoteTokenForLocalUIElement:) func remoteToken(forLocalUIElement element: Any) -> Data?
    /// `+[NSAccessibilityRemoteUIElement setRemoteUIApp:]`.
    @objc(setRemoteUIApp:) func setRemoteUIApp(_ flag: Bool)
    /// `+alloc`, which Swift does not let a class found by name be sent.
    @objc(alloc) func makeInstance() -> Any?
    /// `-[NSAccessibilityRemoteUIElement initWithRemoteToken:]`.
    @objc(initWithRemoteToken:) func initWithRemoteToken(_ token: Data) -> Any?
    @objc(processIdentifier) func processIdentifier() -> pid_t
    @objc(setWindowUIElement:) func setWindowUIElement(_ element: Any?)
    @objc(setTopLevelUIElement:) func setTopLevelUIElement(_ element: Any?)
    /// `-[NSObject accessibilitySetPresenterProcessIdentifier:]`.
    @objc(accessibilitySetPresenterProcessIdentifier:) func setPresenterProcessIdentifier(_ pid: pid_t)
}

/// An accessibility element of another process, standing in this process's tree: an assistive app that reads the tree
/// goes on in the other process from there, so it gets the real element, not a copy. cmux puts the helper's view in its
/// pane with one, and the helper names the pane as its view's parent with another (PROTOCOL.md, "Accessibility").
///
/// `NSAccessibilityRemoteUIElement` is AppKit's private class for exactly this, the one browsers use for content drawn
/// in another process. This process never asks the other one anything through it: an assistive app does, so a helper
/// that hangs keeps only that app waiting, never cmux. Every method is looked up first; a macOS without one reads as
/// no element, and cmux shows its copy of the helper's tree instead.
public struct RemoteLayerRemoteElement {
    /// What names an element: plain data, so it goes where the stand-in itself may not, and makes one there.
    public struct Name: Sendable {
        let token: Data
        let pid: pid_t
    }

    /// The stand-in, for `accessibilityChildren` or `accessibilityParent`.
    public let object: NSObject
    public let name: Name

    /// The longest token taken, in bytes (AppKit's has 20).
    public static let maxToken = 256

    private static var kind: NSObject.Type? { NSClassFromString("NSAccessibilityRemoteUIElement") as? NSObject.Type }

    /// What another process needs to stand for `element` of this one.
    public static func token(for element: NSObject) -> Data? {
        let selector = #selector(RemoteLayerRemoteElementMethods.remoteToken(forLocalUIElement:))
        guard let kind, kind.responds(to: selector) else { return nil }
        return kind.perform(selector, with: element)?.takeUnretainedValue() as? Data
    }

    /// The element `token` names. Nil for one this macOS cannot read, and for one of another process than `pid`: a
    /// helper stands for its own elements and no other app's.
    public init?(token: Data, of pid: pid_t) {
        let make = #selector(RemoteLayerRemoteElementMethods.initWithRemoteToken(_:))
        guard !token.isEmpty, token.count <= Self.maxToken, let kind = Self.kind, kind.instancesRespond(to: make),
              let allocated = kind.perform(#selector(RemoteLayerRemoteElementMethods.makeInstance))?.takeUnretainedValue() as? NSObject,
              // `init` takes over the reference `alloc` made and returns it, so the result's is this struct's to keep.
              let object = allocated.perform(make, with: token)?.takeRetainedValue() as? NSObject else { return nil }
        let owner = #selector(RemoteLayerRemoteElementMethods.processIdentifier)
        guard object.responds(to: owner), let implementation = object.method(for: owner) else { return nil }
        let read = unsafeBitCast(implementation, to: (@convention(c) (NSObject, Selector) -> pid_t).self)
        guard pid > 0, read(object, owner) == pid else { return nil }
        self.object = object
        name = Name(token: token, pid: pid)
    }

    /// Another stand-in for the element `name` is of.
    public init?(_ name: Name) {
        self.init(token: name.token, of: name.pid)
    }

    /// Names the window the element is in, which the elements below it answer as theirs (`AXWindow`,
    /// `AXTopLevelUIElement`).
    public func setWindow(_ window: RemoteLayerRemoteElement) {
        for selector in [#selector(RemoteLayerRemoteElementMethods.setWindowUIElement(_:)),
                         #selector(RemoteLayerRemoteElementMethods.setTopLevelUIElement(_:))] where object.responds(to: selector) {
            object.perform(selector, with: window.object)
        }
    }

    /// Names `pid`, the process that shows `element`, as the one an assistive app is told it and everything in it
    /// belong to (`AXUIElementGetPid`); requests still come here. A tool that keeps to the elements of the app it works
    /// in left a helper's out and pressed one of cmux's (Peekaboo 4.11.0, 2026-12-22).
    public static func present(_ element: NSObject, by pid: pid_t) {
        let selector = #selector(RemoteLayerRemoteElementMethods.setPresenterProcessIdentifier(_:))
        guard element.responds(to: selector), let method = element.method(for: selector) else { return }
        unsafeBitCast(method, to: (@convention(c) (NSObject, Selector, pid_t) -> Void).self)(element, selector, pid)
    }

    /// Says that this process's elements stand in another's tree. Without it a lookup by place on screen, which starts
    /// in cmux's window, fails at the pane instead of going on here. False when this macOS cannot.
    public static func serveRemotely() -> Bool {
        let selector = #selector(RemoteLayerRemoteElementMethods.setRemoteUIApp(_:))
        guard let kind, let method = class_getClassMethod(kind, selector) else { return false }
        unsafeBitCast(method_getImplementation(method), to: (@convention(c) (AnyClass, Selector, Bool) -> Void).self)(kind, selector, true)
        return true
    }
}
