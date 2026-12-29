import AppKit
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

@MainActor @Suite struct ChiefChipAndButtonsFastPathTests {
    @Test func teleportChipCachesLabelMeasurementShowStateLayerAndLayout() throws {
        let model = ChiefTeleportModel(showing: .thisMac, phase: .idle, destinations: [])
        let chip = ChiefTeleportChip(model: model, style: .plain)
        let firstShow = try #require(chip.appliedShowState)

        // Repeat show() with identical model state preserves appliedShowState.
        chip.show()
        #expect(chip.appliedShowState == firstShow)

        // Intrinsic size populates cachedLabelNaturalSize and layout() reuses it + caches LayoutKey.
        let size = chip.intrinsicContentSize
        let measured = try #require(chip.cachedLabelNaturalSize)
        chip.frame = NSRect(origin: .zero, size: size)
        chip.layoutSubtreeIfNeeded()
        let firstLayout = try #require(chip.cachedLayoutKey)
        #expect(firstLayout.labelSize == measured.size)

        // Repeat layout with unchanged bounds preserves LayoutKey; resize updates it.
        chip.needsLayout = true
        chip.layoutSubtreeIfNeeded()
        #expect(chip.cachedLayoutKey == firstLayout)
        chip.frame = NSRect(x: 0, y: 0, width: size.width + 24, height: size.height)
        chip.layoutSubtreeIfNeeded()
        #expect(chip.cachedLayoutKey?.boundsSize.width == size.width + 24)

        // updateLayer caches resolved CGColors; style switch updates ShowState and invalidates layout cache.
        chip.updateLayer()
        let firstLayer = try #require(chip.appliedLayerState)
        chip.updateLayer()
        #expect(chip.appliedLayerState == firstLayer)

        chip.style = .field
        #expect(chip.appliedShowState?.style == .field)
        #expect(chip.cachedLayoutKey == nil)
    }

    @Test func settingsTabsCloseActionAndFooterButtonsCacheLayerThemeStates() throws {
        _ = NSApplication.shared
        final class Target: NSObject { @objc func act() {} }
        let target = Target()
        let close = HomeChiefCardCloseButton(label: "Close", target: target, action: #selector(Target.act))
        let closeState = try #require(close.appliedThemeState)
        close.applyTheme()
        #expect(close.appliedThemeState == closeState)

        let tabs = HomeChiefSettingsTabs(segmented: true)
        let trackState = try #require(tabs.appliedTrackTheme)
        tabs.shown = HomeChiefProfileTab.allCases
        #expect(tabs.appliedTrackTheme == trackState)

        let primary = HomeChiefActionButton(title: "Start", primary: true)
        let primaryLayer = try #require(primary.appliedLayerState)
        primary.applyTheme()
        #expect(primary.appliedLayerState == primaryLayer)
        primary.isEnabled = false
        #expect(primary.appliedLayerState != primaryLayer)

        let quiet = HomeChiefQuietActionButton(title: "Pause")
        let quietLayer = try #require(quiet.appliedLayerState)
        quiet.applyTheme()
        #expect(quiet.appliedLayerState == quietLayer)

        let footerQuiet = HomeChiefFooterButton(title: "More settings…", card: false)
        let footerQuietLayer = try #require(footerQuiet.appliedLayerState)
        footerQuiet.applyTheme()
        #expect(footerQuiet.appliedLayerState == footerQuietLayer)

        let footerCard = HomeChiefFooterButton(title: "More settings…", card: true)
        let footerCardLayer = try #require(footerCard.appliedLayerState)
        #expect(footerCardLayer.borderColor != nil)
        footerCard.applyTheme()
        #expect(footerCard.appliedLayerState == footerCardLayer)
    }
}
