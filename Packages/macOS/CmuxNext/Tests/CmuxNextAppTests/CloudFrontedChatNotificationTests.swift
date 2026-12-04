import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextNotifications
import Foundation
import Testing

/// A Cloud chat this Mac's tab shows in place finishes: its daemon posts the notification on its own tab on the Cloud
/// machine, which no window shows. The Mac tab that shows the chat takes the arrival (`arriveFronted`): kept unread,
/// it is marked unread, so its dot, its pane's ring and its workspace row's dot show; read on sight, it is not.
@MainActor
struct CloudFrontedChatNotificationTests {
    /// The Mac tab (a conversation tab in workspace "1+1") and a finished turn from the Cloud machine.
    static func fixture() throws -> (NotificationCenterService, LocatedTab, DaemonNotification) {
        _ = NSApplication.shared
        let store = DaemonStore()
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, kind: .conversation)])
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "1+1", screens: [screen])]))
        let service = NotificationCenterService()
        let mac = try #require(service.locate(surface: SurfaceID(rawValue: 1), in: store))
        let wire = #"{"notification":7,"title":"1+1 finished","body":"1 + 1 = 2","level":"info","surface":42,"source":"agent"}"#
        let notification = try JSONDecoder().decode(DaemonNotification.self, from: Data(wire.utf8))
        return (service, mac, notification)
    }

    @Test func aCloudChatThatFinishesUnseenMarksTheMacTabUnread() throws {
        let (service, mac, notification) = try Self.fixture()
        var marked: [String] = []
        service.markFrontedUnread = { marked.append($0.id) }
        service.arriveFronted(notification, mac: mac, machine: "vm_1", visibility: .hidden)
        #expect(marked == [mac.tab.id], "the Mac tab of a Cloud chat that finished unseen showed no dot or ring")
        #expect(service.frontedArrival == nil)
    }

    @Test func aCloudChatThatFinishesInFrontOfThePersonIsReadOnSight() throws {
        let (service, mac, notification) = try Self.fixture()
        var marked: [String] = []
        service.markFrontedUnread = { marked.append($0.id) }
        let watched = TerminalVisibility(tabSelected: true, paneOnScreen: true, windowShown: true, appActive: true, focused: true)
        service.arriveFronted(notification, mac: mac, machine: "vm_1", visibility: watched)
        #expect(marked.isEmpty, "a Cloud chat the person watched finish was marked unread")
    }
}
