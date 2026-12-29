import AppKit
@testable import CmuxNextServer
import Testing

@MainActor @Suite struct AddDeviceCardRowsFastPathTests {
    @Test func cardRowAndBannerCacheResolvedLayerStates() throws {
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

        let card = AddDeviceActionCard(rows: [row], width: 280)
        let cardState = try #require(card.appliedLayerState)
        card.viewDidChangeBackingProperties()
        #expect(card.appliedLayerState == cardState)

        let banner = AddDeviceStatusBanner(text: "Connected", tone: .success, width: 280)
        let bannerState = try #require(banner.appliedLayerState)
        banner.viewDidChangeEffectiveAppearance()
        #expect(banner.appliedLayerState == bannerState)
    }
}
