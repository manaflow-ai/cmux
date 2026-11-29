@testable import CmuxNextNotifications
import Testing

/// A tab banner's id names its daemon (DesktopNotifier.tabBannerID): two copies of the app under one
/// bundle id share one Notification Center, and each daemon counts its notification ids from 1, so a
/// bare `cmux-notification-<n>` of one copy replaced or withdrew the other's (notify-banner-click
/// relaunch-click, 2026-11-29T02:57Z: not_found beside another walk's Nightly).
struct TabBannerIDTests {
    @Test func twoDaemonsNeverShareABannerID() {
        let one = DesktopNotifier.tabBannerID(19, daemonPID: 4101)
        let other = DesktopNotifier.tabBannerID(19, daemonPID: 4202)
        #expect(one == "cmux-notification-19.d4101")
        #expect(one != other)
        #expect(one.hasPrefix(DesktopNotifier.tabBannerPrefix), "notifications.open still knows it for a tab's")
    }

    @Test func theSameDaemonGivesTheSameIDAfterAnAppRelaunch() {
        #expect(DesktopNotifier.tabBannerID(7, daemonPID: 4101) == DesktopNotifier.tabBannerID(7, daemonPID: 4101))
    }

    @Test func anUnknownDaemonAndAnotherMachineKeepTheirIDs() {
        #expect(DesktopNotifier.tabBannerID(8, daemonPID: nil) == "cmux-notification-8")
        #expect(DesktopNotifier.tabBannerID(8, daemonPID: 0) == "cmux-notification-8")
        #expect(DesktopNotifier.tabBannerID(8, daemonPID: nil, machine: "m1") == "cmux-notification-8@m1")
    }
}
