import AppKit
import CmuxRemoteLayerWire
import SwiftUI
import Testing
@testable import CmuxRemoteLayerKit

/// 2026-12-15 app campaign: every SwiftUI helper's accessibility tree was one empty group, so `cmux helper tree`
/// showed an agent nothing to press and VoiceOver read nothing in the pane. In its own process an `NSHostingView` has
/// no accessibility children until an assistive client asks (`AXEnhancedUserInterface`), and SwiftUI's nodes
/// implement the NSAccessibility methods without declaring `NSAccessibilityProtocol`, which the tree walker cast to.
/// These make a window, which needs the window server: without one they skip.
@Suite("SwiftUI in a helper's accessibility tree", .serialized)
@MainActor
struct RemoteLayerSwiftUIAccessibilityTests {
    @MainActor final class Presses {
        var count = 0
    }

    struct Probe: View {
        let presses: Presses
        var body: some View {
            VStack {
                Text("Title")
                Button("Increment") { presses.count += 1 }
                Toggle("A toggle", isOn: .constant(true))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @Test("its controls are nodes with roles, labels, values and frames, and a press reaches the button")
    func swiftUIControls() async throws {
        // The SDK's application before any SwiftUI view: SwiftUI observes the app it finds, which then cannot change class.
        RemoteLayerApplication.adopt(.shared)
        guard let screen = NSScreen.screens.first else { return }
        RemoteLayerAccessibility.enableClientAccessibility(RemoteLayerApplication.shared)
        let window = RemoteLayerWindow(size: NSSize(width: 300, height: 200))
        window.setFrameOrigin(NSPoint(x: screen.frame.minX + 40, y: screen.frame.minY + 40))
        let presses = Presses()
        let host = NSHostingView(rootView: Probe(presses: presses))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        let accessibility = RemoteLayerAccessibility(window: window)
        var tree: [RemoteLayerMessage.AccessibilityNode] = []
        for _ in 0..<100 where !tree.contains(where: { $0.role == "AXButton" }) {
            try await Task.sleep(for: .milliseconds(20))
            tree = accessibility.snapshot()
        }
        let button = try #require(tree.first { $0.role == "AXButton" }, "roles: \(tree.map(\.role))")
        #expect(button.label == "Increment")
        #expect(button.width > 0 && button.height > 0)
        #expect(button.x >= 0 && button.y >= 0 && button.x + button.width <= 300 && button.y + button.height <= 200)
        #expect(button.actions.contains(.press))
        #expect(tree.contains { $0.role == "AXCheckBox" && $0.label == "A toggle" && $0.value == "1" })
        #expect(tree.contains { $0.role == "AXStaticText" && $0.value == "Title" })
        accessibility.perform(.init(seq: 1, id: button.id, verb: .press))
        for _ in 0..<100 where presses.count == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(presses.count == 1)
    }
}
