import AppKit
@testable import CmuxNextOnboarding
import Foundation
import Testing

/// Regression coverage for Computer Use's helper row drag lifecycle.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct HelperAppTileDragRecoveryTests {
    /// cmux#65903: if AppKit reports a drag start but never delivers its end callback, the next
    /// press treats that stale session as finished so the helper row cannot stay blank forever.
    @Test func aStaleDragSessionIsRecoveredByTheNextPress() throws {
        let tile = HelperAppTile(appURL: URL(fileURLWithPath: "/Applications/cmux Computer Use.app"))
        let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))

        tile.draggingSession(NSDraggingSession(), willBeginAt: .zero)
        #expect(tile.dragging)
        #expect(tile.content.alphaValue == 0)

        tile.mouseDown(with: down)

        #expect(!tile.dragging, "a new press clears a drag session that never reported its end")
        #expect(tile.content.alphaValue == 1, "the next press restores the row's content")
    }
}
