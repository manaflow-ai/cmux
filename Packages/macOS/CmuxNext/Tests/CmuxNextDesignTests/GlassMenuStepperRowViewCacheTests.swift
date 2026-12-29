import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct GlassMenuStepperRowViewCacheTests {
    @Test func skipsRedundantRefreshWritesAndCachesDividerLayerColors() {
        let dec = NSMenuItem(title: "Zoom Out", action: nil, keyEquivalent: "-")
        let inc = NSMenuItem(title: "Zoom In", action: nil, keyEquivalent: "=")
        let reset = NSMenuItem(title: "Actual Size", action: nil, keyEquivalent: "0")
        var percent = 100
        let item = GlassMenuStepperItem(title: "Zoom", decrement: dec, increment: inc, reset: reset) {
            "\(percent)%"
        }
        let row = GlassMenuStepperRowView(item, leading: nil, layout: .init())
        var refreshWrites = 0
        var dividerUpdates = 0
        row.onRefreshWrite = { refreshWrites += 1 }
        row.onDividerUpdateLayer = { dividerUpdates += 1 }

        row.refresh()
        row.refresh()
        #expect(refreshWrites == 0)

        percent = 125
        row.refresh()
        #expect(refreshWrites == 1)
        row.refresh()
        #expect(refreshWrites == 1)

        row.divider.appearance = NSAppearance(named: .aqua)
        row.divider.updateLayer()
        let afterAqua = dividerUpdates
        row.divider.updateLayer()
        #expect(dividerUpdates == afterAqua)

        row.divider.appearance = NSAppearance(named: .darkAqua)
        row.divider.updateLayer()
        #expect(dividerUpdates > afterAqua)
    }
}
