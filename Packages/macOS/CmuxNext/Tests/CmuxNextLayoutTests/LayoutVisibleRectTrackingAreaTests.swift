import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor
struct LayoutVisibleRectTrackingAreaTests {
    @Test func layoutViewsKeepTheirVisibleRectTrackingAreasAcrossUpdates() throws {
        _ = NSApplication.shared
        let views: [NSView] = [
            DividerMouseCatcherView(frame: NSRect(x: 0, y: 0, width: 10, height: 200)),
            DockEmptyButton(frame: NSRect(x: 0, y: 0, width: 120, height: 32)),
        ]
        for view in views {
            let foreignOwner = NSObject()
            let foreign = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: foreignOwner)
            view.addTrackingArea(foreign)

            view.updateTrackingAreas()
            let initial = view.trackingAreas.filter { $0.owner === view }
            let area = try #require(initial.first, "\(type(of: view)) registered no owned tracking area")
            #expect(initial.count == 1)
            #expect(area.options.contains(.inVisibleRect))

            for step in 1...5 {
                view.frame = NSRect(x: 0, y: 0, width: view.frame.width + CGFloat(step), height: view.frame.height)
                view.updateTrackingAreas()
            }
            let after = view.trackingAreas.filter { $0.owner === view }
            #expect(after.count == 1 && after.first === area, "\(type(of: view)) churned its tracking area across updates")
            #expect(view.trackingAreas.contains { $0 === foreign })

            view.removeTrackingArea(area)
            view.updateTrackingAreas()
            let recreated = view.trackingAreas.filter { $0.owner === view }
            #expect(recreated.count == 1 && recreated.first !== area)
        }
    }
}
