import AppKit
import CmuxNextDaemon
@testable import CmuxNextNotifications
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct NotificationsPanelListCacheTests {
    private func makeRow(_ id: String, body: String = "Body text", unread: Bool = true) -> NotificationsPanelRow {
        NotificationsPanelRow(
            id: id,
            title: "Notification \(id)",
            subtitle: "Sub \(id)",
            body: body,
            level: .info,
            source: "daemon",
            workspaceTitle: "Workspace",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            unread: unread,
            surface: nil,
            terminal: nil
        )
    }

    @Test func realizeSkipsRedundantPassesForUnchangedViewportAndInvalidatesOnChange() {
        let list = NotificationsPanelList(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        list.maxViewportHeight = 200
        var realizePasses = 0
        list.onRealizePass = { realizePasses += 1 }

        let now = Date(timeIntervalSince1970: 1_700_000_060)
        let rows = (0..<12).map { makeRow("n\($0)") }
        list.show(rows, width: 320, now: now)
        #expect(realizePasses == 1)
        let mountedCount = list.mounted.count
        #expect(mountedCount > 0)

        // Repeat realize and repeat show with identical inputs hit the fast path.
        list.realize()
        list.show(rows, width: 320, now: now)
        #expect(realizePasses == 1)
        #expect(list.mounted.count == mountedCount)

        // Changing selection invalidates the realized key cleanly.
        list.select("n0")
        list.realize()
        #expect(realizePasses == 2)
        list.realize()
        #expect(realizePasses == 2)

        // Changing row data bumps revision and invalidates the cache.
        var updated = rows
        updated[0] = makeRow("n0", body: "Updated body", unread: false)
        list.show(updated, width: 320, now: now)
        #expect(realizePasses == 3)

        // External superview detachment invalidates the fast path even at unchanged width.
        list.mounted["n0"]?.removeFromSuperview()
        list.realize()
        #expect(realizePasses == 4)
        #expect(list.mounted["n0"]?.superview === list)

        // Width change invalidates the cache.
        list.show(updated, width: 340, now: now)
        #expect(realizePasses == 5)
        #expect(list.mounted["n0"] != nil)
    }
}
