import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor
struct TabSymbolCacheLayerContentsTests {
    @Test func layerContentsAndImageReuseCachedInstancesPerKey() throws {
        let cache = TabSymbolCache()
        let first = try #require(cache.layerContents(named: "globe", tint: .systemBlue, pointSize: 11, weight: .semibold, scale: 2))
        let second = try #require(cache.layerContents(named: "globe", tint: .systemBlue, pointSize: 11, weight: .semibold, scale: 2))
        #expect(ObjectIdentifier(first as AnyObject) == ObjectIdentifier(second as AnyObject))

        let differentWeight = try #require(cache.layerContents(named: "globe", tint: .systemBlue, pointSize: 11, weight: .regular, scale: 2))
        #expect(ObjectIdentifier(first as AnyObject) != ObjectIdentifier(differentWeight as AnyObject))

        let img1 = try #require(cache.image(named: "globe", tint: .systemBlue, pointSize: 11, size: 12, scale: 2))
        let img2 = try #require(cache.image(named: "globe", tint: .systemBlue, pointSize: 11, size: 12, scale: 2))
        #expect(img1 === img2)
    }
}
