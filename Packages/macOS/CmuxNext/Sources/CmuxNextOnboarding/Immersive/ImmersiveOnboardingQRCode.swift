import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Generates a crisp dark-on-white scannable QR code PNG data URI for onboarding links (iOS App Store).
@MainActor
final class ImmersiveOnboardingQRCode {
    nonisolated static let mobileAppStoreURL = "https://apps.apple.com/us/app/cmux/id6783338052"

    nonisolated static func validatedURL(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return mobileAppStoreURL
        }
        return trimmed
    }

    private lazy var context = CIContext(options: [.useSoftwareRenderer: true])
    private nonisolated static let deviceGraySpace = CGColorSpaceCreateDeviceGray()
    private static let maxEntries = 32
    private var cache: [String: String] = [:]

    func dataURI(for payload: String) -> String? {
        if let cached = cache[payload] { return cached }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              // concurrency-allow: software-renderer CIContext on one onboarding QR code (at most ~180x180 modules); no GPU wait.
              let modules = context.createCGImage(output, from: output.extent) else { return nil }
        let quiet = 4
        let side = modules.width + quiet * 2
        guard let bitmap = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.deviceGraySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: side, height: side))
        bitmap.interpolationQuality = .none
        bitmap.draw(modules, in: CGRect(x: quiet, y: quiet, width: modules.width, height: modules.height))
        guard let image = bitmap.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
        let uri = "data:image/png;base64," + png.base64EncodedString()
        if cache.count >= Self.maxEntries { cache.removeAll(keepingCapacity: true) }
        cache[payload] = uri
        return uri
    }
}
