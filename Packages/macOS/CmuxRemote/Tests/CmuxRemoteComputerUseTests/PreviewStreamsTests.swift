// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Testing
@testable import CmuxRemoteComputerUse

/// The live preview's frame math: the output keeps the window's shape, and a frame is cropped to the
/// window's content so no black space shows around a resized window.
@Suite struct PreviewStreamsTests {
    @Test func theOutputKeepsTheWindowsShapeAtMostTheLongSide() {
        let wide = WindowStream.outputSize(points: CGSize(width: 1200, height: 800), pointPixelScale: 2, longSide: 1600)
        #expect(wide.width == 1600 && wide.height == 1067)
        let tall = WindowStream.outputSize(points: CGSize(width: 230, height: 400), pointPixelScale: 2, longSide: 1600)
        #expect(tall.width == 460 && tall.height == 800, "a small window is never scaled up")
    }

    @Test func aFrameIsCroppedToTheWindowsContentInPixels() {
        let buffer = CGSize(width: 1600, height: 1067)
        // The window grew after the stream started: its content fills the top left half.
        let crop = WindowStream.contentPixels(contentRect: CGRect(x: 0, y: 0, width: 400, height: 260),
                                              scaleFactor: 2, buffer: buffer)
        #expect(crop == CGRect(x: 0, y: 0, width: 800, height: 520))
        // Content past the buffer is clamped; none at all is no crop.
        #expect(WindowStream.contentPixels(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600),
                                           scaleFactor: 2, buffer: buffer) == CGRect(origin: .zero, size: buffer))
        #expect(WindowStream.contentPixels(contentRect: .zero, scaleFactor: 2, buffer: buffer) == nil)
    }

    @Test func onlyAResizeOfMoreThanTwoPixelsRefits() {
        #expect(!WindowStream.needsRefit(current: (800, 520), wanted: (801, 522)))
        #expect(WindowStream.needsRefit(current: (800, 520), wanted: (1600, 1040)), "moved to a 2x display")
        #expect(WindowStream.needsRefit(current: (800, 520), wanted: (800, 300)))
    }
}
