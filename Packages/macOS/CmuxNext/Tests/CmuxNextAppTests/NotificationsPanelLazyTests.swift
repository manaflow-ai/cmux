import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextNotifications
import CmuxNextTestSupport
import Foundation
import Testing

/// REOPEN-F7 (xctrace of 4 warm realistic reopens, cmux23 job 7c919613): binding the actions at launch built the
/// notifications panel's view (NotificationHandlers.bind -> NotificationsPanelController -> NotificationsPanelView.init,
/// about 13 ms of applicationDidFinishLaunching before the first window frame), a panel no reopened window shows. The
/// view is made when the panel first opens; binding makes none.
@MainActor
@Suite(.serialized) struct NotificationsPanelLazyTests {
    @Test func bindingMakesNoPanelView() {
        let services = MachineIconTests.services()
        let controller = NotificationsPanelController(context: AppActionContext(services: services))
        #expect(controller.cardView == nil, "the notifications panel's view was built before it ever opened")
        #expect(!controller.isShown)
    }

    @Test func closeClearsKeyElsewhereAndOfflineReloadBumpsGenerationToDropStaleReplies() throws {
        let services = MachineIconTests.services()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }

        let controller = NotificationsPanelController(context: AppActionContext(services: services))
        defer { controller.close(restoringKey: false) }
        controller.show(in: window)
        #expect(controller.isShown)
        let genAfterOpen = controller.generation
        #expect(controller.panel?.onKeyElsewhere != nil)

        // An offline reload bumps generation so an earlier in-flight reply cannot overwrite it.
        controller.reload()
        #expect(controller.generation == genAfterOpen + 1)
        let json = Data(#"{"id":"stale-1","title":"Old","body":"stale","level":"info","created_at_ms":1000,"acknowledged":false}"#.utf8)
        let staleEntry = try JSONDecoder().decode(ListNotificationsRequest.Entry.self, from: json)
        controller.apply([staleEntry], generation: genAfterOpen)
        #expect(controller.rows.isEmpty, "stale reply from pre-offline generation must be dropped")

        // Closing clears onKeyElsewhere and bumps generation.
        let genBeforeClose = controller.generation
        controller.close(restoringKey: false)
        #expect(controller.panel?.onKeyElsewhere == nil, "close() must clear panel.onKeyElsewhere")
        #expect(controller.generation == genBeforeClose + 1)
    }
}
