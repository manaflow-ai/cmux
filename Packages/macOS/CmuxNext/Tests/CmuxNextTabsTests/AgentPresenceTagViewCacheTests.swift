import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct AgentPresenceTagViewCacheTests {
    @Test func cachesLabelMeasurementAndResolvedLayerState() {
        let tag = AgentPresenceTagView(frame: .zero)
        var labelMeasures = 0
        var layerUpdates = 0
        tag.measureLabelSize = { label in
            labelMeasures += 1
            return NSSize(width: ceil(label.naturalSize.width) + 1, height: ceil(label.intrinsicContentSize.height))
        }
        tag.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(tag)

        let editing = TabPresence(colorKey: "agent-1", summary: "Claude Code · Editing main.swift", drive: nil)
        tag.configure(editing)
        tag.place(in: NSRect(x: 0, y: 0, width: 600, height: 400), top: 0)
        tag.layout()
        #expect(labelMeasures == 1)

        tag.place(in: NSRect(x: 0, y: 0, width: 600, height: 400), top: 0)
        tag.layout()
        #expect(labelMeasures == 1)

        tag.updateLayer()
        let afterLight = layerUpdates
        tag.updateLayer()
        #expect(layerUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        tag.updateLayer()
        #expect(layerUpdates > afterLight)

        let afterDark = layerUpdates
        let browsing = TabPresence(colorKey: "agent-1", summary: "Claude Code · Browsing docs", drive: .browser)
        tag.configure(browsing)
        _ = tag.fittingSize(maxWidth: 400)
        #expect(labelMeasures == 2)
        tag.updateLayer()
        #expect(layerUpdates > afterDark)
    }
}
