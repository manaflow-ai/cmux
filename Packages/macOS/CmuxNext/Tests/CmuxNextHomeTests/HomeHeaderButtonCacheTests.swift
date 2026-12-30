import AppKit
import os
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor
@Suite struct HomeHeaderButtonCacheTests {
    @Test func headerButtonCachesCentredSymbolSpecAcrossAppearanceFlipsAndSkipsRedundantRenders() throws {
        _ = NSApplication.shared
        let button = HomeHeaderButton(
            symbol: "line.3.horizontal.decrease.circle",
            onSymbol: "line.3.horizontal.decrease.circle.fill",
            label: "Unread",
            identifier: "test.header.filter"
        )
        button.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        button.appearance = NSAppearance(named: .aqua)

        var specComputes = 0
        button.resolveCentredSpec = { name, size in
            specComputes += 1
            return HomeHeaderButton.makeCentredSpec(name, size: size)
        }
        var renderCalls = 0
        button.onRenderSymbol = { renderCalls += 1 }

        // Force first render under our hooks with a new fixed size.
        button.fixedGlyphSize = 15
        #expect(specComputes == 1)
        #expect(renderCalls == 1)
        let lightImage = try #require(button.image)

        // Repeat layout/appearance/window passes at unchanged appearance skip rendering.
        button.layout()
        button.viewDidChangeEffectiveAppearance()
        button.viewDidMoveToWindow()
        #expect(specComputes == 1)
        #expect(renderCalls == 1)

        // Appearance flip produces a fresh NSImage instance (PR #24199 redraw guarantee) while hitting CentredSpec cache.
        button.appearance = NSAppearance(named: .darkAqua)
        button.viewDidChangeEffectiveAppearance()
        #expect(renderCalls == 2)
        #expect(specComputes == 1)
        let darkImage = try #require(button.image)
        #expect(darkImage !== lightImage)

        // Toggling on computes the onSymbol spec once; toggling back hits the cached off-symbol spec.
        button.isOn = true
        #expect(specComputes == 2)
        button.isOn = false
        #expect(specComputes == 2)
    }

    @Test func layoutGuardsCornerRadiusWritesAcrossRepeatedBounds() throws {
        _ = NSApplication.shared
        let button = HomeHeaderButton(
            symbol: "line.3.horizontal.decrease.circle",
            onSymbol: "line.3.horizontal.decrease.circle.fill",
            label: "Unread",
            identifier: "test.header.cornerRadius"
        )
        let layer = try #require(button.layer)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let observation = layer.observe(\.cornerRadius, options: [.new]) { _, _ in
            writes.withLock { $0 += 1 }
        }
        defer { observation.invalidate() }

        button.frame = NSRect(x: 0, y: 0, width: 40, height: 32)
        button.layout()
        #expect(writes.withLock { $0 } == 1)

        button.layout()
        button.layout()
        #expect(writes.withLock { $0 } == 1, "unchanged bounds skip redundant CALayer.cornerRadius writes")

        button.frame = NSRect(x: 0, y: 0, width: 40, height: 10)
        button.layout()
        #expect(writes.withLock { $0 } == 2, "resized bounds update CALayer.cornerRadius")
    }
}
