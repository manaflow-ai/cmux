import AppKit

/// The AppKit spinning indicator's spokes, rendered once per pixel size by NSProgressIndicator itself
/// and used as an alpha mask, so the native style is pixel-identical to the control yet costs one
/// layer and runs its stepped rotation in the render server (no NSView, no timer, no idle wakeups).
@MainActor
enum NativeSpinnerImage {
    private static var cache: [Int: CGImage] = [:]
    private static let cacheLimit = SpinnerCore.constants.cacheLimit ?? 0
    /// Sizes AppKit drew nothing for, so a failure is not retried per layout.
    private static var failed: Set<Int> = []

    /// Spokes for a `side`-point square at `scale` (nil if AppKit drew nothing).
    static func image(side: CGFloat, scale: CGFloat) -> CGImage? {
        let reply = SpinnerCore.value(SpinnerFrameRequest(side: Double(side), scale: Double(scale)))
        guard let pixels = reply.pixels, let key = reply.nativeKey, let points = reply.nativePoints else { return nil }
        if let cached = cache[key] { return cached }
        if failed.contains(key) { return nil }
        let pointSize = CGFloat(points)
        let indicator = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: pointSize, height: pointSize))
        indicator.style = .spinning
        indicator.controlSize = .regular
        indicator.isIndeterminate = true
        indicator.isDisplayedWhenStopped = true
        indicator.appearance = NSAppearance(named: .aqua)
        // A windowless view caches at 1x; draw into a rep with the pixel
        // size explicitly so the mask is sharp on Retina.
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: pointSize, height: pointSize)
        indicator.cacheDisplay(in: indicator.bounds, to: rep)
        guard let image = rep.cgImage.flatMap(normalized) else {
            failed.insert(key)
            return nil
        }
        if cache.count > cacheLimit { cache.removeAll() }
        cache[key] = image
        return image
    }

    private static func normalized(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height)
        let count = width * height
        let mask = Array(UnsafeBufferPointer(start: bytes, count: count))
        guard let normalized = SpinnerCore.value(SpinnerFrameRequest(mask: mask, maskKind: .native)).mask,
              normalized.count == count else { return nil }
        for index in 0..<count { bytes[index] = normalized[index] }
        return context.makeImage()
    }
}
