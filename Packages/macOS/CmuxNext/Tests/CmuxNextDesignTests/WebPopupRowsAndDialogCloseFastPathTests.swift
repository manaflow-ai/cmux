import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct WebPopupRowsAndDialogCloseFastPathTests {
    @Test func webPopupRowsRebuildsSinglePassAndUpdatesHighlightInO1() throws {
        let rows = WebPopupRows(onPick: { _ in }, onHover: { _ in })
        rows.frame = NSRect(x: 0, y: 0, width: 220, height: 240)
        let items = [
            WebPopupHost.Item(id: "a", label: "Alpha", shortcut: nil, checked: false, disabled: false, separator: false),
            WebPopupHost.Item(id: "sep", label: "", shortcut: nil, checked: false, disabled: true, separator: true),
            WebPopupHost.Item(id: "b", label: "Beta", shortcut: nil, checked: false, disabled: false, separator: false),
        ]
        rows.update(items, highlighted: "a")
        #expect(rows.itemCount == 2)
        let rowA = try #require(rows.mounted[0]?.view as? PopupRowView)
        let rowB = try #require(rows.mounted[2]?.view as? PopupRowView)
        #expect(rowA.isHighlighted)
        #expect(!rowB.isHighlighted)

        rows.update(items, highlighted: "b")
        #expect(!rowA.isHighlighted)
        #expect(rowB.isHighlighted)
    }

    @Test func dialogCloseButtonCachesResolvedLayerState() throws {
        final class Target: NSObject { @objc func act() {} }
        let target = Target()
        let button = CmuxDialogHeaderCloseButton(target: target, action: #selector(Target.act))
        let rest = try #require(button.appliedLayerState)
        button.viewDidChangeEffectiveAppearance()
        #expect(button.appliedLayerState == rest)

        button.isHighlighted = true
        let pressed = try #require(button.appliedLayerState)
        #expect(pressed != rest)
        button.isHighlighted = true
        #expect(button.appliedLayerState == pressed)
    }
}
