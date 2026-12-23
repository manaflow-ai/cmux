import AppKit
import ApplicationServices
@testable import CmuxRemoteLayerKit
import Testing

@MainActor @Suite("Client focus scratch", .serialized)
struct ClientFocusScratchTests {
    @Test func asked() async throws {
        print("VARY macOS \(ProcessInfo.processInfo.operatingSystemVersionString), trusted \(AXIsProcessTrusted())")
        let content = NSView(), first = NSTextField(string: ""), second = NSTextField(string: "")
        first.frame = NSRect(x: 0, y: 0, width: 100, height: 24)
        second.frame = NSRect(x: 0, y: 40, width: 100, height: 24)
        first.setAccessibilityIdentifier("first"); second.setAccessibilityIdentifier("second")
        content.addSubview(first); content.addSubview(second)
        let pane = try RemoteLayerAccessibilityHostTests.Pane(content)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        let token = try #require(pane.elements.first)
        let window = try #require(pane.surface?.window)
        func who() -> String { first.currentEditor() != nil ? "first" : second.currentEditor() != nil ? "second" : "neither" }
        func direct() throws -> String {
            _ = window.makeFirstResponder(first)
            try RemoteLayerAccessibilityHostTests().set("AXFocused", #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:)), to: true, on: try #require(second.cell))
            return who()
        }
        func reads() { for o in [first, second] { _ = o.cell?.accessibilitySubrole(); _ = o.cell?.accessibilityLabel(); _ = o.accessibilityTitle(); _ = o.accessibilityIdentifier() } }
        print("VARY direct call after opening the pane: \(try direct())")
        for turn in 1...10 {
            _ = window.makeFirstResponder(first)
            reads()
            let asked = pane.focusAsked
            let answer = await Task.detached { RemoteLayerAccessibilityHostTests.askForFocus(under: token, field: "second") }.value
            print("VARY client \(turn): answer \(answer.map { "\($0.rawValue)" } ?? "no field"), focus \(who()), cmux asked \(pane.focusAsked - asked)")
        }
        reads()
        print("VARY direct call after reads: \(try direct())")
    }
}
