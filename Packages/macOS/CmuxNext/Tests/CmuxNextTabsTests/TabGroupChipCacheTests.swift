import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

/// Caches rim `CGPath` and group chip icon rasters on ``TabGroupChipCell``.
@MainActor @Suite struct TabGroupChipCacheTests {
    private final class Flag { var enabled = false }

    private static func dummyImage() -> CGImage? {
        let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return ctx?.makeImage()
    }

    @Test func tabGroupChipCachesIconAcrossHoverAndRepeatUpdatesWithoutCachingNilMisses() {
        let group = TabGroupItem(id: TabGroupID("g1"), name: "Agents", colorToken: .blue, icon: .symbol("star"))
        let chip = TabGroupChipCell(group: group, memberCount: 2)
        var iconLookups = 0
        let allowIcon = Flag()
        chip.resolveGroupChipIcon = { _, _, _, _ in
            iconLookups += 1
            return allowIcon.enabled ? Self.dummyImage() : nil
        }

        // Nil miss is not cached; next update retries.
        chip.scale = 2
        #expect(iconLookups == 1)
        chip.updateColors(animated: false)
        #expect(iconLookups == 2)

        // Once resolved, repeat color updates with identical ink/size/scale hit cache.
        allowIcon.enabled = true
        chip.updateColors(animated: false)
        #expect(iconLookups == 3)
        chip.updateColors(animated: false)
        #expect(iconLookups == 3)

        // Changing backing scale invalidates cached icon raster.
        chip.scale = 1
        #expect(iconLookups == 4)

        // Repeat layoutLayers at same frame keeps valid rim path without crashing or clearing.
        chip.frame = CGRect(x: 0, y: 0, width: 96, height: 28)
        chip.layoutLayers()
        chip.layoutLayers()
        #expect(chip.pillFrame.width > 0)
    }
}
