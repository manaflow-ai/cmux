import AppKit
import Testing
@testable import CmuxRemoteLayerKit

/// Elements that implement the NSAccessibility methods without declaring `NSAccessibilityProtocol`, as SwiftUI's
/// nodes do. No window, so these run without the window server.
@Suite("An accessibility element read by its methods")
@MainActor
struct RemoteLayerAXElementTests {
    final class Node: NSObject {
        nonisolated(unsafe) var focused = false
        @objc func isAccessibilityElement() -> Bool { true }
        @objc func accessibilityRole() -> String? { "AXButton" }
        @objc func accessibilityLabel() -> String? { "Save" }
        @objc func accessibilityFrame() -> NSRect { NSRect(x: 1, y: 2, width: 30, height: 40) }
        @objc func isAccessibilityEnabled() -> Bool { false }
        @objc func isAccessibilityFocused() -> Bool { focused }
        @objc func setAccessibilityFocused(_ value: Bool) { focused = value }
        @objc func accessibilityValue() -> Any? { NSNumber(value: 1) }
    }

    /// Only a role: every other method is missing.
    final class RoleOnly: NSObject {
        @objc func accessibilityRole() -> String? { "AXGroup" }
    }

    @Test func aNodeThatDoesNotDeclareTheProtocolIsRead() throws {
        let node = Node()
        #expect(!(node is any NSAccessibilityProtocol))
        let element = try #require(RemoteLayerAXElement(node))
        #expect(element.isElement)
        #expect(element.role == "AXButton")
        #expect(element.label == "Save")
        #expect(element.value == "1")
        #expect(element.frame == NSRect(x: 1, y: 2, width: 30, height: 40))
        #expect(!element.isEnabled)
        #expect(!element.isFocused)
        element.focus()
        #expect(node.focused)
        #expect(element.isFocused)
    }

    @Test func aMissingMethodReadsAsItsDefault() throws {
        let element = try #require(RemoteLayerAXElement(RoleOnly()))
        #expect(!element.isElement)
        #expect(element.frame == .zero)
        #expect(element.isEnabled)
        #expect(!element.isFocused)
        #expect(element.children == nil)
        #expect(element.label.isEmpty && element.value.isEmpty)
        element.focus()
    }

    @Test func anObjectWithoutTheMethodsIsNoElement() {
        #expect(RemoteLayerAXElement(NSObject()).map { _ in true } == nil)
    }
}
