import AppKit
import UniformTypeIdentifiers

/// One tile: the thumbnail (the file's icon until it renders), the name
/// under it, and a movie's length in a corner badge. Loads its picture
/// lazily from the shared ``ThumbnailCache`` and drops the request when the
/// tile scrolls away or shows another file.
final class FileGridCell: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("cmux.filegrid.cell")
    static let nameHeight: CGFloat = 20

    private let picture = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    struct BadgeSizeKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

    struct LayoutKey: Equatable {
        let bounds: CGRect
        let badgeSize: CGSize
        let badgeHidden: Bool
        let cornerRadius: CGFloat
        let thumbnailRadius: CGFloat
        let badgeRadius: CGFloat
    }

    private struct StyleKey: Equatable {
        let name: String
        let textColor: CGColor
        let tileFill: CGColor
    }

    private struct SelectionKey: Equatable {
        let isSelected: Bool
        let color: CGColor?
    }

    private var load: Task<Void, Never>?
    private(set) var item: FileGridItem?
    private var appearanceValues = FileGridAppearance()
    private(set) var cachedBadgeSize: (key: BadgeSizeKey, size: CGSize)?
    private var appliedLayout: LayoutKey?
    private var appliedStyle: StyleKey?
    private var appliedSelection: SelectionKey?
    var measureBadgeSize: @MainActor (NSTextField) -> CGSize = { $0.intrinsicContentSize }
    var onLayoutApply: (@MainActor () -> Void)?
    var onStyleApply: (@MainActor () -> Void)?
    var onSelectionApply: (@MainActor () -> Void)?

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.masksToBounds = true
        name.lineBreakMode = .byTruncatingMiddle
        name.alignment = .center
        name.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        name.maximumNumberOfLines = 1
        badge.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .semibold)
        badge.textColor = .white
        badge.wantsLayer = true
        badge.drawsBackground = true
        badge.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        badge.alignment = .center
        badge.isHidden = true
        for view in [picture, name, badge] { root.addSubview(view) }
        view = root
    }

    private func currentBadgeSize() -> CGSize {
        let key = BadgeSizeKey(text: badge.stringValue, font: badge.font, scale: view.window?.backingScaleFactor ?? 2)
        if let cached = cachedBadgeSize, cached.key == key { return cached.size }
        let measured = measureBadgeSize(badge)
        cachedBadgeSize = (key, measured)
        return measured
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let bounds = view.bounds
        let inset: CGFloat = 6
        let side = bounds.width - 2 * inset
        let pictureFrame = CGRect(x: inset, y: bounds.height - inset - side, width: side, height: side)
        let nameFrame = CGRect(x: 2, y: max(0, pictureFrame.minY - Self.nameHeight), width: bounds.width - 4, height: Self.nameHeight - 2)
        let size = currentBadgeSize()
        let badgeSize = CGSize(width: size.width + 8, height: size.height + 2)
        let badgeFrame = CGRect(x: pictureFrame.maxX - badgeSize.width - 4, y: pictureFrame.minY + 4,
                                width: badgeSize.width, height: badgeSize.height)
        // Concentric: the tile takes the outer radius, the thumbnail `inset` inside it, the badge 4 pt inside that.
        let look = appearanceValues
        let thumbnail = look.nestedCornerRadius(look.cornerRadius, inset, nil)
        let badgeRadius = look.nestedCornerRadius(thumbnail, 4, badgeSize)
        let key = LayoutKey(bounds: bounds, badgeSize: badgeSize, badgeHidden: badge.isHidden,
                            cornerRadius: look.cornerRadius, thumbnailRadius: thumbnail, badgeRadius: badgeRadius)
        if appliedLayout == key,
           picture.frame == pictureFrame,
           name.frame == nameFrame,
           badge.frame == badgeFrame,
           view.layer?.cornerRadius == look.cornerRadius,
           picture.layer?.cornerRadius == thumbnail,
           badge.layer?.cornerRadius == badgeRadius {
            return
        }
        picture.frame = pictureFrame
        name.frame = nameFrame
        badge.frame = badgeFrame
        view.layer?.cornerRadius = look.cornerRadius
        picture.layer?.cornerRadius = thumbnail
        badge.layer?.cornerRadius = badgeRadius
        appliedLayout = key
        onLayoutApply?()
    }

    override var isSelected: Bool {
        didSet { applySelection() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        load?.cancel()
        load = nil
        item = nil
        picture.image = nil
        badge.isHidden = true
        cachedBadgeSize = nil
        appliedLayout = nil
        appliedStyle = nil
        appliedSelection = nil
    }

    /// Shows `item`, starting its thumbnail (and length) load.
    func configure(_ item: FileGridItem, appearance: FileGridAppearance, cache: ThumbnailCache,
                   icons: NSCache<NSString, NSImage>, scale: CGFloat) {
        appearanceValues = appearance
        let inset: CGFloat = 6
        let nextThumbnail = appearance.nestedCornerRadius(appearance.cornerRadius, inset, nil)
        let nextBadgeRadius = appliedLayout.map { appearance.nestedCornerRadius(nextThumbnail, 4, $0.badgeSize) }
        if appliedLayout == nil
            || appliedLayout?.cornerRadius != appearance.cornerRadius
            || appliedLayout?.thumbnailRadius != nextThumbnail
            || appliedLayout?.badgeRadius != nextBadgeRadius {
            view.needsLayout = true // the corners follow `appearance.cornerRadius`
        }
        let textCG = appearance.text.cgColor
        let tileFillCG = appearance.tileFill.cgColor
        let styleKey = StyleKey(name: item.name, textColor: textCG, tileFill: tileFillCG)
        if appliedStyle != styleKey
            || name.stringValue != item.name
            || name.textColor?.cgColor != textCG
            || picture.layer?.backgroundColor != tileFillCG {
            name.stringValue = item.name
            name.textColor = appearance.text
            picture.layer?.backgroundColor = tileFillCG
            view.setAccessibilityLabel(item.name)
            appliedStyle = styleKey
            onStyleApply?()
        }
        applySelection()
        guard self.item != item else { return }
        load?.cancel()
        self.item = item
        picture.image = Self.icon(for: item, cache: icons)
        if !badge.isHidden {
            badge.isHidden = true
            view.needsLayout = true
        }
        let side = appearance.tileSide
        load = Task { @MainActor [weak self] in
            if let image = await cache.thumbnail(for: item, side: side, scale: scale) {
                guard let self, !Task.isCancelled, self.item == item else { return }
                self.picture.image = NSImage(cgImage: image, size: .zero)
            }
            guard item.kind == .video, let seconds = await cache.duration(for: item) else { return }
            guard let self, !Task.isCancelled, self.item == item else { return }
            self.badge.stringValue = FileGridDurationText().string(for: seconds)
            self.badge.isHidden = false
            self.view.needsLayout = true
        }
    }

    private func applySelection() {
        let color: CGColor? = isSelected ? appearanceValues.selection.cgColor : nil
        let key = SelectionKey(isSelected: isSelected, color: color)
        if appliedSelection == key, view.layer?.backgroundColor == color { return }
        view.layer?.backgroundColor = color
        appliedSelection = key
        onSelectionApply?()
    }

    private static func icon(for item: FileGridItem, cache: NSCache<NSString, NSImage>) -> NSImage {
        let ext = item.url.pathExtension.lowercased()
        let key = ext as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let type = UTType(filenameExtension: ext) ?? .data
        let icon = NSWorkspace.shared.icon(for: type)
        cache.setObject(icon, forKey: key)
        return icon
    }
}
