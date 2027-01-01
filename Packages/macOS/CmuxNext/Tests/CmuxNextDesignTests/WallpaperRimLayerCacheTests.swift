import AppKit
@testable import CmuxNextDesign
import Testing

@Suite("WallpaperRimLayer cache")
@MainActor
struct WallpaperRimLayerCacheTests {
    @Test func skipsRedundantHiddenTransactionsOnRepeatedPlaceAndLightChange() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let rim = WallpaperRimLayer(host: host)
        var updates = 0
        rim.onApplyLayerUpdate = { updates += 1 }

        rim.place(CGRect(x: 0, y: 0, width: 300, height: 200), cornerRadius: 10, lineWidth: 1)
        rim.lightDidChange()
        rim.lightDidChange()
        #expect(updates == 0)
        #expect(rim.isHidden)

        rim.suppressed = true
        rim.lightDidChange()
        #expect(updates == 0)
    }
}
