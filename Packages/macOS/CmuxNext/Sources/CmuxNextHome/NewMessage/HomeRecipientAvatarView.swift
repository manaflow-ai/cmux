public import AppKit
import CmuxNextDesign
public import CmuxNextHomeModel
import ImageIO

/// How a suggestion row under New Message's To: field draws one recipient
/// beyond its name: its avatar, and a tag after what it is on the line under
/// the name ("Chief · Main · Cloud"). The page knows both (the Chief's avatar
/// and where it runs); a recipient it says nothing about draws its initials
/// and its source alone.
public nonisolated struct HomeRecipientLook: Hashable, Sendable {
    /// The Chief's avatar; nil draws the name's initials.
    public var avatar: HomeChiefAvatar?
    /// Where a Chief runs, after "Chief" under the name; nil shows the source alone.
    public var tag: String?
    /// When the recipient was last active ("Active 2 hours ago"); the list shows it only on rows that
    /// would otherwise read the same as another (two Chiefs named "Chief" on this Mac).
    public var activity: String?

    /// - Parameters:
    ///   - avatar: The Chief's avatar; nil draws initials.
    ///   - tag: Where a Chief runs; nil shows the source alone.
    ///   - activity: When it was last active, shown only to tell alike rows apart.
    public init(avatar: HomeChiefAvatar? = nil, tag: String? = nil, activity: String? = nil) {
        self.avatar = avatar
        self.tag = tag
        self.activity = activity
    }
}

/// A suggestion row's avatar disc: the Chief's picture or text avatar (an
/// emoji on the grey disc), else the name's initials, as the Home list draws them.
final class HomeRecipientAvatarView: NSView {
    private var text = ""
    private var picture: NSImage?
    private var loading: URL?
    private var hasShown = false
    private var appliedAvatar: HomeChiefAvatar?
    private var appliedName = ""
    private var cachedOvalPath: (rect: CGRect, path: NSBezierPath)?
    private var cachedTextSize: (text: String, font: NSFont, size: NSSize)?
    var measureTextSize: @MainActor (String, NSFont) -> NSSize = { text, font in
        text.size(withAttributes: [.font: font])
    }
    var onShowWrite: (@MainActor () -> Void)?
    var onBuildOvalPath: (@MainActor () -> Void)?
    var onLoadFinished: (@MainActor (Bool) -> Void)?
    /// Pictures already read, by file: the list rebuilds its rows on every keystroke.
    /// Each New Message list starts empty (``forgetPictures()``), so a changed picture shows.
    private static var pictures: (entries: [URL: NSImage], order: [URL], head: Int) = ([:], [], 0)
    private static let maxCachedPictures = 128
    /// 3x Retina cap for a ~32 pt suggestion disc; avoids retaining full-resolution 512 px+ bitmaps.
    private nonisolated static let maxDecodedPixels = 96

    static func forgetPictures() { pictures = ([:], [], 0) }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `avatar`, else the initials of `name`.
    func show(_ avatar: HomeChiefAvatar?, name: String) {
        let pictureReady: Bool
        if case .picture(let url) = avatar {
            pictureReady = (picture != nil && Self.pictures.entries[url] === picture) || loading == url
        } else {
            pictureReady = true
        }
        if hasShown, appliedAvatar == avatar, appliedName == name, pictureReady { return }
        hasShown = true
        appliedAvatar = avatar
        appliedName = name
        picture = nil
        loading = nil
        switch avatar {
        case .picture(let url):
            text = Self.initials(name)
            load(url)
        case .text(let value):
            text = String(value.prefix(2))
        case nil:
            text = Self.initials(name)
        }
        onShowWrite?()
        needsDisplay = true
    }

    /// The picture file is read off the main thread, then drawn.
    private func load(_ url: URL) {
        if let cached = Self.pictures.entries[url] {
            picture = cached
            return
        }
        loading = url
        // task-owner: one read of a small avatar file; a later show() drops its result
        Task { [weak self] in
            // Read and downsampled off the main thread so cached suggestion discs stay small in RAM.
            let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                Self.decodeAvatar(at: url)
            }.value
            guard let decoded else {
                if let self, loading == url {
                    loading = nil
                    onLoadFinished?(false)
                }
                return
            }
            let image: NSImage
            if let existing = Self.pictures.entries[url] {
                image = existing
            } else {
                image = NSImage(cgImage: decoded, size: .zero)
                while Self.pictures.entries.count >= Self.maxCachedPictures, Self.pictures.head < Self.pictures.order.count {
                    Self.pictures.entries.removeValue(forKey: Self.pictures.order[Self.pictures.head]); Self.pictures.head += 1
                }
                if Self.pictures.head >= Self.maxCachedPictures { Self.pictures.order.removeFirst(Self.pictures.head); Self.pictures.head = 0 }
                Self.pictures.entries[url] = image; Self.pictures.order.append(url)
            }
            guard let self, loading == url else { return }
            loading = nil
            picture = image
            needsDisplay = true
            onLoadFinished?(true)
        }
    }

    private func ovalPath(in rect: CGRect) -> NSBezierPath {
        if let cached = cachedOvalPath, cached.rect == rect { return cached.path }
        let path = NSBezierPath(ovalIn: rect)
        cachedOvalPath = (rect, path)
        onBuildOvalPath?()
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        let circle = bounds.insetBy(dx: 0.5, dy: 0.5)
        let oval = ovalPath(in: circle)
        if let picture {
            NSGraphicsContext.saveGraphicsState()
            oval.addClip()
            picture.draw(in: circle, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            return
        }
        performWithTheme {
            Palette.hoverFill.setFill()
            oval.fill()
            let monogram = text.allSatisfy { $0.isLetter || $0.isNumber }
            let scale: CGFloat = monogram ? (text.count > 1 ? 0.4 : 0.5) : 0.55
            let font = Typography.system(size: circle.height * scale, weight: .semibold)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Palette.textPrimary]
            let size: NSSize
            if let cached = cachedTextSize, cached.text == text, cached.font == font {
                size = cached.size
            } else {
                let measured = measureTextSize(text, font)
                cachedTextSize = (text, font, measured)
                size = measured
            }
            text.draw(at: NSPoint(x: circle.midX - size.width / 2, y: circle.midY - size.height / 2), withAttributes: attributes)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    nonisolated static func decodeAvatar(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDecodedPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// One or two letters of `name` (two words: their first letters).
    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0.isWhitespace })
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined() : String(words.first?.prefix(2) ?? "?")
        return letters.uppercased()
    }
}
