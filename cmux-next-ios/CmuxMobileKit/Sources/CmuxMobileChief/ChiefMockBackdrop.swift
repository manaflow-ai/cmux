#if DEBUG
import CmuxConversationCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// DEBUG: a conversation background on the mock Chief's conversation, so a UI test can read
/// Chief's and New Message's message box over one. No Chief backend carries a background yet (the
/// details page hides Backgrounds), so this is the only way the phone shows one outside the
/// conversation simulator.
///
/// `-cmux-mobile-chief-backdrop SPEC`, where SPEC is a preset of the background picker
/// (`ConversationBackgroundLook.id`: `color.deepSea`, `aurora.green`, ...), a solid color or a
/// gradient as the picker's color well makes one (`#1C2A3A` or `#E8F3FF,#B9D8F5`), or a photo:
/// `photo-bright` or `photo-dark` (a picture drawn here, as a photo has: sky, clouds, a skyline,
/// grain), `sample-bright` or `sample-dark` (the brightest or darkest picture in the simulator's
/// own photo library, when it has one).
extension ChiefMockBackend {
    static let demoBackground: ConversationBackground? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-cmux-mobile-chief-backdrop"), flag + 1 < arguments.count else { return nil }
        return demoBackground(for: arguments[flag + 1])
    }()

    static func demoBackground(for spec: String) -> ConversationBackground? {
        if let look = ConversationBackgroundLook.named(spec) {
            return ConversationBackground(id: "demo:\(spec)", kind: look.kind, colors: look.colors, look: look.id,
                                          luminance: look.luminance)
        }
        if spec.hasPrefix("#") {
            let colors = spec.split(separator: ",").map(String.init)
            guard let luminance = ConversationBackground.luminance(colors: colors) else { return nil }
            return ConversationBackground(id: "demo:\(spec)", kind: .color, colors: colors, luminance: luminance)
        }
        let photo: (data: Data, width: Int, height: Int)?
        switch spec {
        case "photo-bright": photo = drawnPhoto(bright: true)
        case "photo-dark": photo = drawnPhoto(bright: false)
        case "sample-bright": photo = libraryPhoto(brightest: true)
        case "sample-dark": photo = libraryPhoto(brightest: false)
        default: photo = nil
        }
        guard let photo, let image = decodeImage(photo.data),
              let luminance = ConversationBackground.luminance(of: image) else { return nil }
        return ConversationBackground(id: "demo:\(spec)", kind: .photo,
                                      photo: ConversationBackground.Photo(url: nil, width: photo.width, height: photo.height,
                                                                                 localData: photo.data),
                                      luminance: luminance)
    }

    /// A photo-like picture, 900 x 1950 px: a daylight sky over a sea and a beach (`bright`), or a
    /// night skyline with lit windows. Seeded, so every run draws the same one.
    static func drawnPhoto(bright: Bool) -> (data: Data, width: Int, height: Int)? {
        let size = CGSize(width: 900, height: 1950)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cg = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                 space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        // Top-left origin, as the picture is laid out.
        cg.translateBy(x: 0, y: size.height)
        cg.scaleBy(x: 1, y: -1)
        var rng = BackdropRandom(seed: bright ? 7 : 11)
        func random(_ range: ClosedRange<CGFloat>) -> CGFloat { CGFloat.random(in: range, using: &rng) }
        func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
            CGColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                    blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
        }
        func vertical(_ stops: [(UInt32, CGFloat)], from top: CGFloat, to bottom: CGFloat) {
            guard let gradient = CGGradient(colorsSpace: space, colors: stops.map { color($0.0) } as CFArray,
                                            locations: stops.map { $0.1 }) else { return }
            cg.saveGState()
            cg.clip(to: CGRect(x: 0, y: top, width: size.width, height: bottom - top))
            cg.drawLinearGradient(gradient, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: bottom), options: [])
            cg.restoreGState()
        }
        func glow(_ center: CGPoint, _ radius: CGFloat, _ hex: UInt32, _ alpha: CGFloat) {
            guard let gradient = CGGradient(colorsSpace: space, colors: [color(hex, alpha), color(hex, 0)] as CFArray,
                                            locations: [0, 1]) else { return }
            cg.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        }
        if bright {
            // Sky, a hazy horizon, sea, then sand.
            vertical([(0x4A9EE0, 0), (0x8CC8F2, 0.55), (0xE6F3FB, 1)], from: 0, to: 1100)
            glow(CGPoint(x: 680, y: 330), 420, 0xFFF6D8, 0.9)
            for _ in 0..<14 {
                let center = CGPoint(x: random(-80...980), y: random(120...980))
                let width = random(160...420)
                for _ in 0..<5 {
                    glow(CGPoint(x: center.x + random(-width / 2...width / 2), y: center.y + random(-30...30)),
                         random(60...140), 0xFFFFFF, random(0.35...0.7))
                }
            }
            vertical([(0x2E86C1, 0), (0x5DB4DE, 0.6), (0x9AD5EC, 1)], from: 1100, to: 1420)
            vertical([(0xE3CFA0, 0), (0xF0E2BE, 0.5), (0xF7EEDB, 1)], from: 1420, to: size.height)
            for _ in 0..<40 {
                let y = random(1110...1410)
                cg.setFillColor(color(0xFFFFFF, random(0.2...0.5)))
                cg.fill(CGRect(x: random(0...880), y: y, width: random(20...90), height: 2))
            }
        } else {
            // A night sky with a moon, a skyline, lit windows and street light at the bottom.
            vertical([(0x02040C, 0), (0x0B1430, 0.6), (0x1E2850, 1)], from: 0, to: 1300)
            for _ in 0..<160 {
                cg.setFillColor(color(0xFFFFFF, random(0.3...0.9)))
                cg.fill(CGRect(x: random(0...900), y: random(0...1100), width: 2, height: 2))
            }
            glow(CGPoint(x: 220, y: 300), 200, 0xDCE6FF, 0.35)
            cg.setFillColor(color(0xEEF2FF))
            cg.fillEllipse(in: CGRect(x: 180, y: 260, width: 80, height: 80))
            var x: CGFloat = -20
            while x < size.width {
                let width = random(70...170)
                let top = random(820...1350)
                cg.setFillColor(color(0x070A14))
                cg.fill(CGRect(x: x, y: top, width: width, height: size.height - top))
                var y = top + 20
                while y < size.height - 30 {
                    var wx = x + 10
                    while wx < x + width - 16 {
                        if random(0...1) < 0.32 {
                            cg.setFillColor(color(random(0...1) < 0.7 ? 0xFFD27A : 0xBFD8FF, random(0.5...0.95)))
                            cg.fill(CGRect(x: wx, y: y, width: 9, height: 13))
                        }
                        wx += 18
                    }
                    y += 26
                }
                x += width + random(4...20)
            }
            glow(CGPoint(x: 450, y: 1950), 700, 0xFF9A3C, 0.25)
        }
        // Grain, as a camera's.
        for _ in 0..<9000 {
            cg.setFillColor(color(random(0...1) < 0.5 ? 0xFFFFFF : 0x000000, random(0.03...0.09)))
            cg.fill(CGRect(x: random(0...size.width), y: random(0...size.height), width: 2, height: 2))
        }
        guard let image = cg.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality as String: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data: data as Data, width: Int(size.width), height: Int(size.height))
    }

    /// The brightest (or darkest) picture of the simulator's photo library, read from its folder
    /// (the simulator does not keep an app to its container): nil on a device or an empty library.
    static func libraryPhoto(brightest: Bool) -> (data: Data, width: Int, height: Int)? {
        #if targetEnvironment(simulator)
        // The app's home is DEVICE/data/Containers/Data/Application/UUID; the library is DEVICE/data/Media/DCIM.
        let data = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = data.appendingPathComponent("Media/DCIM", isDirectory: true)
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return nil }
        var picked: (data: Data, width: Int, height: Int, luminance: Double)?
        for case let url as URL in files where ["jpg", "jpeg", "heic", "png"].contains(url.pathExtension.lowercased()) {
            guard let bytes = try? Data(contentsOf: url), let cg = decodeImage(bytes),
                  let luminance = ConversationBackground.luminance(of: cg) else { continue }
            if let current = picked, brightest ? luminance <= current.luminance : luminance >= current.luminance { continue }
            picked = (bytes, cg.width, cg.height, luminance)
        }
        return picked.map { (data: $0.data, width: $0.width, height: $0.height) }
        #else
        return nil
        #endif
    }

    /// The first image in `data` (JPEG, HEIC, PNG).
    static func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately as String: true] as CFDictionary)
    }
}

/// SplitMix64, so the drawn photo is the same on every run.
private struct BackdropRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
#endif
