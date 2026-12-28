import CmuxNextCompat
import Foundation

/// One element of a phone screen's accessibility tree: what agents read to
/// find what to tap (`cmux phone ui`).
public struct PhoneElement: Sendable, Hashable, Codable {
    /// The short role ("Button", "TextField", "StaticText").
    public var role: String
    /// The visible text or accessibility label.
    public var label: String
    /// The developer id (Android resource id, iOS accessibility identifier).
    public var identifier: String
    /// The element's current value (a text field's text), when it has one.
    public var value: String
    public var frame: PhoneRect
    public var children: [PhoneElement]

    public init(role: String, label: String = "", identifier: String = "", value: String = "",
                frame: PhoneRect, children: [PhoneElement] = []) {
        self.role = role
        self.label = label
        self.identifier = identifier
        self.value = value
        self.frame = frame
        self.children = children
    }

    /// Number of elements in this subtree without allocating an intermediate array.
    public var elementCount: Int {
        var total = 1
        for child in children { total += child.elementCount }
        return total
    }

    /// This element and all below it, depth first.
    public var flattened: [PhoneElement] {
        var result: [PhoneElement] = []
        result.reserveCapacity(elementCount)
        appendFlattened(into: &result)
        return result
    }

    private func appendFlattened(into result: inout [PhoneElement]) {
        result.append(self)
        for child in children { child.appendFlattened(into: &result) }
    }

    /// Encodes the accessibility tree with sorted keys off the caller's actor.
    @concurrent
    public nonisolated func encodedSortedJSON() async throws -> String {
        String(decoding: try JSONCoders.encodeSorted(self), as: UTF8.self)
    }
}
