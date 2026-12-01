import CoreVideo

/// Whether a decoded picture has content: the variance of its luma (Y plane), sampled on a grid.
/// A flat picture (black, one colour) reads 0; a desktop reads in the hundreds or more. The
/// zero-touch screen-share probe reads it from `cmux app mac-screens` (`luma_variance`), the
/// measure `cmux-rd view` reports for a Linux host.
nonisolated enum MacScreenFrameLuma {
    /// Grid points per side: 4096 samples, a few microseconds a frame.
    static let grid = 64

    /// The Y-plane variance of a bi-planar (NV12) or single-plane 8-bit buffer; nil when it has no
    /// readable plane.
    static func variance(of buffer: CVPixelBuffer) -> Double? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let planar = CVPixelBufferIsPlanar(buffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer),
              width > 0, height > 0 else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var samples: [UInt8] = []
        samples.reserveCapacity(grid * grid)
        let stepX = max(1, width / grid), stepY = max(1, height / grid)
        for y in Swift.stride(from: stepY / 2, to: height, by: stepY) {
            for x in Swift.stride(from: stepX / 2, to: width, by: stepX) { samples.append(bytes[y * stride + x]) }
        }
        return variance(samples)
    }

    /// Population variance of 8-bit samples (`cmux-rd view`'s `luma_variance`); 0 when empty.
    static func variance(_ samples: [UInt8]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum = 0.0, squares = 0.0
        for sample in samples {
            let value = Double(sample)
            sum += value
            squares += value * value
        }
        let count = Double(samples.count)
        return max(0, squares / count - (sum / count) * (sum / count))
    }
}
