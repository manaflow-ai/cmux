@testable import CmuxNextApp
import Testing

/// A helper app's notification as cmux posts it (PROTOCOL.md, "Notifications and badges"): its title, else its name,
/// and its name above its body, as a web notification names its site.
@Suite struct HelperNotificationTests {
    @Test func theNameLeadsTheBody() {
        let note = NotificationCenterService.helperNotification(name: "Clock", title: "Timer done", body: "Tea is ready")
        #expect(note.title == "Timer done")
        #expect(note.body == "Clock\nTea is ready")
    }

    @Test func anEmptyTitleOrBodyFallsBackToTheName() {
        let note = NotificationCenterService.helperNotification(name: "Clock", title: "  ", body: "\n")
        #expect(note.title == "Clock")
        #expect(note.body == "Clock")
    }
}
