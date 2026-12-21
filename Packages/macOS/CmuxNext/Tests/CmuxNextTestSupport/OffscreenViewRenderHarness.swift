public import AppKit
public import CoreGraphics
public import Foundation
import QuartzCore
public import SwiftUI

/// Appearance mode for offscreen 2x Retina rendering.
public enum OffscreenAppearance: String, CaseIterable, Sendable, Codable {
    case light
    case dark

    public var appearanceName: NSAppearance.Name {
        switch self {
        case .light: .aqua
        case .dark: .darkAqua
        }
    }

    /// Neutral surface color suitable for compositing translucent chrome and materials offscreen.
    public var defaultBackdrop: NSColor {
        switch self {
        case .light: NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1)
        case .dark: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        }
    }
}

/// Errors surfaced by ``OffscreenViewRenderHarness``.
public enum OffscreenRenderError: Error, LocalizedError, Sendable {
    case invalidSize(CGSize, scale: CGFloat)
    case bitmapAllocationFailed(width: Int, height: Int)
    case cgImageUnavailable
    case pngEncodingFailed
    case dimensionMismatch(before: CGSize, after: CGSize)

    public var errorDescription: String? {
        switch self {
        case .invalidSize(let size, let scale): "Invalid render size \(size) at scale \(scale)"
        case .bitmapAllocationFailed(let width, let height): "Failed to allocate \(width)x\(height) RGBA bitmap"
        case .cgImageUnavailable: "Unable to extract CGImage from rendered bitmap"
        case .pngEncodingFailed: "Failed to encode rendered bitmap as PNG"
        case .dimensionMismatch(let before, let after): "Bitmap pixel dimensions differ: before=\(before) after=\(after)"
        }
    }
}

/// Pixel-space rectangle in top-left image coordinates.
public struct OffscreenPixelRect: Equatable, Sendable, Codable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Int { x }
    public var maxX: Int { x + width }
    public var minY: Int { y }
    public var maxY: Int { y + height }

    public func inPoints(scale: CGFloat) -> CGRect {
        let factor = max(scale, 1)
        return CGRect(x: CGFloat(x) / factor, y: CGFloat(y) / factor,
                      width: CGFloat(width) / factor, height: CGFloat(height) / factor)
    }
}

/// A 2x (or custom-scale) offscreen rasterization of an AppKit or SwiftUI view.
public struct OffscreenRenderedImage {
    public let bitmap: NSBitmapImageRep
    public let pointSize: CGSize
    public let scale: CGFloat
    public let appearance: OffscreenAppearance

    public init(bitmap: NSBitmapImageRep, pointSize: CGSize, scale: CGFloat, appearance: OffscreenAppearance) {
        self.bitmap = bitmap
        self.pointSize = pointSize
        self.scale = scale
        self.appearance = appearance
    }

    public var pixelsWide: Int { bitmap.pixelsWide }
    public var pixelsHigh: Int { bitmap.pixelsHigh }

    public func pngData() throws -> Data {
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw OffscreenRenderError.pngEncodingFailed
        }
        return data
    }

    /// Canonical sRGB 8-bit premultiplied RGBA bytes in top-down row order (`(y * pixelsWide + x) * 4`).
    public func rgbaBytes() throws -> [UInt8] {
        try OffscreenViewRenderHarness.rgbaBytes(of: bitmap)
    }
}

/// Pixel-level diff result between two equal-sized bitmaps.
public struct OffscreenPixelDiff: Equatable, Sendable, Codable {
    public let totalPixels: Int
    public let changedPixels: Int
    public let ratio: Double
    public let maxChannelDelta: UInt8
    public let changedBoundsPixels: OffscreenPixelRect?

    public init(totalPixels: Int, changedPixels: Int, ratio: Double, maxChannelDelta: UInt8,
                changedBoundsPixels: OffscreenPixelRect?) {
        self.totalPixels = totalPixels
        self.changedPixels = changedPixels
        self.ratio = ratio
        self.maxChannelDelta = maxChannelDelta
        self.changedBoundsPixels = changedBoundsPixels
    }

    public func changedBoundsPoints(scale: CGFloat) -> CGRect? {
        changedBoundsPixels?.inPoints(scale: scale)
    }
}

/// Non-empty ink coverage metrics for a rendered image or sub-rect.
public struct OffscreenInkMetrics: Equatable, Sendable, Codable {
    public let totalPixels: Int
    public let nonEmptyPixelCount: Int
    public let inkRatio: Double
    public let inkBoundsPixels: OffscreenPixelRect?

    public init(totalPixels: Int, nonEmptyPixelCount: Int, inkRatio: Double, inkBoundsPixels: OffscreenPixelRect?) {
        self.totalPixels = totalPixels
        self.nonEmptyPixelCount = nonEmptyPixelCount
        self.inkRatio = inkRatio
        self.inkBoundsPixels = inkBoundsPixels
    }

    public func inkBoundsPoints(scale: CGFloat) -> CGRect? {
        inkBoundsPixels?.inPoints(scale: scale)
    }
}

/// Exact geometry drift between two frames in points.
public struct OffscreenFrameDrift: Equatable, Sendable, Codable {
    public let dx: CGFloat
    public let dy: CGFloat
    public let dw: CGFloat
    public let dh: CGFloat

    public init(dx: CGFloat, dy: CGFloat, dw: CGFloat, dh: CGFloat) {
        self.dx = dx
        self.dy = dy
        self.dw = dw
        self.dh = dh
    }

    public var maxShift: CGFloat { max(max(dx, dy), max(dw, dh)) }
}

private final class OffscreenBackingWindow: NSWindow {
    private let configuredScale: CGFloat

    init(size: CGSize, scale: CGFloat, appearance: OffscreenAppearance) {
        self.configuredScale = max(scale, 1)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        self.appearance = NSAppearance(named: appearance.appearanceName)
        orderOut(nil)
    }

    override var backingScaleFactor: CGFloat { configuredScale }
}

private final class OffscreenStageContainer: NSView {
    private let backdropColor: NSColor?

    init(frame: NSRect, backdrop: NSColor?, appearance: NSAppearance?) {
        self.backdropColor = backdrop
        super.init(frame: frame)
        self.appearance = appearance
        wantsLayer = true
        layer?.masksToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let backdropColor else { return }
        backdropColor.setFill()
        dirtyRect.fill()
    }
}

/// Live offscreen 2x Retina window hosting an AppKit or SwiftUI view across state transitions.
@MainActor
public final class OffscreenStage {
    private let window: OffscreenBackingWindow
    private let container: OffscreenStageContainer
    public let view: NSView
    public let pointSize: CGSize
    public let scale: CGFloat
    public let appearance: OffscreenAppearance
    private var closed = false

    init(view: NSView, size: CGSize, appearance: OffscreenAppearance, scale: CGFloat, backdrop: NSColor?) {
        _ = NSApplication.shared
        self.view = view
        self.pointSize = size
        self.scale = scale
        self.appearance = appearance
        self.window = OffscreenBackingWindow(size: size, scale: scale, appearance: appearance)
        let resolvedAppearance = NSAppearance(named: appearance.appearanceName)
        self.container = OffscreenStageContainer(frame: NSRect(origin: .zero, size: size),
                                                 backdrop: backdrop, appearance: resolvedAppearance)
        view.appearance = resolvedAppearance
        view.frame = NSRect(origin: .zero, size: size)
        container.addSubview(view)
        window.contentView = container
        layoutAndFlush(settlePasses: 1)
    }

    public func layoutAndFlush(settlePasses: Int = 1) {
        let passes = max(settlePasses, 1)
        for index in 0 ..< passes {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            container.layoutSubtreeIfNeeded()
            view.layoutSubtreeIfNeeded()
            window.layoutIfNeeded()
            container.displayIfNeeded()
            view.displayIfNeeded()
            CATransaction.commit()
            CATransaction.flush()
            if index + 1 < passes {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.004))
            }
        }
    }

    public func capture(settlePasses: Int = 1) throws -> OffscreenRenderedImage {
        layoutAndFlush(settlePasses: settlePasses)
        let widthPx = Int((pointSize.width * scale).rounded())
        let heightPx = Int((pointSize.height * scale).rounded())
        guard widthPx > 0, heightPx > 0 else {
            throw OffscreenRenderError.invalidSize(pointSize, scale: scale)
        }
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: widthPx, pixelsHigh: heightPx,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else {
            throw OffscreenRenderError.bitmapAllocationFailed(width: widthPx, height: heightPx)
        }
        rep.size = pointSize
        container.cacheDisplay(in: container.bounds, to: rep)
        return OffscreenRenderedImage(bitmap: rep, pointSize: pointSize, scale: scale, appearance: appearance)
    }

    public func close() {
        guard !closed else { return }
        closed = true
        view.removeFromSuperview()
        window.contentView = nil
        window.closeAfterTest()
    }
}

/// Tier 1 offscreen 2x Retina view rasterizer + deterministic bitmap/geometry proof primitives.
@MainActor
public enum OffscreenViewRenderHarness {
    /// Hosts `view` in an offscreen `scale`x window for multi-state captures, guaranteeing window cleanup.
    public static func withStage<V: NSView, R>(
        view: V,
        size: CGSize,
        appearance: OffscreenAppearance,
        scale: CGFloat = 2,
        backdrop: NSColor? = nil,
        body: (OffscreenStage, V) throws -> R
    ) throws -> R {
        guard size.width > 0, size.height > 0, scale > 0 else {
            throw OffscreenRenderError.invalidSize(size, scale: scale)
        }
        let stage = OffscreenStage(view: view, size: size, appearance: appearance, scale: scale, backdrop: backdrop)
        defer { stage.close() }
        return try body(stage, view)
    }

    /// Rasterizes an AppKit `NSView` offscreen at exact point `size` and `scale` (default 2x Retina).
    public static func render(
        _ view: NSView,
        size: CGSize,
        appearance: OffscreenAppearance,
        scale: CGFloat = 2,
        backdrop: NSColor? = nil,
        settlePasses: Int = 1
    ) throws -> OffscreenRenderedImage {
        try withStage(view: view, size: size, appearance: appearance, scale: scale, backdrop: backdrop) { stage, _ in
            try stage.capture(settlePasses: settlePasses)
        }
    }

    /// Rasterizes a SwiftUI `View` via `NSHostingView` offscreen at exact point `size` and `scale` (default 2x Retina).
    public static func render<V: View>(
        _ swiftUIView: V,
        size: CGSize,
        appearance: OffscreenAppearance,
        scale: CGFloat = 2,
        backdrop: NSColor? = nil,
        settlePasses: Int = 2
    ) throws -> OffscreenRenderedImage {
        let colorScheme: ColorScheme = appearance == .dark ? .dark : .light
        let wrapped = swiftUIView
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, colorScheme)
        let host = NSHostingView(rootView: wrapped)
        return try render(host, size: size, appearance: appearance, scale: scale,
                          backdrop: backdrop, settlePasses: settlePasses)
    }

    /// Renders an AppKit view in both `.light` (`.aqua`) and `.dark` (`.darkAqua`).
    public static func renderBothAppearances(
        size: CGSize,
        scale: CGFloat = 2,
        backdrop: ((OffscreenAppearance) -> NSColor?)? = nil,
        makeView: (OffscreenAppearance) -> NSView
    ) throws -> [OffscreenAppearance: OffscreenRenderedImage] {
        var result: [OffscreenAppearance: OffscreenRenderedImage] = [:]
        for appearance in OffscreenAppearance.allCases {
            result[appearance] = try render(makeView(appearance), size: size, appearance: appearance,
                                            scale: scale, backdrop: backdrop?(appearance))
        }
        return result
    }

    /// Renders a SwiftUI view in both `.light` (`.aqua`) and `.dark` (`.darkAqua`).
    public static func renderBothAppearances<V: View>(
        size: CGSize,
        scale: CGFloat = 2,
        backdrop: ((OffscreenAppearance) -> NSColor?)? = nil,
        @ViewBuilder content: (OffscreenAppearance) -> V
    ) throws -> [OffscreenAppearance: OffscreenRenderedImage] {
        var result: [OffscreenAppearance: OffscreenRenderedImage] = [:]
        for appearance in OffscreenAppearance.allCases {
            result[appearance] = try render(content(appearance), size: size, appearance: appearance,
                                            scale: scale, backdrop: backdrop?(appearance))
        }
        return result
    }

    /// Exact point-space geometry drift between two frames (`dx`, `dy`, `dw`, `dh`, and `maxShift`).
    public static func frameDrift(before: CGRect, after: CGRect) -> OffscreenFrameDrift {
        OffscreenFrameDrift(dx: abs(after.minX - before.minX), dy: abs(after.minY - before.minY),
                            dw: abs(after.width - before.width), dh: abs(after.height - before.height))
    }

    /// Deterministic per-pixel diff ratio, changed pixel count, max channel delta, and changed-pixel bounding box.
    public static func pixelDiffRatio(
        before: OffscreenRenderedImage,
        after: OffscreenRenderedImage,
        channelTolerance: UInt8 = 2,
        in pointRect: CGRect? = nil
    ) throws -> OffscreenPixelDiff {
        let pixelRect = pointRect.map {
            pixelRect(from: $0, scale: before.scale, width: before.pixelsWide, height: before.pixelsHigh)
        }
        return try pixelDiffRatio(before: before.bitmap, after: after.bitmap,
                                  channelTolerance: channelTolerance, inPixels: pixelRect)
    }

    /// Bitmap overload of ``pixelDiffRatio(before:after:channelTolerance:in:)`` operating in pixel coordinates.
    public static func pixelDiffRatio(
        before: NSBitmapImageRep,
        after: NSBitmapImageRep,
        channelTolerance: UInt8 = 2,
        inPixels rect: OffscreenPixelRect? = nil
    ) throws -> OffscreenPixelDiff {
        let w = before.pixelsWide, h = before.pixelsHigh
        guard w == after.pixelsWide, h == after.pixelsHigh else {
            throw OffscreenRenderError.dimensionMismatch(before: CGSize(width: w, height: h),
                                                         after: CGSize(width: after.pixelsWide, height: after.pixelsHigh))
        }
        let region = clamp(rect ?? OffscreenPixelRect(x: 0, y: 0, width: w, height: h), width: w, height: h)
        let total = region.width * region.height
        guard total > 0 else {
            return OffscreenPixelDiff(totalPixels: 0, changedPixels: 0, ratio: 0, maxChannelDelta: 0, changedBoundsPixels: nil)
        }
        let bytesA = try rgbaBytes(of: before)
        let bytesB = try rgbaBytes(of: after)
        let tol = Int(channelTolerance)
        var changed = 0, maxDelta = 0
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min

        for y in region.minY ..< region.maxY {
            let rowStart = y * w * 4
            for x in region.minX ..< region.maxX {
                let i = rowStart + x * 4
                let dr = abs(Int(bytesA[i]) - Int(bytesB[i]))
                let dg = abs(Int(bytesA[i + 1]) - Int(bytesB[i + 1]))
                let db = abs(Int(bytesA[i + 2]) - Int(bytesB[i + 2]))
                let da = abs(Int(bytesA[i + 3]) - Int(bytesB[i + 3]))
                let delta = max(max(dr, dg), max(db, da))
                if delta > maxDelta { maxDelta = delta }
                if delta > tol {
                    changed += 1
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        let bounds = changed > 0
            ? OffscreenPixelRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            : nil
        return OffscreenPixelDiff(totalPixels: total, changedPixels: changed,
                                  ratio: Double(changed) / Double(total),
                                  maxChannelDelta: UInt8(min(maxDelta, 255)),
                                  changedBoundsPixels: bounds)
    }

    /// Measures non-empty ink coverage in `image` (non-transparent pixels, or pixels differing from `background`).
    public static func inkRatio(
        in image: OffscreenRenderedImage,
        rect pointRect: CGRect? = nil,
        against background: NSColor? = nil,
        alphaThreshold: UInt8 = 4,
        channelTolerance: UInt8 = 6
    ) throws -> OffscreenInkMetrics {
        let pixelRect = pointRect.map {
            pixelRect(from: $0, scale: image.scale, width: image.pixelsWide, height: image.pixelsHigh)
        }
        return try inkRatio(in: image.bitmap, pixelRect: pixelRect, against: background,
                            alphaThreshold: alphaThreshold, channelTolerance: channelTolerance)
    }

    /// Bitmap overload of ``inkRatio(in:rect:against:alphaThreshold:channelTolerance:)`` operating in pixel coordinates.
    public static func inkRatio(
        in bitmap: NSBitmapImageRep,
        pixelRect rect: OffscreenPixelRect? = nil,
        against background: NSColor? = nil,
        alphaThreshold: UInt8 = 4,
        channelTolerance: UInt8 = 6
    ) throws -> OffscreenInkMetrics {
        let w = bitmap.pixelsWide, h = bitmap.pixelsHigh
        let region = clamp(rect ?? OffscreenPixelRect(x: 0, y: 0, width: w, height: h), width: w, height: h)
        let total = region.width * region.height
        guard total > 0 else {
            return OffscreenInkMetrics(totalPixels: 0, nonEmptyPixelCount: 0, inkRatio: 0, inkBoundsPixels: nil)
        }
        let bytes = try rgbaBytes(of: bitmap)
        let bg = background.flatMap(srgbRGBA)
        let tol = Int(channelTolerance)
        var nonEmpty = 0
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min

        for y in region.minY ..< region.maxY {
            let rowStart = y * w * 4
            for x in region.minX ..< region.maxX {
                let i = rowStart + x * 4
                let isInk: Bool
                if let bg {
                    let dr = abs(Int(bytes[i]) - Int(bg.r))
                    let dg = abs(Int(bytes[i + 1]) - Int(bg.g))
                    let db = abs(Int(bytes[i + 2]) - Int(bg.b))
                    let da = abs(Int(bytes[i + 3]) - Int(bg.a))
                    isInk = max(max(dr, dg), max(db, da)) > tol
                } else {
                    isInk = bytes[i + 3] >= alphaThreshold
                }
                if isInk {
                    nonEmpty += 1
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        let bounds = nonEmpty > 0
            ? OffscreenPixelRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            : nil
        return OffscreenInkMetrics(totalPixels: total, nonEmptyPixelCount: nonEmpty,
                                   inkRatio: Double(nonEmpty) / Double(total), inkBoundsPixels: bounds)
    }

    static func rgbaBytes(of bitmap: NSBitmapImageRep) throws -> [UInt8] {
        guard let cgImage = bitmap.cgImage else { throw OffscreenRenderError.cgImageUnavailable }
        let w = cgImage.width, h = cgImage.height
        guard w > 0, h > 0 else { throw OffscreenRenderError.bitmapAllocationFailed(width: w, height: h) }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw OffscreenRenderError.bitmapAllocationFailed(width: w, height: h)
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(data: ptr, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw OffscreenRenderError.bitmapAllocationFailed(width: w, height: h) }
        return bytes
    }

    static func bitmapFromRGBA(_ bytes: [UInt8], width: Int, height: Int, scale: CGFloat) throws -> NSBitmapImageRep {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw OffscreenRenderError.bitmapAllocationFailed(width: width, height: height)
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw OffscreenRenderError.bitmapAllocationFailed(width: width, height: height)
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let factor = max(scale, 1)
        rep.size = CGSize(width: CGFloat(width) / factor, height: CGFloat(height) / factor)
        return rep
    }

    private static func pixelRect(from pointRect: CGRect, scale: CGFloat, width: Int, height: Int) -> OffscreenPixelRect {
        let s = max(scale, 1)
        let x0 = Int(floor(pointRect.minX * s)), y0 = Int(floor(pointRect.minY * s))
        let x1 = Int(ceil(pointRect.maxX * s)), y1 = Int(ceil(pointRect.maxY * s))
        return clamp(OffscreenPixelRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0)),
                     width: width, height: height)
    }

    private static func clamp(_ rect: OffscreenPixelRect, width: Int, height: Int) -> OffscreenPixelRect {
        let x0 = max(0, min(rect.minX, width)), y0 = max(0, min(rect.minY, height))
        let x1 = max(x0, min(rect.maxX, width)), y1 = max(y0, min(rect.maxY, height))
        return OffscreenPixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    private static func srgbRGBA(_ color: NSColor) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        let a = max(0, min(1, c.alphaComponent))
        return (
            r: UInt8((max(0, min(1, c.redComponent * a)) * 255).rounded()),
            g: UInt8((max(0, min(1, c.greenComponent * a)) * 255).rounded()),
            b: UInt8((max(0, min(1, c.blueComponent * a)) * 255).rounded()),
            a: UInt8((a * 255).rounded())
        )
    }
}
