public import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import IOSurface
import QuartzCore

// Hover previews. Ghostty's Metal renderer presents each frame by setting an
// IOSurface as this view's layer contents (renderer/metal/IOSurfaceLayer.zig),
// so the latest frame is always available without asking Ghostty to draw.
extension TerminalSurfaceView {
    /// The last presented frame, or nil before the first draw.
    var presentedFrame: IOSurface? {
        guard let contents = layer?.contents else { return nil }
        let object = contents as CFTypeRef
        guard CFGetTypeID(object) == IOSurfaceGetTypeID() else { return nil }
        return unsafeDowncast(object, to: IOSurface.self)
    }

    /// Downscaled copy of the last presented frame. One GPU blit; does not
    /// wake the renderer, so it is safe for surfaces that are occluded.
    func snapshot(maxPixelSize: CGFloat) -> CGImage? {
        guard let frame = beginFrameRead() else { return nil }
        defer { endFrameRead(frame) }
        return TerminalSnapshotRenderer.render(SendableSurface(surface: frame), maxPixelSize: maxPixelSize)
    }

    /// Like ``snapshot(maxPixelSize:)`` but renders off the main thread: the
    /// CoreImage render waits for the GPU (`waitUntilCompleted`), which
    /// stalled the main thread 60+ ms under load when a tab was hidden.
    func snapshotInBackground(maxPixelSize: CGFloat) async -> CGImage? {
        guard let frame = beginFrameRead() else { return nil }
        defer { endFrameRead(frame) }
        let surface = SendableSurface(surface: frame)
        return await Task.detached(priority: .utility) {
            TerminalSnapshotRenderer.render(surface, maxPixelSize: maxPixelSize)
        }.value
    }

    /// Cover-scaled GPU Lanczos snapshot targeting `targetPixelSize` (aspect-fill hover cards and split tiles).
    func snapshotInBackground(targetPixelSize: CGSize) async -> CGImage? {
        guard let frame = beginFrameRead() else { return nil }
        defer { endFrameRead(frame) }
        let surface = SendableSurface(surface: frame)
        return await Task.detached(priority: .utility) {
            TerminalSnapshotRenderer.render(surface, targetPixelSize: targetPixelSize)
        }.value
    }
}

extension TerminalSession {
    /// Cover-scaled GPU Lanczos snapshot of what the pane shows now (held frame or live surface), matching
    /// aspect-fill hover card and workspace tile pixel density without upscaling narrow/portrait splits.
    public func shownFrameInBackground(targetPixelSize: CGSize) async -> CGImage? {
        switch frameHold.heldFrame {
        case nil:
            if let image = await surfaceView.snapshotInBackground(targetPixelSize: targetPixelSize) { return image }
            guard let picture = surfaceView.pausedPicture else { return nil }
            guard TerminalSnapshotRenderer.coverScale(for: CGSize(width: picture.width, height: picture.height),
                                                      targetPixelSize: targetPixelSize) < 1 else { return picture }
            return await Task.detached(priority: .utility) {
                TerminalSnapshotRenderer.render(picture, targetPixelSize: targetPixelSize)
            }.value
        case .image(let image)?:
            guard TerminalSnapshotRenderer.coverScale(for: CGSize(width: image.width, height: image.height),
                                                      targetPixelSize: targetPixelSize) < 1 else { return image }
            return await Task.detached(priority: .utility) {
                TerminalSnapshotRenderer.render(image, targetPixelSize: targetPixelSize)
            }.value
        case .surface(let surface)?:
            let frame = SendableSurface(surface: surface)
            return await Task.detached(priority: .utility) {
                TerminalSnapshotRenderer.render(frame, targetPixelSize: targetPixelSize)
            }.value
        }
    }
}

/// An IOSurface handed to the snapshot renderer. IOSurfaces are safe to read
/// from any thread; the preview may show a frame Ghostty is replacing.
struct SendableSurface: @unchecked Sendable {
    let surface: IOSurface
}

public enum TerminalSnapshotRenderer {
    static nonisolated(unsafe) let context = CIContext(options: [.cacheIntermediates: false, .name: "cmux-next.terminal.snapshot"])
    private nonisolated static let maxCoverSide: CGFloat = 960

    /// Scale factor that covers `targetPixelSize` on both axes (never upscaling past 1), capped for extreme aspects.
    public nonisolated static func coverScale(for extent: CGSize, targetPixelSize: CGSize) -> CGFloat {
        guard extent.width > 0, extent.height > 0,
              targetPixelSize.width > 0, targetPixelSize.height > 0 else { return 1 }
        let cover = max(targetPixelSize.width / extent.width, targetPixelSize.height / extent.height)
        let capSide = max(max(targetPixelSize.width, targetPixelSize.height) * 2, maxCoverSide)
        let cap = capSide / max(extent.width, extent.height)
        return min(cover, cap, 1)
    }

    /// CIContext is thread-safe.
    nonisolated static func render(_ frame: SendableSurface, maxPixelSize: CGFloat) -> CGImage? {
        render(CIImage(ioSurface: frame.surface), maxPixelSize: maxPixelSize)
    }

    nonisolated static func render(_ frame: SendableSurface, targetPixelSize: CGSize) -> CGImage? {
        render(CIImage(ioSurface: frame.surface), targetPixelSize: targetPixelSize)
    }

    /// A decoded picture (a held frame from the last quit), scaled down like a presented frame.
    nonisolated static func render(_ picture: CGImage, maxPixelSize: CGFloat) -> CGImage? {
        guard CGFloat(max(picture.width, picture.height)) > maxPixelSize else { return picture }
        return render(CIImage(cgImage: picture), maxPixelSize: maxPixelSize)
    }

    public nonisolated static func render(_ picture: CGImage, targetPixelSize: CGSize) -> CGImage? {
        let extent = CGSize(width: picture.width, height: picture.height)
        guard coverScale(for: extent, targetPixelSize: targetPixelSize) < 1 else { return picture }
        return render(CIImage(cgImage: picture), targetPixelSize: targetPixelSize)
    }

    private nonisolated static func render(_ image: CIImage, maxPixelSize: CGFloat) -> CGImage? {
        let extent = image.extent
        let longest = max(extent.width, extent.height)
        guard longest > 0 else { return nil }
        let scale = min(1, maxPixelSize / longest)
        return renderScaled(image, scale: scale)
    }

    private nonisolated static func render(_ image: CIImage, targetPixelSize: CGSize) -> CGImage? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = coverScale(for: extent.size, targetPixelSize: targetPixelSize)
        return renderScaled(image, scale: scale)
    }

    /// GPU-accelerated Lanczos downscale (`CILanczosScaleTransform`) keeps thin monospace stems crisp instead of
    /// aliasing/blurring under bilinear sampling.
    private nonisolated static func renderScaled(_ image: CIImage, scale: CGFloat) -> CGImage? {
        let scaled: CIImage
        if scale < 1 {
            let lanczos = CIFilter.lanczosScaleTransform()
            lanczos.inputImage = image
            lanczos.scale = Float(scale)
            lanczos.aspectRatio = 1.0
            scaled = lanczos.outputImage ?? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        } else {
            scaled = image
        }
        // concurrency-allow: nonisolated; the App calls it through snapshotInBackground (a detached task).
        return context.createCGImage(scaled, from: scaled.extent.integral)
    }
}
