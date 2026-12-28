import AppKit
import CmuxNextDaemon
@testable import CmuxNextNotifications
import CmuxNextTestSupport
import Testing

/// Wave 12: hovering a row in the Notifications panel forwards the row for prewarm and clears on leave or removal.
@MainActor @Suite(.serialized, .closesItsWindows) struct NotificationRowHoverPrewarmTests {
    private static func makeRow(_ id: String, title: String) -> NotificationsPanelRow {
        NotificationsPanelRow(
            id: id,
            title: title,
            subtitle: nil,
            body: "Done",
            level: .info,
            source: "agent",
            workspaceTitle: "cmux",
            createdAt: Date(timeIntervalSince1970: 0),
            unread: true,
            surface: nil,
            terminal: nil,
        )
    }

    @Test func hoveringAndRemovingNotificationRowForwardsAndClearsHover() {
        let list = NotificationsPanelList()
        var hovered: [String?] = []
        list.hover = { hovered.append($0?.id) }

        let row1 = Self.makeRow("n1", title: "First")
        let row2 = Self.makeRow("n2", title: "Second")
        list.show([row1, row2], width: 340, now: Date(timeIntervalSince1970: 60))

        list.noteHover("n1", hovering: true)
        #expect(list.hoveredID == "n1")
        #expect(hovered.last == "n1")

        list.noteHover("n2", hovering: true)
        #expect(list.hoveredID == "n2")
        #expect(hovered.last == "n2")

        // Removing the hovered row on reload clears hover cleanly.
        list.show([row1], width: 340, now: Date(timeIntervalSince1970: 60))
        #expect(list.hoveredID == nil)
        #expect((hovered.last ?? nil) == nil)

        // Leaving an active hover clears it.
        list.noteHover("n1", hovering: true)
        #expect(hovered.last == "n1")
        list.noteHover("n1", hovering: false)
        #expect(list.hoveredID == nil)
        #expect((hovered.last ?? nil) == nil)
    }
}
