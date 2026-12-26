#if canImport(CoreGraphics)
import CmuxNextCompat
import CoreGraphics
import Testing

@Suite struct CGColorSpaceCachedTests {
    @Test func cachedColorSpacesMatchSystemNamesAndReuseInstances() {
        #expect(CGColorSpace.cachedSRGB.name == CGColorSpace.sRGB)
        #expect(CGColorSpace.cachedLinearSRGB.name == CGColorSpace.linearSRGB)
        #expect(CGColorSpace.cachedDeviceRGB.model == .rgb)
        #expect(CGColorSpace.cachedSRGB === CGColorSpace.cachedSRGB)
        #expect(CGColorSpace.cachedLinearSRGB === CGColorSpace.cachedLinearSRGB)
        #expect(CGColorSpace.cachedDeviceRGB === CGColorSpace.cachedDeviceRGB)
    }
}
#endif
