import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
@testable import CmuxNextMobileHost
import Testing

struct PairingQRCodeLazyContextTests {
    /// Reference eager renderer matching the previous `PairingQRCode` implementation.
    private struct EagerReferenceQRCode {
        private let context = CIContext(options: [.useSoftwareRenderer: true])

        func pngData(for payload: String, quiet: Int = 2) -> Data? {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(payload.utf8)
            filter.correctionLevel = "M"
            guard let output = filter.outputImage,
                  let modules = context.createCGImage(output, from: output.extent) else { return nil }
            let side = modules.width + quiet * 2
            guard let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return nil }
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(CGRect(x: 0, y: 0, width: side, height: side))
            bitmap.interpolationQuality = .none
            bitmap.draw(modules, in: CGRect(x: quiet, y: quiet, width: modules.width, height: modules.height))
            guard let image = bitmap.makeImage(),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
            return png
        }
    }

    @Test func initDoesNotMaterializeCIContextUntilFirstRender() throws {
        let qr = PairingQRCode()
        #expect(!qr.hasContext)

        let png = try #require(qr.pngData(for: "cmux://pair?code=ABC123"))
        #expect(qr.hasContext)
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        let dataURL = try #require(qr.pngDataURL(for: "cmux://pair?code=ABC123"))
        #expect(dataURL == "data:image/png;base64," + png.base64EncodedString())
    }

    @Test func lazyRendererMatchesEagerReferenceAcrossNormalAndAdversarialPayloads() {
        let lazy = PairingQRCode()
        let eager = EagerReferenceQRCode()
        let cases: [(String, Int)] = [
            ("cmux://pair?code=XYZ-789&host=example", 2),
            ("", 2),
            ("cmux://pair?name=日本語🚀&token=éàü", 0),
            (String(repeating: "A", count: 1_800), 4),
            (String(repeating: "Z", count: 10_000), 2),
        ]
        for (payload, quiet) in cases {
            let actual = lazy.pngData(for: payload, quiet: quiet)
            let expected = eager.pngData(for: payload, quiet: quiet)
            #expect(actual == expected, "mismatch for payload length \(payload.count), quiet \(quiet)")
        }
    }

    @Test func initCostBenchmarkBeforeVsAfter() {
        let iterations = 40
        let clock = ContinuousClock()

        let eagerStart = clock.now
        var eagerCount = 0
        for _ in 0..<iterations {
            let ref = EagerReferenceQRCode()
            eagerCount += Mirror(reflecting: ref).children.count
        }
        let eagerElapsed = eagerStart.duration(to: clock.now)

        let lazyStart = clock.now
        var lazyUninitialized = 0
        for _ in 0..<iterations {
            let qr = PairingQRCode()
            if !qr.hasContext { lazyUninitialized += 1 }
        }
        let lazyElapsed = lazyStart.duration(to: clock.now)

        let eagerMs = Double(eagerElapsed.components.seconds) * 1_000.0 + Double(eagerElapsed.components.attoseconds) / 1e15
        let lazyMs = Double(lazyElapsed.components.seconds) * 1_000.0 + Double(lazyElapsed.components.attoseconds) / 1e15
        let speedup = eagerMs / max(lazyMs, 1e-6)
        print(String(format: "BENCH PairingQRCode.init x%d: before=%.3fms after=%.4fms speedup=%.1fx", iterations, eagerMs, lazyMs, speedup))
        #expect(eagerCount == iterations)
        #expect(lazyUninitialized == iterations)
        #expect(lazyMs < eagerMs)
    }
}
