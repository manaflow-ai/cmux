import AppKit
import CmuxMetalListCore
import QuartzCore

/// The pictures the Metal sidebar list draws that are not text or plain rectangles (a row's icon, its close and more
/// buttons, a status glyph, a badge): each drawn once by AppKit or Core Animation into a bitmap at the screen's scale,
/// named by its pixels so a hundred rows with the same unread badge share one atlas entry. New names go to the view
/// (`onNew`) before the frame that draws them.
final class SidebarMetalImages {
    /// The largest side the list's colour atlas keeps without scaling down (`CmuxMetalList` README).
    static let atlasSide = 256
    /// The largest picture drawn at all (in tiles of `atlasSide`): a row is far smaller.
    static let maxPicture = 4096
    /// A new picture: hand it to the view (`MetalListView.setImage(_:forKey:)`).
    var onNew: ((String, CGImage) -> Void)?
    private var known: Set<String> = []
    /// Pictures drawn since launch, and how many were new (debug counters).
    private(set) var drawn = 0, added = 0
    /// Pictures larger than the atlas takes: drawn as nothing (debug counter; none in today's rows).
    private(set) var oversize = 0

    /// Names `image` by its pixels and hands a new one to the view. Nil when it is larger than the atlas keeps.
    func key(for image: CGImage) -> String? {
        drawn += 1
        guard image.width <= Self.atlasSide, image.height <= Self.atlasSide else {
            oversize += 1
            return nil
        }
        guard let data = image.dataProvider?.data as Data? else { return nil }
        var hasher = Hasher()
        hasher.combine(image.width)
        hasher.combine(image.height)
        hasher.combine(data)
        let key = "sb:\(image.width)x\(image.height):\(hasher.finalize())"
        if known.insert(key).inserted {
            added += 1
            onNew?(key, image)
        }
        return key
    }

    /// Forgets every name (the view's atlas was made again: a scale change).
    func reset() { known.removeAll() }

    /// A bitmap context `size` points at `scale`, top row first in memory (the layout the atlas uploads). Nil past
    /// `maxPicture`.
    static func context(size: CGSize, scale: CGFloat) -> CGContext? {
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0, width <= maxPicture, height <= maxPicture else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }
}
