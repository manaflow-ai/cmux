import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeFirstRunHeroCacheTests {
    @Test func cachesMonogramImageWrappedHeightsLayoutAndColors() {
        let hero = HomeFirstRunHero(frame: NSRect(x: 0, y: 0, width: 320, height: 220))
        var monogramRenders = 0
        var heightMeasures = 0
        var colorApplies = 0
        var layoutPasses = 0

        hero.renderMonogramImage = { monogram, side, light in
            monogramRenders += 1
            return monogram.image(side: side, light: light)
        }
        hero.measureWrappedHeight = { label, width in
            heightMeasures += 1
            return ceil(label.size(forWidth: width).height)
        }
        hero.onApplyColors = { colorApplies += 1 }
        hero.onLayoutPass = { layoutPasses += 1 }

        // Repeated setAvatar with identical monogram reuses cached bitmap.
        hero.setAvatar(picture: nil, text: nil, name: "Chief")
        hero.setAvatar(picture: nil, text: nil, name: "Chief")
        #expect(monogramRenders == 1)

        // height(for:) and layout() at the same width share cached wrapped measurements.
        _ = hero.height(for: 320)
        #expect(heightMeasures == 2)
        hero.layout()
        #expect(heightMeasures == 2)
        #expect(layoutPasses == 1)
        hero.layout()
        #expect(layoutPasses == 1)

        // applyScale invalidates monogram and wrapped heights cleanly.
        hero.applyScale(1.25)
        #expect(monogramRenders == 2)
        hero.layout()
        #expect(heightMeasures == 4)
        #expect(layoutPasses == 2)

        // applyColors caches resolved light -> dark transitions.
        let lightPrimary = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        let lightSecondary = NSColor(srgbRed: 0.4, green: 0.4, blue: 0.4, alpha: 1)
        let darkPrimary = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)
        let darkSecondary = NSColor(srgbRed: 0.6, green: 0.6, blue: 0.6, alpha: 1)

        hero.applyColors(primary: lightPrimary, secondary: lightSecondary)
        hero.applyColors(primary: lightPrimary, secondary: lightSecondary)
        #expect(colorApplies == 1)

        hero.applyColors(primary: darkPrimary, secondary: darkSecondary)
        hero.applyColors(primary: darkPrimary, secondary: darkSecondary)
        #expect(colorApplies == 2)
    }
}
