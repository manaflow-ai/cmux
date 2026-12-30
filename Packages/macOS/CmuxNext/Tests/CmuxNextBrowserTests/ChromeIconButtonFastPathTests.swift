import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextIcons
import Testing

@MainActor @Suite struct ChromeIconButtonFastPathTests {
    @Test func cachesIconsAcrossTogglesAndCachesFillStateWithDriftRestoration() throws {
        let button = ChromeIconButton(icon: .browserToolbarReload, label: "Reload", action: nil, target: nil, toolbar: true)
        button.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        button.layout()

        let reloadIcon = try #require(button.drawnGlyph)
        let reloadKey = try #require(button.appliedIconKey)
        #expect(reloadKey.icon == .browserToolbarReload)

        // Switching Reload -> Stop -> Reload reuses the cached NSImage instance.
        button.setIcon(.browserToolbarStop, label: "Stop")
        #expect(button.appliedIconKey?.icon == .browserToolbarStop)
        button.setIcon(.browserToolbarReload, label: "Reload")
        #expect(button.drawnGlyph === reloadIcon)

        let restingFill = try #require(button.appliedFillState)
        button.updateFill()
        #expect(button.appliedFillState == restingFill)

        // External layer drift is repaired on the next updateFill().
        button.layer?.backgroundColor = NSColor.systemRed.cgColor
        button.updateFill()
        #expect((button.layer?.backgroundColor?.alpha ?? 0) == 0)

        // Toggle on updates appliedFillState and alpha/fill cleanly.
        button.isOn = true
        let onFill = try #require(button.appliedFillState)
        #expect(onFill != restingFill)
        #expect(button.layer?.backgroundColor == onFill.fillColor)

        // Progress ring caches an immutable CGPath across progress ticks and hides when cleared.
        button.progress = 0.25
        let shapeLayers = (button.layer?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
        #expect(shapeLayers.count == 2)
        let firstPath = try #require(shapeLayers.last?.path)
        button.progress = 0.75
        #expect(shapeLayers.last?.path === firstPath)
        #expect(shapeLayers.first?.path === firstPath)
        #expect(shapeLayers.last?.strokeEnd == 0.75)
        button.progress = nil
        #expect(shapeLayers.allSatisfy { $0.isHidden })
    }
}
