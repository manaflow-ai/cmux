import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextNotifications
import Foundation
import Testing

/// A Cloud chat's notifications (cmux#66086): its "finished" / "needs input" notice and its
/// `cmux notify` land in the Cloud machine's store, and the person hears them as a local chat's.
/// Before, only this Mac's store was followed, so a Cloud chat showed its dot but never a banner,
/// a sound or the Dock.
@MainActor
struct CloudMachineNotificationTests {
    static func notification(_ id: Int, surface: Int? = 1, title: String = "Claude finished") throws -> DaemonNotification {
        let surface = surface.map { #","surface":\#($0)"# } ?? ""
        let wire = #"{"notification":\#(id),"title":"\#(title)","body":"","level":"info","source":"agent"\#(surface)}"#
        return try JSONDecoder().decode(DaemonNotification.self, from: Data(wire.utf8))
    }

    static let hidden = TerminalVisibility(tabSelected: false, paneOnScreen: false, windowShown: false, appActive: false)

    /// What a follow handed on, in order.
    final class Heard { var ids: [UInt64] = [] }

    static func chatStore() -> DaemonStore {
        let store = DaemonStore()
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, terminalResourceID: "term_7")])
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, resourceID: "ws_00000000000000000000000000000042", name: "cloud work", screens: [screen]),
        ]))
        return store
    }

    @Test func aCloudMachinesNotificationPostsABannerThatNamesItsMachine() throws {
        _ = NSApplication.shared
        let store = Self.chatStore()
        let service = NotificationCenterService()
        let located = try #require(service.locate(surface: SurfaceID(rawValue: 1), in: store))
        service.arrive(try Self.notification(9), located: located, visibility: Self.hidden, machine: "vm-cloud-1")
        let banner = try #require(service.desktop.posted.last, "a Cloud chat's finished turn posted no banner")
        #expect(banner.id == "cmux-notification-9@vm-cloud-1", "a Cloud machine's banner id must not collide with this Mac's")
        #expect(NotificationCenterService.bannerMachine(banner.id) == "vm-cloud-1")
    }

    @Test func thisMacsBannersNameNoMachine() throws {
        _ = NSApplication.shared
        let store = Self.chatStore()
        let service = NotificationCenterService()
        let located = try #require(service.locate(surface: SurfaceID(rawValue: 1), in: store))
        service.arrive(try Self.notification(9), located: located, visibility: Self.hidden)
        #expect(service.desktop.posted.last?.id == "cmux-notification-9")
        #expect(NotificationCenterService.bannerMachine("cmux-notification-9") == nil)
        // Only a tab banner carries a machine: another banner's `@` is its own.
        #expect(NotificationCenterService.bannerMachine("cmux-key-request@x") == nil)
        #expect(NotificationCenterService.bannerKey("tab_1", machine: nil) == "tab_1")
        #expect(NotificationCenterService.bannerKey("tab_1", machine: "vm-cloud-1") == "vm-cloud-1/tab_1")
    }

    @Test func aFollowedStoreHandsOnOnlyNotificationsThatArriveAfterTheFollowStarts() async throws {
        let store = Self.chatStore()
        store.notifications = [try Self.notification(3)]
        let heard = Heard()
        let task = DaemonNotificationFollowers.follow(store) { heard.ids.append($0.notification.rawValue) }
        defer { task.cancel() }
        store.notifications.append(try Self.notification(4))
        store.notifications.append(try Self.notification(5, surface: nil, title: "Deploy done"))
        for _ in 0..<200 where heard.ids.count < 2 { await Task.yield() }
        #expect(heard.ids == [4, 5], "an earlier notification bannered again, or a new one was missed")
    }
}
