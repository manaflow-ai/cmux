#if canImport(AppKit)
import AppKit
import CmuxNextCompat
import Testing

/// The app's one set of presence observers: overlapping away reasons end only at the last wake, and a subscriber
/// hears every event until it unsubscribes or goes away.
@MainActor @Suite
struct AppPresenceTests {
    @Test func overlappingAwayEndsAtTheLastWakeAndSubscribersHearEachEvent() {
        let app = NotificationCenter()
        let workspace = NotificationCenter()
        let presence = AppPresence(app: app, workspace: workspace)
        final class Owner {}
        var owner: Owner? = Owner()
        var heard: [AppPresence.Event] = []
        presence.subscribe(owner!) { heard.append($0) }
        app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(presence.isAway)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(presence.isAway)
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(!presence.isAway)
        #expect(heard == [.activated, .away, .away, .back, .back])
        owner = nil
        app.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(heard.count == 5)
    }
}
#endif
