import Foundation
import Testing
@testable import CmuxMobileChief

/// Redundant-UI audit shell-05 (I40): while Home showed the rows it kept from an earlier read, a
/// floating capsule with a spinner and "Updating…" sat over the bottom of the list until the
/// Mac's list came (every cold launch, every return with a kept list). The rows themselves
/// changing says the list was read; the Mac's Home list shows no note. Kept rows now update in
/// place with nothing over them.
@MainActor
@Suite struct HomeKeptRowsNoNoteTests {
    static func rows(_ count: Int) -> [MacHomeRow] {
        (0..<count).compactMap { index in
            MacHomeRow.pooled(wire: ["id": "kept-\(index)", "kind": "direct", "name": "Conversation \(index)"])
        }
    }

    /// Kept rows, a live list and an empty list all say nothing; only a list with no rows yet
    /// says it is on its way.
    @Test func rowsOnScreenNeedNoNote() {
        for rows in [Self.rows(8), Self.rows(1), []] {
            #expect(HomeListNote.make(rows: rows, homeMacID: "mac-1", macsMayExist: true, searching: false, failing: false) == .none)
        }
        #expect(HomeListNote.make(rows: nil, homeMacID: "mac-1", macsMayExist: true, searching: false, failing: false) == .connecting)
    }

    /// The screen draws no "Updating…" capsule over the list (its overlay and its accessibility
    /// id are gone, not hidden behind a flag).
    @Test func homeDrawsNoUpdatingCapsule() throws {
        let home = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxMobileChief/ConversationsHome.swift")
        let text = try String(contentsOf: home, encoding: .utf8)
        #expect(!text.contains("home.note.updating"))
        #expect(!text.contains("Text(\"Updating…\")"))
    }
}
