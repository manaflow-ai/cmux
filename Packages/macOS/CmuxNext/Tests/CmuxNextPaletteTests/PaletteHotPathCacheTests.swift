import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

/// Caches per-view CoreText/CoreUI work on ``PaletteKeycapsView``, ``PaletteFooterView``, and ``PaletteSearchBar``.
@MainActor @Suite struct PaletteHotPathCacheTests {
    private final class Flag { var enabled = false }

    @Test func paletteKeycapsCachesGlyphInkAcrossRepeatedDrawsAndInvalidatesOnKeycapChange() {
        let view = PaletteKeycapsView(frame: NSRect(x: 0, y: 0, width: 140, height: 28))
        var measured: [String] = []
        view.measureGlyphInk = { text, font in
            measured.append("\(text)@\(Int(font.pointSize))")
            return CGRect(x: 0, y: 0, width: 8, height: 10)
        }
        view.keycaps = ["⌘", "K"]
        view.draw(view.bounds)
        view.draw(view.bounds)
        view.draw(view.bounds)
        #expect(measured.count == 2)

        view.keycaps = ["⌘", "J", "S"]
        view.draw(view.bounds)
        view.draw(view.bounds)
        #expect(measured.count > 2)
        let afterChord = measured.count
        view.draw(view.bounds)
        #expect(measured.count == afterChord)
    }

    @Test func paletteFooterCachesPageSymbolAndHintTextWithoutCachingNilMisses() {
        let footer = PaletteFooterView(frame: NSRect(x: 0, y: 0, width: 520, height: 42))
        var symbolLookups: [String] = []
        let allowSymbol = Flag()
        footer.resolvePageSymbol = { name, _ in
            symbolLookups.append(name)
            return allowSymbol.enabled ? NSImage(size: NSSize(width: 14, height: 14)) : nil
        }
        var hintBuilds = 0
        footer.buildHintText = { hints in
            hintBuilds += 1
            return PaletteFooterView.hintText(hints)
        }
        let hints = [PaletteFooterHint(prefix: "@", title: "Tabs"), PaletteFooterHint(prefix: "#", title: "Workspaces")]

        // Nil symbol miss is not cached.
        footer.update(pageTitle: "Search", pageSymbol: "magnifyingglass", primaryTitle: "Open", actionsEnabled: true, hints: hints)
        #expect(symbolLookups == ["magnifyingglass"])
        allowSymbol.enabled = true
        footer.update(pageTitle: "Search", pageSymbol: "magnifyingglass", primaryTitle: "Open", actionsEnabled: true, hints: hints)
        footer.update(pageTitle: "Search", pageSymbol: "magnifyingglass", primaryTitle: "Switch", actionsEnabled: true, hints: hints)
        #expect(symbolLookups == ["magnifyingglass", "magnifyingglass"])

        // Repeat layouts reuse cached hint attributed text.
        footer.layoutSubtreeIfNeeded()
        footer.needsLayout = true
        footer.layoutSubtreeIfNeeded()
        #expect(hintBuilds == 1)

        // Updating hints invalidates the cached hint text.
        footer.update(pageTitle: "Search", pageSymbol: "magnifyingglass", primaryTitle: "Switch", actionsEnabled: true,
                      hints: [PaletteFooterHint(prefix: "@", title: "Tabs")])
        footer.layoutSubtreeIfNeeded()
        #expect(hintBuilds == 2)
    }

    @Test func paletteSearchBarSkipsChromeRelayoutOnQueryOnlyUpdatesAndCachesPlaceholderFit() {
        let bar = PaletteSearchBar(frame: NSRect(x: 0, y: 0, width: 520, height: 58))
        var fitCalls = 0
        bar.fitPlaceholder = { text, width, attrs in
            fitCalls += 1
            return PaletteSearchBar.fitted(text, width: width, attributes: attrs)
        }
        bar.update(query: "", placeholder: "Search commands…", chips: [], rootTitle: "Root",
                   style: .token, keywordHint: nil, isLoading: false)
        bar.layoutSubtreeIfNeeded()
        #expect(!bar.needsLayout)
        let fitsAfterLayout = fitCalls

        // Query-only keystrokes skip chrome rebuild and relayout.
        bar.update(query: "t", placeholder: "Search commands…", chips: [], rootTitle: "Root",
                   style: .token, keywordHint: nil, isLoading: false)
        bar.update(query: "ta", placeholder: "Search commands…", chips: [], rootTitle: "Root",
                   style: .token, keywordHint: nil, isLoading: false)
        #expect(!bar.needsLayout)
        #expect(bar.field.stringValue == "ta")

        // Repeat appearance callback with unchanged resolved color hits placeholder cache.
        bar.viewDidChangeEffectiveAppearance()
        #expect(fitCalls == fitsAfterLayout)

        // Structural change (loading state) triggers relayout.
        bar.update(query: "ta", placeholder: "Search commands…", chips: [], rootTitle: "Root",
                   style: .token, keywordHint: nil, isLoading: true)
        #expect(bar.needsLayout)
    }
}
