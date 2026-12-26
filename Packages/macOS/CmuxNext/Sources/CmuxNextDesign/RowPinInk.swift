import AppKit
import CmuxNextIcons

/// How much of its image box a sidebar row's leading pin fills, at the side the row draws it. A small icon's soft edge
/// takes a larger share of its box, so measured at one fixed side a tab's x came out up to 2 pt larger than the row's.
@MainActor enum RowPinInk {
    /// ``share(at:)`` by side: a look has one or two.
    private static var shares: [CGFloat: CGFloat] = [:]

    /// The image side the row measures its pin at (`SidebarStyle.pinGlyphSide`): its title's icon size.
    static func side(tokens: DensityTokens, isActive: Bool) -> CGFloat {
        if ProcessInfo.processInfo.environment["PROBE_OLD"] == "1" { return 32 }
        guard isActive else {
            return .iconRowSize(forLabelPointSize: tokens.tokens["sidebarTitleSize"].map { CGFloat($0) } ?? CGFloat(tokens.bodySize))
        }
        let title = tokens.tokens["sidebarTitleSize"] != nil ? Typography.sidebarTitle.pointSize : Typography.body.pointSize
        return .iconRowSize(forLabelPointSize: title + DesignSettings.shared.sidebarSections.textSize.textStep)
    }

    /// Ink extent of `.statePinned` (`.solid`) as a share of its `side` pt image box, measured once per side with the
    /// alpha threshold (64/255) and aspect fit (`max(height, width / 1.25)`) of `SidebarGlyphInk` / `SidebarOpticalGlyph`.
    static func share(at side: CGFloat) -> CGFloat {
        if let kept = shares[side] { return kept }
        let measured = measure(side)
        shares[side] = measured
        return measured
    }

    private static func measure(_ probe: CGFloat) -> CGFloat {
        let scale: CGFloat = 4
        let pixels = Int((probe * scale).rounded(.up))
        let image = NSImage.icon(.statePinned, size: probe, style: .solid)
        guard pixels > 0,
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return 1 }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = context.data else { return 1 }
        let bytes = data.bindMemory(to: UInt8.self, capacity: pixels * pixels * 4)
        var minX = pixels, minY = pixels, maxX = -1, maxY = -1
        for y in 0..<pixels {
            for x in 0..<pixels where bytes[(y * pixels + x) * 4 + 3] >= 64 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return 1 }
        let inkW = CGFloat(maxX - minX + 1) / scale
        let inkH = CGFloat(maxY - minY + 1) / scale
        let fitted = max(inkH, inkW / 1.25)
        return fitted > 0 ? fitted / probe : 1
    }
}
