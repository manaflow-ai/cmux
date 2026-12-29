import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor
@Suite
struct AppWidgetGalleryViewCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func galleryCachesTitleHeightAndPreviewButtonCachesLayoutAndPressLayer() {
        let gallery = AppWidgetGalleryView(frame: NSRect(x: 0, y: 0, width: 320, height: 300))
        var titleMeasures = 0
        gallery.measureTitleHeight = { _ in
            titleMeasures += 1
            return 22
        }
        gallery.show([])
        gallery.show([])
        #expect(titleMeasures == 0)

        let client = AppsClient(transport: AppWidgetSidebarTests.Transport())
        let impl = AppImplementation(interface: AppImplementation.widget, export: "renderClock")
        let mount = AppMount(id: "m1", appID: "local/clock", implementation: impl, isPreview: true, surface: "sidebar", bundleDirectory: nil, client: client)
        let button = AppWidgetPreviewButton(preview: .init(size: .small, mount: mount), title: "Clock")
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        scope.root(button)

        button.frame = NSRect(x: 0, y: 0, width: 120, height: 120)
        button.layout()
        button.updateLayer()
        #expect(button.layoutApplyCount == 1)
        #expect(button.pressPaintCount == 1)

        button.layout()
        button.updateLayer()
        #expect(button.layoutApplyCount == 1)
        #expect(button.pressPaintCount == 1)

        button.frame = NSRect(x: 0, y: 0, width: 140, height: 140)
        button.layout()
        #expect(button.layoutApplyCount == 2)
    }
}
