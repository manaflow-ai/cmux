import AppKit

/// `Image(src)`: a file inside the app bundle (never the network) or a small PNG or JPEG data URL
/// (``AppBundleImageCache``), scaled to fit the width it gets
/// (its `frame` usually sets it), as high as its aspect ratio makes it. A path outside the bundle,
/// or a file that does not decode, draws nothing.
final class AppSceneImageNSView: AppSceneNodeNSView {
    private struct ImageKey: Equatable {
        let src: String?
        let bundleDirectory: URL?
    }

    private let imageView = NSImageView()
    private var appliedImageKey: ImageKey?
    private weak var appliedImage: NSImage?
    private var appliedHadImage = false
    private var hasAppliedImage = false
    private var appliedHelp: String?
    private var hasAppliedHelp = false
    var loadImage: @MainActor (_ src: String?, _ bundleDirectory: URL?) -> NSImage? = {
        AppBundleImageCache.shared.image(path: $0, in: $1)
    }
    var onLayoutFrameWrite: (@MainActor () -> Void)?

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        setAccessibilityRole(.image)
        addSubview(imageView)
    }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let key = ImageKey(src: node.string("src"), bundleDirectory: bundleDirectory)
        let imageAligned = hasAppliedImage && appliedImageKey == key
            && (appliedHadImage ? (appliedImage != nil && imageView.image === appliedImage) : (imageView.image == nil))
        if !imageAligned {
            let loaded = loadImage(key.src, key.bundleDirectory)
            imageView.image = loaded
            appliedImageKey = key
            appliedImage = loaded
            appliedHadImage = loaded != nil
            hasAppliedImage = true
            setAccessibilityElement(loaded != nil)
        }
        let help = node.string("help")
        if !hasAppliedHelp || appliedHelp != help || accessibilityLabel() != help {
            setAccessibilityLabel(help)
            appliedHelp = help
            hasAppliedHelp = true
        }
    }

    override func contentHeight(width: CGFloat) -> CGFloat {
        guard let size = imageView.image?.size, size.width > 0 else { return 0 }
        return ceil(width * size.height / size.width)
    }

    override func layoutContent(in rect: CGRect) {
        guard imageView.frame != rect else { return }
        imageView.frame = rect
        onLayoutFrameWrite?()
    }
}
