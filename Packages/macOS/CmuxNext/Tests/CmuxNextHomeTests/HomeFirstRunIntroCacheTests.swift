import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeFirstRunIntroCacheTests {
    @Test func cachesWrappedHeightLayoutAndColors() {
        let intro = HomeFirstRunIntro(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        var heightMeasures = 0
        var colorApplies = 0
        var layoutPasses = 0

        intro.measureWrappedHeight = { label, width in
            heightMeasures += 1
            return ceil(label.size(forWidth: width).height)
        }
        intro.onApplyColors = { colorApplies += 1 }
        intro.onLayoutPass = { layoutPasses += 1 }

        intro.setText("Welcome to Chief.")
        let h1 = intro.height(for: 320)
        let h2 = intro.height(for: 320)
        #expect(h1 == h2)
        #expect(heightMeasures == 1)

        // Width change invalidates cached wrapped height.
        _ = intro.height(for: 240)
        #expect(heightMeasures == 2)

        // Layout caches identical bounds and scale.
        intro.layout()
        intro.layout()
        #expect(layoutPasses == 1)

        intro.applyScale(1.25)
        intro.layout()
        #expect(layoutPasses == 2)
        _ = intro.height(for: 240)
        #expect(heightMeasures == 3)

        // Colors cache identical resolved colors and invalidate on theme change.
        let lightText = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        let lightFill = NSColor(srgbRed: 0.93, green: 0.93, blue: 0.95, alpha: 1)
        let darkText = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1)
        let darkFill = NSColor(srgbRed: 0.18, green: 0.18, blue: 0.2, alpha: 1)

        intro.applyColors(text: lightText, fill: lightFill)
        intro.applyColors(text: lightText, fill: lightFill)
        #expect(colorApplies == 1)

        intro.applyColors(text: darkText, fill: darkFill)
        intro.applyColors(text: darkText, fill: darkFill)
        #expect(colorApplies == 2)
    }
}
