import AppKit
@testable import CmuxNextApps
import CmuxNextTestSupport
import Testing

@MainActor
@Suite("AppWidgetAreaView cache", .serialized, .closesItsWindows)
struct AppWidgetAreaViewCacheTests {
    @Test func cachesAddButtonHeightAndSkipsNoOpWindowAndSizeCallbacks() {
        let client = AppsClient(transport: FakePanelsTransport())
        let area = AppWidgetArea(client: client, place: "sidebar")
        area.isEditing = true
        let view = AppWidgetAreaView(area: area)
        view.frame = NSRect(x: 0, y: 0, width: 260, height: 120)

        var addButtonMeasures = 0
        var sightRegistrations = 0
        var visibilityUpdates = 0
        view.onMeasureAddButton = { addButtonMeasures += 1 }
        view.onFollowSightRegistration = { sightRegistrations += 1 }
        view.onVisibilityUpdate = { visibilityUpdates += 1 }

        _ = view.preferredHeight(width: 260)
        _ = view.preferredHeight(width: 260)
        view.layoutTiles(animated: false)
        #expect(addButtonMeasures == 1)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        window.contentView?.addSubview(view)
        #expect(sightRegistrations == 1)

        view.viewDidMoveToWindow()
        #expect(sightRegistrations == 1)

        let beforeSize = visibilityUpdates
        view.setFrameSize(NSSize(width: 260, height: 120))
        #expect(visibilityUpdates == beforeSize)

        view.setFrameSize(NSSize(width: 300, height: 120))
        #expect(visibilityUpdates == beforeSize + 1)
    }
}
