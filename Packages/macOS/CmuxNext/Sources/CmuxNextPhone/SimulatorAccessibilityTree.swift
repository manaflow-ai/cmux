import Foundation

/// Reads a booted iOS simulator's accessibility tree. ``SimulatorKitHID`` is the real one (CoreSimulator's
/// accessibility bridge, ``SimulatorAccessibilityBridge``); tests pass a fake.
public protocol SimulatorAccessibilityReading: Sendable {
    /// Whether the bridge loaded on this Mac; without it the simulator offers no tree.
    var isAccessibilityAvailable: Bool { get }
    /// The frontmost app's tree, frames in device points (the space taps use).
    func accessibilityTree(of udid: String) async throws -> PhoneElement
    /// The element at `point` (device points), without its children; nil when nothing is there.
    func accessibilityElement(at point: PhonePoint, of udid: String) async throws -> PhoneElement?
}

/// One element as the simulator's accessibility bridge answers it. The live one
/// (``SimulatorAccessibilityBridge``) asks the simulator for each value; tests read a recorded tree.
protocol SimulatorAXElement {
    /// The element's identity in the simulator (process and object), so a cycle is read once.
    var identity: SimulatorAXIdentity? { get }
    var role: String? { get }
    var label: String? { get }
    /// A string, a number (a switch's 0 or 1, a slider's position), or nil.
    var value: Any? { get }
    var identifier: String? { get }
    /// In device points, top-left origin.
    var frame: CGRect { get }
    var children: [Self] { get }
}

/// A simulator element's process and object id.
struct SimulatorAXIdentity: Hashable {
    let pid: Int32
    let objectID: UInt64
}

/// Turns the bridge's elements into ``PhoneElement``s: AppKit's role names without the `AX` prefix
/// (`AXButton` is `Button`), values as text. Bounded, so an app with a runaway tree still answers.
struct SimulatorAXTreeReader {
    /// The most elements one read returns (a long list shows its visible rows, a few hundred at most).
    var maxElements = 4000
    /// The deepest level read.
    var maxDepth = 64

    func read<Element: SimulatorAXElement>(_ root: Element) -> PhoneElement {
        var budget = maxElements
        var ancestors = Set<SimulatorAXIdentity>()
        return read(root, depth: 0, budget: &budget, ancestors: &ancestors)
    }

    /// The one element, without its children (a hit test's answer).
    func single<Element: SimulatorAXElement>(_ element: Element) -> PhoneElement {
        Self.element(element, children: [])
    }

    private func read<Element: SimulatorAXElement>(_ element: Element, depth: Int, budget: inout Int,
                                                   ancestors: inout Set<SimulatorAXIdentity>) -> PhoneElement {
        budget -= 1
        let identity = element.identity
        if let identity { ancestors.insert(identity) }
        defer { if let identity { ancestors.remove(identity) } }
        var children: [PhoneElement] = []
        if depth < maxDepth {
            for child in element.children {
                guard budget > 0 else { break }
                // An app can list an element among its own descendants: read it once, where it first appears.
                if let id = child.identity, ancestors.contains(id) { continue }
                children.append(read(child, depth: depth + 1, budget: &budget, ancestors: &ancestors))
            }
        }
        return Self.element(element, children: children)
    }

    private static func element<Element: SimulatorAXElement>(_ element: Element, children: [PhoneElement]) -> PhoneElement {
        let frame = element.frame
        return PhoneElement(role: shortRole(element.role), label: element.label ?? "", identifier: element.identifier ?? "",
                            value: text(element.value),
                            frame: PhoneRect(x: frame.origin.x, y: frame.origin.y, width: frame.size.width, height: frame.size.height),
                            children: children)
    }

    /// `AXButton` → `Button`, as the Android tree names a widget by its class's last part.
    static func shortRole(_ role: String?) -> String {
        guard let role, !role.isEmpty else { return "Element" }
        return role.hasPrefix("AX") && role.count > 2 ? String(role.dropFirst(2)) : role
    }

    static func text(_ value: Any?) -> String {
        switch value {
        case let string as String: string
        case let attributed as NSAttributedString: attributed.string
        case let number as NSNumber: number.stringValue
        default: ""
        }
    }
}

extension PhoneElement {
    /// The element a tap at `point` lands on: the smallest one whose frame holds it, the deepest and
    /// last-listed (drawn on top) among equals. Nil when the point is outside every element.
    public func element(at point: PhonePoint) -> PhoneElement? {
        var best: (element: PhoneElement, area: Double)?
        for candidate in flattened where candidate.frame.contains(point) {
            let area = candidate.frame.width * candidate.frame.height
            if let current = best, area > current.area { continue }
            best = (candidate, area)
        }
        return best.map { element in
            var single = element.element
            single.children = []
            return single
        }
    }
}

extension PhoneRect {
    /// Whether `point` is inside, edges included.
    public func contains(_ point: PhonePoint) -> Bool {
        width > 0 && height > 0 && point.x >= x && point.x <= x + width && point.y >= y && point.y <= y + height
    }
}
