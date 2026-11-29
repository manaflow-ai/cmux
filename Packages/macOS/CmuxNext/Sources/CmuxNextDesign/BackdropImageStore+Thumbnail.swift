public import Foundation
import ImageIO

extension BackdropImageStore {
    /// A PNG at most `maxPixelSize` pixels wide of the image file at `url`, decoded by ImageIO at
    /// that size; a video's first frame. With a `work` part of the picture (a side-framed work's
    /// painting, ``BackdropSelection/unplacedWork``), the part a view of the image's own shape
    /// shows when that part is aspect-filled over it, as the window shows it (``BackdropWorkFill``).
    public nonisolated static func thumbnailPNG(at url: URL, work: CGRect = BackdropWorkFill.whole, maxPixelSize: Int = 240) -> Data? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: maxPixelSize] as CFDictionary
        guard let image = AppleWallpapers.isVideo(url.path) ? poster(url, maxPixelSize: maxPixelSize)
            : CGImageSourceCreateWithURL(BackdropShaderRenderer.prepared(url) as CFURL, nil).flatMap({ CGImageSourceCreateThumbnailAtIndex($0, 0, options) }) else { return nil }
        guard work != BackdropWorkFill.whole else { return image.pngData() }
        let size = CGSize(width: image.width, height: image.height)
        let part = BackdropWorkFill.shown(work: work, image: size, view: size)
        let pixels = CGRect(x: part.minX * size.width, y: part.minY * size.height,
                            width: part.width * size.width, height: part.height * size.height).integral
        return (image.cropping(to: pixels) ?? image).pngData()
    }
}

extension BackdropSelection {
    /// The part of the picture the window shows when no `appearance.backgroundPlacement` places it:
    /// a side-framed work's painting, else the whole picture (``BackdropWorkFill``).
    public var unplacedWork: CGRect {
        if case .art(let art) = self { return art.workRect }
        return BackdropWorkFill.whole
    }
}
