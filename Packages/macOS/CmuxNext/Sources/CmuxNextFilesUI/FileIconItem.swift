import AppKit
import CmuxNextDesign
import CmuxNextFiles

/// One tile of the icon layout: a thumbnail or type icon over the name.
/// Shows a value snapshot; it never holds the model.
final class FileIconItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("FileIconItem")
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    struct TypographyKey: Equatable {
        let userScale: CGFloat
    }

    private struct ShownKey: Equatable {
        let entry: FileEntry
        let size: CGFloat
        let scale: CGFloat
        let iconsID: ObjectIdentifier
    }

    private struct SelectionKey: Equatable {
        let isSelected: Bool
        let color: CGColor?
    }

    private var thumbnailTask: Task<Void, Never>?
    private(set) var name: String?
    private var appliedTypography: (key: TypographyKey, font: NSFont)?
    private var appliedShown: ShownKey?
    private var hasResolvedThumbnail = false
    private var appliedSelection: SelectionKey?
    var onApplyTypography: (@MainActor () -> Void)?
    var onShowApply: (@MainActor () -> Void)?
    var onSelectionApply: (@MainActor () -> Void)?

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.cornerRadius = Metrics.controlCornerRadius
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        refreshTypography()
        label.alignment = .center
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(icon)
        root.addSubview(label)
        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            icon.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            icon.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -16),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            label.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 2),
            label.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -2),
        ])
        view = root
        imageView = icon
        textField = label
    }

    /// Shows `entry` at `size` points, starting a thumbnail when the type has one.
    func show(_ entry: FileEntry, size: CGFloat, icons: FileIconProvider) {
        refreshTypography()
        let scale = view.window?.backingScaleFactor ?? 2
        let key = ShownKey(entry: entry, size: size, scale: scale, iconsID: ObjectIdentifier(icons))
        let alpha: CGFloat = entry.isHidden ? 0.55 : 1
        if appliedShown == key, name == entry.name, label.stringValue == entry.name,
           view.alphaValue == alpha, icon.image != nil,
           hasResolvedThumbnail || thumbnailTask != nil {
            if !hasResolvedThumbnail, let cached = icons.cachedThumbnail(for: entry, size: size) {
                thumbnailTask?.cancel()
                thumbnailTask = nil
                icon.image = cached
                hasResolvedThumbnail = true
                onShowApply?()
            }
            return
        }
        thumbnailTask?.cancel()
        thumbnailTask = nil
        appliedShown = key
        hasResolvedThumbnail = false
        name = entry.name
        if label.stringValue != entry.name { label.stringValue = entry.name }
        if view.alphaValue != alpha { view.alphaValue = alpha }
        onShowApply?()
        if let cached = icons.cachedThumbnail(for: entry, size: size) {
            icon.image = cached
            hasResolvedThumbnail = true
            return
        }
        icon.image = icons.icon(for: entry)
        guard entry.kind == .file else {
            hasResolvedThumbnail = true
            return
        }
        thumbnailTask = Task { [weak self] in
            let image = await icons.thumbnail(for: entry, size: size, scale: scale)
            guard !Task.isCancelled, let self, self.appliedShown == key, self.name == entry.name else { return }
            self.thumbnailTask = nil
            self.hasResolvedThumbnail = true
            if let image { self.icon.image = image }
        }
    }

    /// Refreshes a mounted tile without replacing its image, selection or thumbnail request.
    func refreshTypography() {
        let key = TypographyKey(userScale: Typography.userScale)
        if let cached = appliedTypography, cached.key == key, label.font == cached.font { return }
        let font = Typography.system(size: TypeScale.caption)
        label.font = font
        appliedTypography = (key, font)
        onApplyTypography?()
    }

    override var isSelected: Bool {
        didSet {
            let color: CGColor? = isSelected ? NSColor.unemphasizedSelectedContentBackgroundColor.cgColor : nil
            let key = SelectionKey(isSelected: isSelected, color: color)
            if appliedSelection == key, view.layer?.backgroundColor == color { return }
            view.layer?.backgroundColor = color
            appliedSelection = key
            onSelectionApply?()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        name = nil
        appliedShown = nil
        hasResolvedThumbnail = false
        appliedSelection = nil
    }
}
