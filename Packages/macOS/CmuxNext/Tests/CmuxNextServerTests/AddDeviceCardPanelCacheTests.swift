import AppKit
@testable import CmuxNextServer
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct AddDeviceCardPanelCacheTests {
    @Test func skipsRedundantPresentAndFitFrameWritesAndRepairsDrift() {
        _ = NSApplication.shared
        let services = AddDeviceServices(
            list: { nil },
            addComputer: { _, _ in },
            addByName: {},
            enterCode: {},
            copy: { _ in }
        )
        let model = AddDeviceModel(services: services)
        let panel = AddDeviceCardPanel(model: model)
        defer {
            panel.orderOut(nil)
            panel.close()
        }

        let targetA = NSRect(x: 200, y: 300, width: AddDeviceView.width, height: 260)
        panel.applyPresentFrame(targetA)
        #expect(panel.presentFrameWriteCount == 1)

        // Repeated present at the exact same frame skips setFrame.
        panel.applyPresentFrame(targetA)
        #expect(panel.presentFrameWriteCount == 1)

        // User drag (external frame drift) invalidates cache and restores placement.
        panel.setFrameOrigin(NSPoint(x: 240, y: 300))
        panel.applyPresentFrame(targetA)
        #expect(panel.presentFrameWriteCount == 2)

        // fit() with unchanged size is a no-op; a new height resizes once keeping top edge fixed.
        let topBefore = panel.frame.maxY
        panel.fit(targetA.size)
        #expect(panel.fitFrameWriteCount == 0)

        let taller = NSSize(width: AddDeviceView.width, height: 340)
        panel.fit(taller)
        #expect(panel.fitFrameWriteCount == 1)
        #expect(abs(panel.frame.maxY - topBefore) <= 1)

        panel.fit(taller)
        #expect(panel.fitFrameWriteCount == 1)
    }
}
