@testable import CmuxNextHostedChief
import CoreGraphics
import Foundation
import ImageIO
@testable import CmuxNextHomeEngine
import Testing

@Suite struct HomeChiefComputerMachineScreenTests {
    @Test func theInlineFrameAndThePointerAreReadFromOneExecOutput() {
        let output = "frame:/9j/4AAQ\n{\n  \"x\": 120,\n  \"y\": 48\n}\n"
        #expect(HomeChiefComputerRoute.machineFrame(output) == "/9j/4AAQ")
        #expect(HomeChiefComputerRoute.machinePointer(output) == CGPoint(x: 120, y: 48))
    }

    @Test func anEmptyFrameLineFallsBackToTheFileRead() {
        let output = "frame:\n{\"x\": 1, \"y\": 2}\n"
        #expect(HomeChiefComputerRoute.machineFrame(output) == nil)
        #expect(HomeChiefComputerRoute.machinePointer(output) == CGPoint(x: 1, y: 2))
    }

    @Test func aFrameWithoutAPointerSaysNoPointer() {
        #expect(HomeChiefComputerRoute.machinePointer("frame:{abc\n") == nil)
    }

    /// The whole capture (split, base64, decode) is read off the main thread and brings back both.
    @Test func theCaptureDecodesTheFrameAndReadsThePointerOffTheMainThread() async throws {
        let png = try #require(Self.onePixelPNG())
        let output = "frame:\(png.base64EncodedString())\n{\"x\": 3, \"y\": 4}\n"
        let capture = await HomeChiefComputerRoute.machineCapture(output)
        #expect(capture.image?.width == 1)
        #expect(capture.pointer == CGPoint(x: 3, y: 4))
        let none = await HomeChiefComputerRoute.machineCapture("frame:\n")
        #expect(none.image == nil)
    }

    private static func onePixelPNG() -> Data? {
        guard let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
