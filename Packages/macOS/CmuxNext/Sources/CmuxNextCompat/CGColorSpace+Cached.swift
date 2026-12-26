#if canImport(CoreGraphics)
public import CoreGraphics

public extension CGColorSpace {
    nonisolated static let cachedSRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    nonisolated static let cachedLinearSRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.linearSRGB) ?? cachedSRGB
    nonisolated static let cachedDeviceRGB: CGColorSpace = CGColorSpaceCreateDeviceRGB()
}
#endif
