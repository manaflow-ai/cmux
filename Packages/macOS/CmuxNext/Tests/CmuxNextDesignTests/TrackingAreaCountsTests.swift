import AppKit
@testable import CmuxNextDesign
import Testing

/// The native-120 bench's tracking-area counter (``TrackingAreaCounts``). Its first start walks every class in the
/// process, root classes that answer no message among them (`__NSGenericDeallocHandler`): the walk must not message
/// them, or the app aborts the moment a bench starts counting.
@MainActor
@Suite
struct TrackingAreaCountsTests {
    final class RebuildingView: NSView {
        private var area: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let next = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(next)
            area = next
        }
    }

    @Test func countsEachUpdateOnceWithItsAreaChurn() throws {
        let counter = LayoutPassGuard.shared.trackingAreas
        counter.start()
        defer { counter.stop(); counter.reset() }
        #expect(counter.isInstalled)
        #expect(counter.wrappedClasses > 0)
        let view = RebuildingView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        for _ in 0..<3 { view.updateTrackingAreas() }
        let row = try #require(counter.byClass.first { $0.viewClass == String(reflecting: RebuildingView.self) })
        #expect(row.overrides)
        #expect(row.count == TrackingAreaCounts.Count(updates: 3, adds: 3, removes: 2))
    }
}
