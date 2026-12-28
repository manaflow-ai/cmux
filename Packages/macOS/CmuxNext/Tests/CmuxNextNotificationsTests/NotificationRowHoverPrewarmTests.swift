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

    @Test func prewarmTrackerPrioritizesKeyboardSelectionAndClearsPreviousReceiver() {
        final class FakeSidebar {
            var events: [(String?, String?)] = []
        }

        let r1 = Self.makeRow("n1", title: "One")
        let r2 = Self.makeRow("n2", title: "Two")
        let tracker = NotificationsPanelPrewarmTracker<FakeSidebar>()
        let s1 = FakeSidebar()
        let s2 = FakeSidebar()
        let apply: (FakeSidebar, String?, String?) -> Void = { $0.events.append(($1, $2)) }

        tracker.setHovered(r2)
        #expect(tracker.targetRow(selected: r1)?.id == "n2")
        tracker.sync(receiver: s1, workspace: "w2", tab: "t2", apply: apply)
        #expect(s1.events.count == 1)
        #expect(s1.events.last?.0 == "w2" && s1.events.last?.1 == "t2")

        // Arrow-key navigation takes precedence over a stationary pointer hover.
        tracker.preferSelection()
        #expect(tracker.targetRow(selected: r1)?.id == "n1")
        // Switching active window clears the previous sidebar before prewarming the new one.
        tracker.sync(receiver: s2, workspace: "w1", tab: "t1", apply: apply)
        #expect(s1.events.count == 2)
        #expect(s1.events.last?.0 == nil && s1.events.last?.1 == nil)
        #expect(s2.events.count == 1)
        #expect(s2.events.last?.0 == "w1" && s2.events.last?.1 == "t1")

        tracker.reset { $0.events.append((nil, nil)) }
        #expect(s2.events.count == 2)
        #expect(s2.events.last?.0 == nil && s2.events.last?.1 == nil)
    }
}
