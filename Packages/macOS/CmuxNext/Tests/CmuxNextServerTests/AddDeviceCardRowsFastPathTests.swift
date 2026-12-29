import AppKit
@testable import CmuxNextServer
import Testing

@MainActor @Suite struct AddDeviceCardRowsFastPathTests {
    @Test func actionRowCachesResolvedLayerStateAndGuardsHighlight() throws {
        final class Target: NSObject { @objc func act() {} }
        let target = Target()
        let row = AddDeviceActionRow(title: "Other ways", accessibilityID: "addDevice.other", target: target, action: #selector(Target.act))
        let rowRest = try #require(row.appliedLayerState)
        row.viewDidChangeEffectiveAppearance()
        #expect(row.appliedLayerState == rowRest)

        row.isHighlighted = true
        let rowPressed = try #require(row.appliedLayerState)
        #expect(rowPressed != rowRest)
        row.isHighlighted = true
        #expect(row.appliedLayerState == rowPressed)
    }
}
