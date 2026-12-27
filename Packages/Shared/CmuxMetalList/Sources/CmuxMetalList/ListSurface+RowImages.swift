// Rows drawn alone, offscreen, as images: a context menu's preview, a drag image (`MetalListView+MenuPreview`).
import CmuxMetalListCore
import CoreGraphics
import Foundation
import QuartzCore

extension ListSurface {
    /// One row drawn alone at its own size (a context menu's preview, a drag image).
    public func renderRow(_ id: String) -> CGImage? { renderRow(id, display: nil) }

    /// `renderRow(_:)` drawing `display` in the row's place (nil: the display the last frame drew): a state set since
    /// that frame (a press let go as a lift begins) draws before the next frame shows it.
    public func renderRow(_ id: String, display: ListRowDisplay?) -> CGImage? {
        guard let display = display ?? engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil })?.display
        else { return nil }
        return renderRows(id, displays: [display])?.first
    }

    /// Row `id` drawn alone once for each of `displays`, in one offscreen pass: one wait for the GPU however many
    /// there are. A held row's menu preview (pressed) and its lift image (unpressed) are drawn together as the menu's
    /// highlight starts; drawn in two passes, the main thread waited twice there, behind the press's own frame, and a
    /// drag at fed7918e failed to lift (the hold's move came before the lift began). Each display is drawn at a whole
    /// pixel offset, a clear pixel row between, and read back as its own image: the same pixels as a pass of its own.
    public func renderRows(_ id: String, displays: [ListRowDisplay]) -> [CGImage]? {
        guard !displays.isEmpty,
              let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else { return nil }
        rowRenders += 1
        let started = CACurrentMediaTime()
        defer { onTimed?("rows", started, (CACurrentMediaTime() - started) * 1000) }
        var frame = ListFrame()
        var top = 0
        var slices: [(top: Int, height: Int)] = []
        var width: CGFloat = 0
        for display in displays {
            var alone = row
            alone.display = display
            alone.origin = CGPoint(x: 0, y: CGFloat(top) / scale)
            alone.opacity = 1
            alone.scale = 1
            alone.isLifted = false
            alone.under = []
            frame.rows.append(alone)
            let height = Int((display.height * scale).rounded())
            slices.append((top, height))
            top += height + 1
            width = max(width, display.key.width)
        }
        frame.time = engine.now
        frame.viewportSize = CGSize(width: width, height: CGFloat(top - 1) / scale)
        guard let image = renderImage(frame) else { return nil }
        if displays.count == 1 { return [image] }
        var images: [CGImage] = []
        for (index, slice) in slices.enumerated() {
            let pixelWidth = Int((displays[index].key.width * scale).rounded())
            guard let part = Self.copy(image, rect: CGRect(x: 0, y: slice.top, width: pixelWidth, height: slice.height))
            else { return nil }
            images.append(part)
        }
        return images
    }

    /// `rect` of `image` as an image with its own bytes (a cropped CGImage shares its parent's provider).
    static func copy(_ image: CGImage, rect: CGRect) -> CGImage? {
        guard let source = image.dataProvider?.data, let bytes = CFDataGetBytePtr(source) else { return nil }
        let rowBytes = Int(rect.width) * 4
        var out = [UInt8](repeating: 0, count: rowBytes * Int(rect.height))
        for y in 0..<Int(rect.height) {
            let from = bytes + (Int(rect.minY) + y) * image.bytesPerRow + Int(rect.minX) * 4
            out.withUnsafeMutableBytes { raw in
                (raw.baseAddress! + y * rowBytes).copyMemory(from: from, byteCount: rowBytes)
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: Int(rect.width), height: Int(rect.height), bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: rowBytes, space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: image.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}
