@testable import CmuxNextMacScreen
import CoreVideo
import Testing

// `luma_variance` in `cmux app mac-screens`: whether the decoded picture has content. The zero-touch
// screen-share probe reads a Cloud hub share ok only on a picture that is not flat.

private func nv12(width: Int, height: Int, luma: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &made)
    let buffer = try #require(status == kCVReturnSuccess ? made : nil)
    CVPixelBufferLockBaseAddress(buffer, [])
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
    for y in 0 ..< height { for x in 0 ..< width { base[y * stride + x] = luma(x, y) } }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
}

struct MacScreenFrameLumaTests {
    @Test func aFlatPictureReadsZero() throws {
        let black = try nv12(width: 320, height: 180) { _, _ in 16 }
        #expect(MacScreenFrameLuma.variance(of: black) == 0)
    }

    @Test func aPictureWithContentReadsAboveZero() throws {
        // Half dark, half light: variance (235 - 16)^2 / 4 on an even split.
        let split = try nv12(width: 320, height: 180) { x, _ in x < 160 ? 16 : 235 }
        let variance = try #require(MacScreenFrameLuma.variance(of: split))
        #expect(abs(variance - 11_990.25) < 1)
    }

    @Test func varianceMatchesCmuxRdView() {
        #expect(MacScreenFrameLuma.variance([]) == 0)
        #expect(MacScreenFrameLuma.variance([0, 255]) == 16_256.25)
    }

    @Test func theCounterSamplesTheFirstFrameThenEvery30th() {
        let counter = MacScreenFrameCounter()
        var sampled: [Int] = []
        for index in 0 ..< 61 {
            if counter.wantsLuma {
                sampled.append(index)
                counter.sampledLuma(Double(index == 0 ? 0 : 500))
            }
            _ = counter.tick(frame: UInt32(index + 1))
        }
        #expect(sampled == [0, 30, 60])
        #expect(counter.timings.firstLumaVariance == 0 && counter.timings.lumaVariance == 500)
    }
}
