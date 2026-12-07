@testable import CmuxNextApp
import CmuxNextAppCore
import CmuxNextDaemon
import CmuxNextLayout
import CoreGraphics
import Foundation
import Testing

/// #74725: a window's record keeps the frame of the display it was on, so the next launch can move
/// the window with that display when the arrangement changed (`WindowPlacement.restoredFrame`).
/// The frame must survive every hop: the saved JSON, the registry rebuilt from the records, the
/// registry's Rust answers (which carry no copy of it), and the record written back.
@MainActor @Suite struct WindowDisplayFrameRecordTests {
    static let displayFrame = CGRect(x: -240, y: 900, width: 1920, height: 1080)
    static let frame = CGRect(x: -80, y: 1020, width: 1100, height: 720)

    @Test func theRecordsJSONKeepsTheDisplayFrame() throws {
        var document = WindowStateDocument(windows: [WindowRecord(id: "w", workspaceKeys: [WorkspaceKey(rawValue: "ws")],
                                                                  frame: WindowFrame(rect: Self.frame), display: "external",
                                                                  displayFrame: WindowFrame(rect: Self.displayFrame))])
        document.lastDisplayFrame = WindowFrame(rect: Self.displayFrame)
        let read = try JSONDecoder().decode(WindowStateDocument.self, from: JSONEncoder().encode(document))
        #expect(read.windows.first?.displayFrame?.rect == Self.displayFrame)
        #expect(read.lastDisplayFrame?.rect == Self.displayFrame)
        // A record from an older build has none: it decodes, with no display frame.
        let older = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w","display":"external"}"#.utf8))
        #expect(older.displayFrame == nil)
    }

    @Test func theRegistryKeepsTheDisplayFrameThroughItsActions() throws {
        var registry = WindowRegistry(records: [WindowRecord(id: "w", workspaceKeys: [WorkspaceKey(rawValue: "ws")],
                                                             frame: WindowFrame(rect: Self.frame), display: "external",
                                                             displayFrame: WindowFrame(rect: Self.displayFrame))])
        #expect(registry.window("w")?.displayFrame == Self.displayFrame)
        // An action Rust answers rebuilds every window from its reply.
        _ = registry.openWindow(id: "other", workspaceIDs: ["ws2"])
        #expect(registry.window("w")?.displayFrame == Self.displayFrame)
        // The window moved to another display: frame, display and its frame change together.
        let moved = CGRect(x: 0, y: 0, width: 1440, height: 900)
        registry.setGeometry("w", frame: CGRect(x: 100, y: 100, width: 800, height: 600), display: "built-in", displayFrame: moved)
        let record = try #require(registry.record("w", state: nil, order: 0))
        #expect(record.display == "built-in")
        #expect(record.displayFrame?.rect == moved)
    }
}
