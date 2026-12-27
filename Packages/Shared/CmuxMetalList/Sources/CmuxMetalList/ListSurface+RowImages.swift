// Rows drawn alone, offscreen, as images: a context menu's preview, a drag image (`MetalListView+MenuPreview`,
// `MetalListView+HoldImages`).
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

    /// Row `id` drawn alone once for each of `displays`, in one offscreen pass the calling thread waits for. Each
    /// display is drawn at a whole pixel offset, a clear pixel row between, and read back as its own image: the same
    /// pixels as a pass of its own. A held row's images do not wait here (`renderRowsLater`).
    /// `why`: its name in `onTimed`.
    public func renderRows(_ id: String, displays: [ListRowDisplay], why: String = "rows") -> [CGImage]? {
        guard let stack = rowStack(id, displays) else { return nil }
        rowRenders += 1
        let started = CACurrentMediaTime()
        defer { onTimed?(why, started, (CACurrentMediaTime() - started) * 1000) }
        return renderImage(stack.frame).flatMap { Self.split($0, stack.slices) }
    }

    /// `renderRows` without waiting for the GPU: the frame is built and committed now, and `done` gets the images on
    /// the main thread once the GPU has drawn them (nil: it failed). Returns false, and starts nothing, when the pass
    /// cannot start at once (three frames in flight): the caller asks again later. A held row's images were drawn
    /// with a wait for the GPU while the finger was down, behind the press's frame, and on a loaded host the drag's
    /// lift came too late and the row neither lifted nor showed its menu (fed7918e, 0dc09a45, 0928794d).
    public func renderRowsLater(_ id: String, displays: [ListRowDisplay],
                                done: @escaping ([CGImage]?) -> Void) -> Bool {
        guard let stack = rowStack(id, displays) else { return false }
        if renderQueue != nil {
            // Frames drawn off the main thread (the Mac): the queue's own wait, as `renderImage`.
            done(renderRows(id, displays: displays))
            return true
        }
        let started = CACurrentMediaTime()
        let job = ListRenderJob(frame: stack.frame, scale: scale, settings: settings)
        let slices = stack.slices
        let begun = renderer.renderOffscreenLater(job, pixelWidth: stack.pixelWidth, pixelHeight: stack.pixelHeight) { texture in
            let images = texture.flatMap(Self.image).flatMap { Self.split($0, slices) }
            DispatchQueue.main.async { done(images) }
        }
        if begun {
            rowRendersLater += 1
            onTimed?("rows later", started, (CACurrentMediaTime() - started) * 1000)
        }
        return begun
    }

    /// Calls `body` once on the main thread when a GPU slot frees: a pass that could not start (`renderRowsLater`
    /// returned false) starts then, from the completion of the frame that held the slot, not from a timer.
    public func whenGPUSlotFrees(_ body: @escaping () -> Void) {
        renderer.whenSlotFrees { DispatchQueue.main.async(execute: body) }
    }

    /// The frame that draws row `id` once for each of `displays`, stacked, and where each lands in its pixels.
    private func rowStack(_ id: String, _ displays: [ListRowDisplay])
        -> (frame: ListFrame, slices: [CGRect], pixelWidth: Int, pixelHeight: Int)? {
        guard !displays.isEmpty,
              let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else { return nil }
        var frame = ListFrame()
        var top = 0
        var slices: [CGRect] = []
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
            slices.append(CGRect(x: 0, y: top, width: Int((display.key.width * scale).rounded()), height: height))
            top += height + 1
            width = max(width, display.key.width)
        }
        frame.time = engine.now
        frame.viewportSize = CGSize(width: width, height: CGFloat(top - 1) / scale)
        return (frame, slices, Int((width * scale).rounded()), Int((frame.viewportSize.height * scale).rounded()))
    }

    /// `image` cut into `slices`, each an image with its own bytes; one slice is the image itself.
    static func split(_ image: CGImage, _ slices: [CGRect]) -> [CGImage]? {
        if slices.count == 1 { return [image] }
        var images: [CGImage] = []
        for slice in slices {
            guard let part = copy(image, rect: slice) else { return nil }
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
