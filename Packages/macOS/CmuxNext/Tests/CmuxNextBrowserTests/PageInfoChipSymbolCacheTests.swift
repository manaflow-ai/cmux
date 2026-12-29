import AppKit
@testable import CmuxNextBrowser
import Testing

/// Caches per-chip symbol images on ``PageInfoChipButton`` across favicon previews and narrow collapses.
@MainActor @Suite struct PageInfoChipSymbolCacheTests {
    @Test func pageInfoChipCachesSymbolsAcrossPreviewFaviconToggleAndCollapse() {
        let chip = PageInfoChipButton(frame: NSRect(x: 0, y: 0, width: 32, height: 24))
        var lookups: [String] = []
        chip.resolveSymbol = { symbol, side in
            lookups.append("\(symbol)@\(Int(side))")
            return NSImage(size: NSSize(width: side, height: side))
        }

        chip.indicator = PageInfoIndicator(symbol: "globe", isTriggerable: false)
        #expect(lookups.count == 1)

        // Previewing a favicon and clearing it reuses the cached globe symbol.
        chip.previewFavicon = NSImage(size: NSSize(width: 16, height: 16))
        chip.previewFavicon = nil
        chip.previewFavicon = NSImage(size: NSSize(width: 16, height: 16))
        chip.previewFavicon = nil
        #expect(lookups.count == 1)

        // Toggling narrow label collapse reuses the cached symbol.
        chip.collapsesLabel = true
        chip.collapsesLabel = false
        #expect(lookups.count == 1)

        // Switching indicator symbol resolves and caches the new symbol once.
        chip.indicator = PageInfoIndicator(symbol: "lock", isTriggerable: true)
        #expect(lookups.count == 2)
        chip.collapsesLabel = true
        #expect(lookups.count == 2)
    }
}
