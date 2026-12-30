import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@MainActor
struct DropOverlayPreviewRenderersCacheTests {
    private static func makeFrame(
        target: CGRect = CGRect(x: 0, y: 0, width: 240, height: 320),
        region: CGRect = CGRect(x: 0, y: 0, width: 480, height: 320),
        zone: DropOverlayZone = .left,
        cornerRadius: CGFloat = 10,
        label: String = "Split Left"
    ) -> DropOverlayFrame {
        DropOverlayFrame(
            target: target,
            region: region,
            zone: zone,
            bounds: region,
            cornerRadius: cornerRadius,
            label: label,
            showsLabel: true
        )
    }

    @Test func splitPreviewRendererCachesFrameAndTheme() throws {
        let renderer = SplitPreviewRenderer(material: .opaque)
        let scope = ThemeScope(level: .room)
        scope.root(renderer.view)
        let dark = ThemeInput(background: ThemeRGB(hex: 0x101418), foreground: ThemeRGB(hex: 0xE8ECEF))
        scope.setOverride(try #require(ThemeSpec("Split Dark")), input: dark, animated: false)

        let frame = Self.makeFrame()
        renderer.update(frame)
        #expect(renderer.frameApplyCount == 1)

        // Repeat frame with identical geometry hits cache.
        renderer.update(frame)
        #expect(renderer.frameApplyCount == 1)

        // Geometry change invalidates frame cache.
        renderer.update(Self.makeFrame(zone: .right, label: "Split Right"))
        #expect(renderer.frameApplyCount == 2)

        // Theme apply caches repeated calls under the same scope.
        renderer.applyTheme()
        #expect(renderer.themeApplyCount == 1)
        renderer.applyTheme()
        #expect(renderer.themeApplyCount == 1)

        // Clearing layer stroke forces re-apply.
        renderer.existing.strokeColor = nil
        renderer.applyTheme()
        #expect(renderer.themeApplyCount == 2)

        // Theme change invalidates cache.
        let light = ThemeInput(background: ThemeRGB(hex: 0xF4F6FA), foreground: ThemeRGB(hex: 0x182028))
        scope.setOverride(try #require(ThemeSpec("Split Light")), input: light, animated: false)
        renderer.applyTheme()
        #expect(renderer.themeApplyCount == 3)
    }

    @Test func tabGhostRendererCachesFrameAndTheme() throws {
        let renderer = TabGhostRenderer(material: .opaque)
        let scope = ThemeScope(level: .room)
        scope.root(renderer.view)
        let dark = ThemeInput(background: ThemeRGB(hex: 0x141820), foreground: ThemeRGB(hex: 0xF0F2F6))
        scope.setOverride(try #require(ThemeSpec("Ghost Dark")), input: dark, animated: false)

        let frame = Self.makeFrame(zone: .center, label: "Move Tab")
        renderer.update(frame)
        #expect(renderer.frameApplyCount == 1)

        // Repeat frame hits geometry cache.
        renderer.update(frame)
        #expect(renderer.frameApplyCount == 1)

        // Clearing tint path forces re-apply.
        renderer.tint.path = nil
        renderer.update(frame)
        #expect(renderer.frameApplyCount == 2)

        // Changing target invalidates geometry cache.
        renderer.update(Self.makeFrame(target: CGRect(x: 20, y: 10, width: 260, height: 300), zone: .center))
        #expect(renderer.frameApplyCount == 3)

        // Repeated theme applies hit cache until scope changes or fillColor clears.
        renderer.applyTheme()
        #expect(renderer.themeApplyCount == 1)
        renderer.applyTheme()
        #expect(renderer.themeApplyCount == 1)

        renderer.tint.fillColor = nil
        renderer.applyTheme()
        #expect(renderer.themeApplyCount == 2)

        let light = ThemeInput(background: ThemeRGB(hex: 0xF7F8FA), foreground: ThemeRGB(hex: 0x1B2028))
        scope.setOverride(try #require(ThemeSpec("Ghost Light")), input: light, animated: false)
        renderer.applyTheme()
        #expect(renderer.themeApplyCount == 3)
    }
}
