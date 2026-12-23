@preconcurrency import AppKit // its elements predate Sendable; these are used on the main thread, where they come
import ObjectiveC

/// The private `NSObject` methods AppKit asks an element an assistive app has. ``RemoteLayerOwnWindowElement`` answers
/// them and asks its real element the same ones; ``RemoteLayerOwnWindowElement/available`` looks each up first.
@objc protocol RemoteLayerClientRequests {
    typealias ClientError = UnsafeMutablePointer<Int32>
    @objc(_accessibilityAttributeNamesClientError:) func attributeNames(clientError: ClientError?) -> Any?
    @objc(_accessibilityValueForAttribute:clientError:) func value(ofAttribute name: NSString, clientError: ClientError?) -> Any?
    @objc(_accessibilityCanSetValueForAttribute:clientError:) func canSet(attribute name: NSString, clientError: ClientError?) -> Bool
    @objc(_accessibilityIndexOfChild:clientError:) func index(ofChild child: Any?, clientError: ClientError?) -> UInt
    @objc(_accessibilityArrayAttributeCount:clientError:) func count(ofAttribute name: NSString, clientError: ClientError?) -> UInt
    @objc(_accessibilityArrayAttributeValues:index:maxCount:clientError:)
    func values(ofAttribute name: NSString, from index: UInt, atMost count: UInt, clientError: ClientError?) -> Any?
    @objc(accessibilityShouldUseUniqueId) func usesUniqueID() -> Bool
}

/// One of the helper's elements as part of the helper's own window. The element itself says it is in cmux's window, as
/// a tool working there needs, and it can name only one. A tool aimed at the helper found a window with nothing in it,
/// or had its press refused as another window's (Cua Driver 0.40.2, agent-desktop, 2026-12-22). So the helper's window
/// hands out these: everything they say and do is the real element's, but for the window, the parent of the outermost
/// one and what process shows them.
final class RemoteLayerOwnWindowElement: NSObject, RemoteLayerClientRequests {
    /// False when this macOS lacks a method these need: the helper's window then gives its elements as they are.
    static let available: Bool = [
        #selector(RemoteLayerClientRequests.attributeNames(clientError:)), #selector(RemoteLayerClientRequests.value(ofAttribute:clientError:)),
        #selector(RemoteLayerClientRequests.canSet(attribute:clientError:)), #selector(RemoteLayerClientRequests.index(ofChild:clientError:)),
        #selector(RemoteLayerClientRequests.count(ofAttribute:clientError:)),
        #selector(RemoteLayerClientRequests.values(ofAttribute:from:atMost:clientError:)), #selector(RemoteLayerClientRequests.usesUniqueID),
    ].allSatisfy(NSObject.instancesRespond(to:))

    private static let remoteElement: AnyClass? = NSClassFromString("NSAccessibilityRemoteUIElement")
    /// Names the association of an element with its stand-in; only its address matters.
    private nonisolated(unsafe) static let key = UnsafeRawPointer(UnsafeMutablePointer<UInt8>.allocate(capacity: 1))

    private weak var element: NSObject?
    /// Set for an element AppKit makes anew for each question (a list's rows and cells), which nothing else keeps.
    private let kept: NSObject?
    private weak var home: NSWindow?
    /// The element's, taken once: a table of AppKit's holding this may outlive the element.
    private let elementHash: Int

    private init(_ element: NSObject, home: NSWindow, keeping: Bool) {
        self.element = element
        self.home = home
        kept = keeping ? element : nil
        elementHash = element.hash
    }

    /// The stand-in for `element` in `home`: the same one as long as the element lives, which owns it, so AppKit finds it
    /// by its id. An element AppKit itself finds by its place among its parent's children gets one of the same kind.
    static func standIn(for element: NSObject, in home: NSWindow) -> RemoteLayerOwnWindowElement {
        guard asked(element).usesUniqueID() else { return RemoteLayerOwnWindowElement(element, home: home, keeping: true) }
        if let known = objc_getAssociatedObject(element, key) as? RemoteLayerOwnWindowElement, known.home === home { return known }
        let made = RemoteLayerOwnWindowElement(element, home: home, keeping: false)
        objc_setAssociatedObject(element, key, made, .OBJC_ASSOCIATION_RETAIN)
        return made
    }

    /// `value` with a stand-in for each element in it. Windows and another process's elements (a web view's content)
    /// are left as they are.
    static func standingIn(for value: Any?, in home: NSWindow?) -> Any? {
        guard let home else { return value }
        if let list = value as? [Any] { return list.map { standingIn(for: $0, in: home) ?? $0 } }
        guard let element = value as? NSObject, !(element is RemoteLayerOwnWindowElement), !(element is NSWindow), !(element is NSApplication),
              remoteElement.map(element.isKind(of:)) != true,
              element.responds(to: #selector(NSAccessibilityProtocol.accessibilityRole))
                || element.responds(to: #selector(RemoteLayerAttributeMethods.attributeNames)) else { return value }
        return standIn(for: element, in: home)
    }

    /// `value` with the real element for each stand-in in it.
    static func real(_ value: Any?) -> Any? {
        if let list = value as? [Any] { return list.map { real($0) ?? $0 } }
        guard let standIn = value as? RemoteLayerOwnWindowElement else { return value }
        return standIn.element
    }

    /// `element` as what its private methods are called on. Every `NSObject` has them (``available``).
    private static func asked(_ element: NSObject) -> any RemoteLayerClientRequests {
        unsafeBitCast(element, to: (any RemoteLayerClientRequests).self)
    }

    private var asked: (any RemoteLayerClientRequests)? { element.map(Self.asked) }
    private func standingIn(for value: Any?) -> Any? { Self.standingIn(for: value, in: home) }

    override var hash: Int { elementHash }
    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? RemoteLayerOwnWindowElement else { return false }
        return other === self || (element.map { other.element?.isEqual($0) == true } ?? false) && other.home === home
    }

    // MARK: Its place

    func value(ofAttribute name: NSString, clientError: ClientError?) -> Any? {
        switch name {
        case "AXWindow", "AXTopLevelUIElement": home
        case "AXParent" where element is RemoteLayerContentView: home
        default: standingIn(for: asked?.value(ofAttribute: name, clientError: clientError))
        }
    }

    @objc func accessibilityParent() -> Any? { value(ofAttribute: "AXParent", clientError: nil) }
    @objc func accessibilityWindow() -> Any? { home }
    @objc func accessibilityTopLevelUIElement() -> Any? { home }
    @objc func accessibilityWindowNumber() -> Int {
        guard Thread.isMainThread, let home else { return 0 }
        // main-proof: checked above
        return MainActor.assumeIsolated { home.windowNumber }
    }

    @objc func isAccessibilityElement() -> Bool { true }
    override func accessibilityIsIgnored() -> Bool { false }
    func usesUniqueID() -> Bool { kept == nil }

    // MARK: The elements around it

    @objc func accessibilityChildren() -> Any? { value(ofAttribute: "AXChildren", clientError: nil) }
    @objc(accessibilityCellForColumn:row:) func cell(forColumn column: Int, row: Int) -> Any? {
        standingIn(for: (element as? any NSAccessibilityProtocol)?.accessibilityCell(forColumn: column, row: row))
    }

    func index(ofChild child: Any?, clientError: ClientError?) -> UInt {
        asked?.index(ofChild: Self.real(child), clientError: clientError) ?? UInt(NSNotFound)
    }

    func count(ofAttribute name: NSString, clientError: ClientError?) -> UInt { asked?.count(ofAttribute: name, clientError: clientError) ?? 0 }
    func values(ofAttribute name: NSString, from index: UInt, atMost count: UInt, clientError: ClientError?) -> Any? {
        standingIn(for: asked?.values(ofAttribute: name, from: index, atMost: count, clientError: clientError))
    }

    // AppKit finds a row by asking its table for one child. `NSObject`'s own answers read every child for that, which for
    // 3,000 rows took 20 ms each time.
    override func accessibilityIndex(ofChild child: Any) -> Int { element?.accessibilityIndex(ofChild: Self.real(child) ?? child) ?? NSNotFound }
    override func accessibilityArrayAttributeCount(_ name: NSAccessibility.Attribute) -> Int { element?.accessibilityArrayAttributeCount(name) ?? 0 }
    override func accessibilityArrayAttributeValues(_ name: NSAccessibility.Attribute, index: Int, maxCount: Int) -> [Any] {
        standingIn(for: element?.accessibilityArrayAttributeValues(name, index: index, maxCount: maxCount)) as? [Any] ?? []
    }

    // MARK: The rest is the element's

    func attributeNames(clientError: ClientError?) -> Any? { asked?.attributeNames(clientError: clientError) }
    func canSet(attribute name: NSString, clientError: ClientError?) -> Bool { asked?.canSet(attribute: name, clientError: clientError) ?? false }

    override func accessibilityParameterizedAttributeNames() -> [NSAccessibility.ParameterizedAttribute] {
        let names = element?.perform(#selector(RemoteLayerAttributeMethods.parameterizedAttributeNames))?.takeUnretainedValue()
        return names as? [NSAccessibility.ParameterizedAttribute] ?? []
    }

    override func accessibilityAttributeValue(_ name: NSAccessibility.ParameterizedAttribute, forParameter parameter: Any?) -> Any? {
        let ask = #selector(RemoteLayerAttributeMethods.attributeValue(_:for:))
        return standingIn(for: element?.perform(ask, with: name, with: Self.real(parameter))?.takeUnretainedValue())
    }

    override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || element?.responds(to: selector) == true }
    override func forwardingTarget(for selector: Selector!) -> Any? { element }
}
