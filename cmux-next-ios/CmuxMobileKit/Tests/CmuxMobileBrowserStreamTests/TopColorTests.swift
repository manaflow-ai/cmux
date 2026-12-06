import CoreVideo
import Foundation
import Testing
@testable import CmuxMobileBrowserStream

/// The streamed page's top color (`BrowserVideoDecoder.topColor(of:)`): what fills the screen above
/// the page, under the toolbar, frame by frame.
@Suite struct TopColorTests {
    /// A 4:2:0 bi-planar video-range picture of one Y'CbCr color, with `marks` columns of the
    /// top rows in another (a logo or a word along the page's top).
    static func picture(y: UInt8, cb: UInt8, cr: UInt8, width: Int = 64, height: Int = 16,
                        marks: [Int] = [], markY: UInt8 = 235) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &created)
        let pixels = try #require(created)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)).assumingMemoryBound(to: UInt8.self)
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        for row in 0..<height {
            for x in 0..<width { luma[row * lumaRow + x] = row < 4 && marks.contains(x) ? markY : y }
        }
        let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(pixels, 1)).assumingMemoryBound(to: UInt8.self)
        let chromaRow = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
        for row in 0..<(height / 2) {
            for x in stride(from: 0, to: width, by: 2) {
                chroma[row * chromaRow + x] = cb
                chroma[row * chromaRow + x + 1] = cr
            }
        }
        return pixels
    }

    static func close(_ a: Double, _ b: Double, within: Double = 0.02) -> Bool { abs(a - b) <= within }

    @Test func videoRangeBlackWhiteAndGray() {
        let black = BrowserVideoDecoder.rgb(y: 16, cb: 128, cr: 128, bt601: false)
        #expect(black == .init(red: 0, green: 0, blue: 0))
        let white = BrowserVideoDecoder.rgb(y: 235, cb: 128, cr: 128, bt601: false)
        #expect(white == .init(red: 1, green: 1, blue: 1))
        let gray = BrowserVideoDecoder.rgb(y: 126, cb: 128, cr: 128, bt601: true)
        #expect(Self.close(gray.red, 0.502) && Self.close(gray.green, 0.502) && Self.close(gray.blue, 0.502))
    }

    /// BT.709 and BT.601 primaries: pure red and pure blue as encoders write them.
    @Test func primariesInBothMatrices() {
        let red709 = BrowserVideoDecoder.rgb(y: 63, cb: 102, cr: 240, bt601: false)
        #expect(Self.close(red709.red, 1) && Self.close(red709.green, 0) && Self.close(red709.blue, 0))
        let blue601 = BrowserVideoDecoder.rgb(y: 41, cb: 240, cr: 110, bt601: true)
        #expect(Self.close(blue601.red, 0) && Self.close(blue601.green, 0) && Self.close(blue601.blue, 1))
    }

    /// A page's top row with a few bright marks (a logo, a word) still reads as the page's color.
    @Test func theTopRowsMedianIgnoresMarks() throws {
        // BT.709 red, with two of the seven sample columns white.
        let pixels = try Self.picture(y: 63, cb: 102, cr: 240, marks: [8, 16])
        let color = try #require(BrowserVideoDecoder.topColor(of: pixels))
        #expect(Self.close(color.red, 1) && Self.close(color.green, 0) && Self.close(color.blue, 0))
    }

    /// The quantized key the toolbar listens on: the same for a one-step change, new for a new color.
    @Test func theKeyChangesOnlyForANewColor() {
        let a = BrowserVideoDecoder.TopColor(red: 0.5, green: 0.5, blue: 0.5)
        let b = BrowserVideoDecoder.TopColor(red: 0.505, green: 0.5, blue: 0.5)
        let c = BrowserVideoDecoder.TopColor(red: 0.9, green: 0.5, blue: 0.5)
        #expect(a.key == b.key)
        #expect(a.key != c.key)
    }

    /// A format the decoder does not make has no top color (the edge keeps its last one).
    @Test func otherFormatsHaveNone() throws {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 32, 8, kCVPixelFormatType_32BGRA, nil, &created)
        let pixels = try #require(created)
        #expect(BrowserVideoDecoder.topColor(of: pixels) == nil)
    }
}
