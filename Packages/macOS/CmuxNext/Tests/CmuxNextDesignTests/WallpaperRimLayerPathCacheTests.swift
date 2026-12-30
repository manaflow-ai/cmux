import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct WallpaperRimLayerPathCacheTests {
    @Test func placeSkipsDuplicateGeometryWithoutThrowingOrCachingStaleState() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        host.wantsLayer = true
        let rim = WallpaperRimLayer(host: host)
        host.layer?.addSublayer(rim)
        let rect = CGRect(x: 0, y: 0, width: 200, height: 120)
        rim.place(rect, cornerRadius: 10, lineWidth: 1)
        #expect(rim.isHidden)
        rim.place(rect, cornerRadius: 10, lineWidth: 1)
        #expect(rim.isHidden)
    }
}
