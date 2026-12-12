#if os(iOS)
import CmuxMobileModel
import CmuxMobileNotifications
import Testing
@testable import CmuxMobileShell

@Suite struct CloudNotificationRouteTests {
    static var info: [AnyHashable: Any] { ["cmux": ["cloud": [
        "kind": "permission", "event_id": "event-1", "machine_id": "vm-1",
        "session_id": "shared-id", "team_id": "team-1",
    ]]] }

    /// No Cloud on the iPhone for now (CloudGate, Aziz 2026-12-03): a Cloud push routes nowhere.
    @Test func aCloudPushRoutesNowhereWhileCloudIsRemoved() {
        #expect(!CloudGate.enabled)
        #expect(NotificationRoute(userInfo: Self.info) == nil)
    }

    @Test func aCloudPushNeverBecomesAnUnscopedLocalSessionRoute() throws {
        try CloudGate.$enabled.withValue(true) { try check() }
    }

    private func check() throws {
        let route = try #require(NotificationRoute(userInfo: Self.info))
        #expect(route.kind == "cloud")
        #expect(route.cloud?.machineID == "vm-1")
        #expect(route.cloud?.sessionID == "shared-id")
        #expect(route.cloud?.teamID == "team-1")
        #expect(route.sessionID == nil)
        #expect(route.mac == nil)
        #expect(route.link == nil)
    }
}
#endif
