import AppKit
@testable import CmuxRemoteLayerKit
@testable import CmuxRemoteLayerWire
import Darwin
import Testing

/// Scratch: on the base, cmux's copy asks a plain text field in a pane to take the focus from another.
@MainActor @Suite("Scratch base focus", .serialized) struct BaseFocusScratchTests {
    @MainActor final class Heard { var messages: [RemoteLayerMessage] = [] }
    final class Field: NSTextField { override func becomeFirstResponder() -> Bool { super.becomeFirstResponder() } }

    @Test func focus() async throws {
        print("VARY CASE base copy, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        for kind in ["NSTextField", "NSTextField", "subclass"] {
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            let first: NSTextField = kind == "subclass" ? Field(string: "") : NSTextField(string: "")
            let second: NSTextField = kind == "subclass" ? Field(string: "") : NSTextField(string: "")
            first.frame = NSRect(x: 0, y: 0, width: 100, height: 24)
            second.frame = NSRect(x: 0, y: 40, width: 100, height: 24)
            content.addSubview(first)
            content.addSubview(second)
            let helper = RemoteLayerHelper(name: "test") { _, _ in RemoteLayerSurface(view: content) }
            RemoteLayerAccessibility.enableClientAccessibility(NSApp)  // as the helper's start does
            let heard = Heard()
            var pair: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let host = RemoteLayerMainChannel(fd: pair[1], label: "host-test", onMessage: { heard.messages.append($0) }, onClose: { _ in })
            helper.connect(fd: pair[0], exitWhenClosed: false)
            let rect = RemoteLayerMessage.Geometry(width: 300, height: 200, screenX: 0, screenY: 0, scale: 2)
            let look = RemoteLayerMessage.Appearance(dark: true, background: "#111111", foreground: "#eeeeee", accent: "#aa1177")
            host.send(.hello(.init(version: 1, geometry: rect, appearance: look, focused: true, active: true)))
            host.send(.surfaceOpen(.init(id: "a", geometry: rect, appearance: look, focus: .init(focused: true), args: [])))
            func tree() -> [RemoteLayerMessage.AccessibilityNode] {
                heard.messages.reversed().lazy.compactMap { if case .surface(_, .accessibilityTree(let tree)) = $0 { tree.nodes } else { nil } }.first ?? []
            }
            func until(_ done: () -> Bool) async throws {
                for _ in 0..<300 where !done() { try await Task.sleep(for: .milliseconds(10)) }
            }
            try await until { helper.surfaces["a"] != nil && tree().contains { $0.role == "AXTextField" } }
            let window = try #require(helper.surfaces["a"]?.window)
            func who() -> String {
                guard let field = (window.firstResponder as? NSTextView)?.delegate as? NSTextField else { return window.firstResponder.map { "\(type(of: $0))" } ?? "nobody" }
                return field === first ? "first" : field === second ? "second" : "another"
            }
            let start = window.makeFirstResponder(first), before = who()
            let nodes = tree().filter { $0.role == "AXTextField" }
            for node in nodes { print("VARY      node \(node.id) y \(node.y) takes \(node.actions)") }
            print("VARY      second is an element \(second.isAccessibilityElement()), its cell \(second.cell?.isAccessibilityElement() ?? false)")
            guard let target = nodes.min(by: { $0.y < $1.y }) else { print("VARY base \(kind): no text field in the tree of \(tree().count)"); continue }
            // What cmux sends for a client's AXFocused, whether or not the node says it takes it.
            host.send(.surface(id: "a", message: .accessibilityAction(.init(seq: 1, id: target.id, verb: .focus))))
            try await until { heard.messages.contains(.surface(id: "a", message: .ack(.init(seq: 1)))) }
            print("VARY base \(kind): \(who() == "second" ? "MOVED" : "STAYED") \(before) (\(start)) -> \(who()), node says focus \(target.actions.contains(.focus))")
            host.close()
            window.close()
        }
    }
}
