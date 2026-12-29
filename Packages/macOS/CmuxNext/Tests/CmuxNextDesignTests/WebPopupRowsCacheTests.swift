import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite
struct WebPopupRowsCacheTests {
    @Test func realizeVisibleRowsSkipsUnchangedViewportBand() {
        let rows = WebPopupRows(onPick: { _ in }, onHover: { _ in })
        let items = (0..<20).map {
            WebPopupHost.Item(id: "item-\($0)", label: "Row \($0)", shortcut: nil, checked: false, disabled: false, separator: false)
        }
        rows.frame = NSRect(x: 0, y: 0, width: 220, height: 240)
        rows.update(items, highlighted: "item-0")
        let initialRealizes = rows.realizeApplyCount
        #expect(initialRealizes >= 1)

        rows.viewportDidChange()
        rows.viewportDidChange()
        rows.layout()
        #expect(rows.realizeApplyCount == initialRealizes)

        rows.update(items, highlighted: "item-0")
        #expect(rows.realizeApplyCount == initialRealizes)
    }
}
