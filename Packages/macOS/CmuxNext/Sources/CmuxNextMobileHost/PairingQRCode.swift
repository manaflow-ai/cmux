import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
public import Foundation

/// The Pair Another Machine card's QR code: CoreImage's `CIQRCodeGenerator`, one
/// pixel per module, dark on white with a quiet zone, as a PNG data URL the
/// page scales up without smoothing (`image-rendering: pixelated`). Dark on
/// white whatever the theme, so every camera reads it.
///
/// The software `CIContext` is created lazily on the first render rather than in
/// `init()`, so constructing a `PairingQRCode` at launch never pays CoreImage
/// context initialization synchronously on the main actor when no QR is shown.
public struct PairingQRCode {
    private final class LazyContext {
        private var value: CIContext?
        var isInitialized: Bool { value != nil }

        func get() -> CIContext {
            if let value { return value }
            let created = CIContext(options: [.useSoftwareRenderer: true])
            value = created
            return created
        }
    }

    private nonisolated static let deviceGraySpace = CGColorSpaceCreateDeviceGray()
    private let context = LazyContext()
    var hasContext: Bool { context.isInitialized }

    public init() {}

    /// `data:image/png;base64,…` for `payload`, or nil when it cannot be encoded.
    public func pngDataURL(for payload: String, quiet: Int = 2) -> String? {
        pngData(for: payload, quiet: quiet).map { "data:image/png;base64," + $0.base64EncodedString() }
    }

    /// The QR of `payload` as PNG data, one pixel per module with a `quiet` zone, or nil when it cannot be encoded.
    public func pngData(for payload: String, quiet: Int = 2) -> Data? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              // concurrency-allow: software-renderer CIContext on one pairing QR code (at most ~180x180 modules); no GPU wait.
              let modules = context.get().createCGImage(output, from: output.extent) else { return nil }
        let side = modules.width + quiet * 2
        guard let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: Self.deviceGraySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue)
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
