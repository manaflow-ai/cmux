#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
@testable import CmuxNextControl
import Testing

/// `debug.ax_tree` reads the app's own accessibility tree in process (no Accessibility grant), in the
/// window-local top-left points `debug.mouse` takes, so a node's center clicks it.
@MainActor @Suite(.serialized)
struct AccessibilityTreeTests {
    private func window(_ views: [NSView]) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        for view in views { window.contentView?.addSubview(view) }
        return window
    }

    @Test func aShownButtonIsReadAtItsTopLeftWindowPoint() throws {
        let skip = NSButton(title: "Skip", target: nil, action: nil)
        skip.frame = CGRect(x: 20, y: 250, width: 80, height: 30) // bottom-left origin: 20 pt below the top
        let window = window([skip])
        defer { window.close() }
        let (nodes, truncated) = AccessibilityTree.walk(try #require(window.contentView), in: window, limit: AccessibilityTree.defaultLimit)
        #expect(!truncated)
        let node = try #require(nodes.first { $0.text == "Skip" }, "no Skip node in \(nodes)")
        #expect(node.role == NSAccessibility.Role.button.rawValue)
        #expect(node.rect == CGRect(x: 20, y: 20, width: 80, height: 30))
        #expect(node.enabled == true)
    }

    @Test func aHiddenViewAndTheWalkLimitAreKept() throws {
        let shown = NSButton(title: "Shown", target: nil, action: nil)
        let hidden = NSButton(title: "Hidden", target: nil, action: nil)
        hidden.isHidden = true
        let window = window([shown, hidden])
        defer { window.close() }
        let content = try #require(window.contentView)
        let all = AccessibilityTree.walk(content, in: window, limit: AccessibilityTree.defaultLimit).nodes.map(\.text)
        #expect(all.contains("Shown"))
        #expect(!all.contains("Hidden"))
        #expect(AccessibilityTree.walk(content, in: window, limit: 1).truncated)
    }
}
#endif
