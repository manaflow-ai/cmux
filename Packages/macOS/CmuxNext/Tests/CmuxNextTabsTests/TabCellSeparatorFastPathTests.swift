import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor
@Suite struct TabCellSeparatorFastPathTests {
    @Test func separatorLayerDisablesImplicitActionsAndGuardsState() {
        let cell = TabCell(item: TabItem(id: TabID("sep-1"), title: "Separator"))
        #expect(cell.separatorLayer.actions != nil)
        #expect(!cell.showsSeparator)

        cell.showsSeparator = true
        #expect(cell.showsSeparator)
        cell.showsSeparator = true
        #expect(cell.showsSeparator)

        let slot = CGRect(x: 0, y: 0, width: 160, height: 32)
        let pill = CGRect(x: 2, y: 2, width: 152, height: 28)
        cell.layoutSeparator(slot: slot, pill: pill)
        let firstFrame = cell.separatorLayer.frame
        cell.layoutSeparator(slot: slot, pill: pill)
        #expect(cell.separatorLayer.frame == firstFrame)

        cell.applySeparatorColor()
        let firstColor = cell.separatorLayer.backgroundColor
        cell.applySeparatorColor()
        #expect(cell.separatorLayer.backgroundColor == firstColor)
    }
}
