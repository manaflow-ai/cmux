import AppKit
@testable import CmuxNextTabs
import Testing

/// ``TabCountPillWidthCache`` and ``VerticalTabListView`` cache repeated CoreText width
/// measurements per `(text, font)` across layout and 120 Hz draw passes, invalidating on change.
@MainActor @Suite struct TabCountPillAndVerticalGroupCacheTests {
    @Test func tabCountPillWidthCacheReusesSlotAndLabelMeasurementsPerFont() {
        var cache = TabCountPillWidthCache()
        var measured: [String] = []
        cache.measureTextWidth = { text, font in
            measured.append("\(text)@\(Int(font.pointSize))")
            return CGFloat(text.count) * 7
        }

        let small = NSFont.systemFont(ofSize: 11)
        let large = NSFont.systemFont(ofSize: 14)

        let slot1 = cache.slotWidth(font: small)
        let slot2 = cache.slotWidth(font: small)
        let explicitCap = cache.width("99+", font: small)
        #expect(slot1 == slot2)
        #expect(slot1 == explicitCap)
        #expect(measured == ["99+@11"])

        _ = cache.width("4", font: small)
        _ = cache.width("4", font: small)
        _ = cache.slotWidth(font: large)
        #expect(measured == ["99+@11", "4@11", "99+@14"])
    }

    @Test func verticalTabListCachesGroupHeaderNameWidthAcrossRepaints() throws {
        let group = TabGroupItem(id: TabGroupID("g1"), name: "Agents", colorToken: .blue)
        let tab = TabItem(id: TabID("t1"), title: "One", groupID: group.id)
        let model = TabStripModel(tabs: [tab], groups: [group], selectedID: tab.id)
        let view = VerticalTabListView(model: model)
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 240)
        view.layoutSubtreeIfNeeded()

        var measured: [String] = []
        view.measureGroupNameWidth = { name, font in
            measured.append("\(name)@\(Int(font.pointSize))")
            return CGFloat(name.count) * 7
        }

        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 220, pixelsHigh: 240,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        for _ in 0 ..< 3 {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
        #expect(measured.count == 1)
        #expect(measured[0].hasPrefix("Agents@"))

        // Empty group names skip CoreText measurement completely.
        #expect(view.cachedGroupNameWidth("", font: NSFont.systemFont(ofSize: 13)) == 0)
        #expect(measured.count == 1)

        // Font change invalidates the cached measurement.
        let otherFont = NSFont.systemFont(ofSize: 19)
        _ = view.cachedGroupNameWidth("Agents", font: otherFont)
        _ = view.cachedGroupNameWidth("Agents", font: otherFont)
        #expect(measured.count == 2)
        #expect(measured[1] == "Agents@19")
    }
}
