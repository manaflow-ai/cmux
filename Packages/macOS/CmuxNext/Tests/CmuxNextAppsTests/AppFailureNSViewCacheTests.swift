import AppKit
import CmuxNextDesign
@testable import CmuxNextApps
import Testing

@MainActor @Suite struct AppFailureNSViewCacheTests {
    @Test func cachesWrappedMeasurementsShowWritesAndThemeResolution() {
        var copied: [String] = []
        let view = AppFailureNSView(copyText: { copied.append($0) })
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var measureCalls = 0
        var showWrites = 0
        var themeApplies = 0
        view.measureWrappedHeight = { label, width in
            measureCalls += 1
            return ceil(label.size(forWidth: width).height)
        }
        view.onShowWrite = { showWrites += 1 }
        view.onApplyTheme = { themeApplies += 1 }

        let failure = AppFailureCopy(reason: "init: SyntaxError: unexpected token at main.js:2:12")
        view.show(failure: failure)
        #expect(showWrites == 1)

        // Identical failure skips redundant writes.
        view.show(failure: failure)
        #expect(showWrites == 1)

        // Enabling onReload invalidates the show guard so Reload unhides cleanly.
        view.onReload = {}
        view.show(failure: failure)
        #expect(showWrites == 2)

        // height(width:) and layout() at the same width share cached wrapped measurements.
        let measuredHeight = view.height(width: 320)
        let afterHeightMeasures = measureCalls
        #expect(afterHeightMeasures >= 1)
        view.frame = NSRect(x: 0, y: 0, width: 320, height: measuredHeight)
        view.layout()
        #expect(measureCalls == afterHeightMeasures)

        // Resizing width invalidates cached wrapped heights.
        view.frame = NSRect(x: 0, y: 0, width: 220, height: measuredHeight)
        view.layout()
        #expect(measureCalls > afterHeightMeasures)

        // Theme apply caches resolved colors and invalidates across light -> dark.
        view.viewDidChangeEffectiveAppearance()
        let afterLightTheme = themeApplies
        #expect(afterLightTheme == 1)
        view.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == afterLightTheme)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == afterLightTheme + 1)
        view.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == afterLightTheme + 1)

        // Switching to disconnected and repeating skips redundant disconnected writes.
        view.show(disconnected: "Supervisor unreachable")
        #expect(showWrites == 3)
        view.show(disconnected: "Supervisor unreachable")
        #expect(showWrites == 3)
        #expect(copied.isEmpty)
    }
}
