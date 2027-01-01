import AppKit
import CmuxNextDesign
import MessagesLabHome

/// The body of a link chip's hover card: the kind's icon and the live title with its state, a row
/// for where the target is, a few content lines, then a thumbnail when there is one. One instance
/// is reused for every chip; the app's one hover card panel hosts it.
final class HomeLinkPreviewCardView: NSView, HoverCardTextReporting {
    static let cardWidth: CGFloat = 300
    private static var padding: CGFloat { HoverCardStyle.shared.padding }
    private static let thumbnailHeight: CGFloat = 150

    let icon = NSImageView()
    let titleLabel = ChromeLabel(wrappingLabelWithString: "")
    let statusLabel = ChromeLabel(labelWithString: "")
    let placeRow = HoverCardRowView()
    let linesLabel = ChromeLabel(wrappingLabelWithString: "")
    private let thumbnail = NSView()
    private var thumbnailHeight: NSLayoutConstraint?
    /// The content lines' top: under the place row, or under the title while there is no place, so a link
    /// with no place keeps no empty line (a hidden row keeps its size under plain constraints).
    private var linesUnderPlace: NSLayoutConstraint?
    private var linesUnderTitle: NSLayoutConstraint?
    /// The content lines' zero height while there are none.
    private var linesCollapsed: NSLayoutConstraint?
    private var thumbnailTop: NSLayoutConstraint?
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedColorKey: Equatable {
        let primary: ColorKey
        let secondary: ColorKey
        let status: ColorKey
        let fill: ColorKey
        let scale: CGFloat
    }

    private static let symbolCacheLimit = 32
    private(set) var preview: HomeLinkPreview?
    private var cachedSymbols: [String: NSImage] = [:]
    private var symbolOrder: [String] = []
    private var symbolOrderHead = 0
    private var appliedColorKey: AppliedColorKey?
    var resolveSymbol: @MainActor (String) -> NSImage? = { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    var onConfigureBody: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?

    private func cachedSymbol(_ name: String) -> NSImage? {
        if let cached = cachedSymbols[name] { return cached }
        guard let image = resolveSymbol(name) else { return nil }
        while cachedSymbols.count >= Self.symbolCacheLimit, symbolOrderHead < symbolOrder.count {
            cachedSymbols.removeValue(forKey: symbolOrder[symbolOrderHead]); symbolOrderHead += 1
        }
        if symbolOrderHead >= Self.symbolCacheLimit { symbolOrder.removeFirst(symbolOrderHead); symbolOrderHead = 0 }
        cachedSymbols[name] = image; symbolOrder.append(name)
        return image
    }

    init() {
        super.init(frame: .zero)
        titleLabel.font = HoverCardStyle.shared.titleFont
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.preferredMaxLayoutWidth = Self.cardWidth - 2 * Self.padding - 80
        statusLabel.font = HoverCardStyle.shared.secondaryFont
        linesLabel.maximumNumberOfLines = 6
        linesLabel.lineBreakMode = .byTruncatingTail
        linesLabel.preferredMaxLayoutWidth = Self.cardWidth - 2 * Self.padding
        icon.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.wantsLayer = true
        thumbnail.layer?.cornerRadius = Metrics.itemCornerRadius
        thumbnail.layer?.cornerCurve = .continuous
        thumbnail.layer?.masksToBounds = true
        thumbnail.layer?.contentsGravity = .resizeAspectFill
        for view in [icon, titleLabel, statusLabel, placeRow, linesLabel, thumbnail] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let p = Self.padding, iconSize = HoverCardRowView.iconSize
        let style = HoverCardStyle.shared
        let linesUnderPlace = linesLabel.topAnchor.constraint(equalTo: placeRow.bottomAnchor, constant: style.rowGap)
        linesUnderTitle = linesLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: style.titleGap)
        let thumbnailTop = thumbnail.topAnchor.constraint(equalTo: linesLabel.bottomAnchor, constant: style.mediaGap)
        let height = thumbnail.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.cardWidth),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: p),
            icon.widthAnchor.constraint(equalToConstant: iconSize),
            icon.heightAnchor.constraint(equalToConstant: iconSize),
            icon.centerYAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor, constant: -iconSize / 3),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: p),
            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Metrics.space2),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusLabel.leadingAnchor, constant: -Metrics.space2),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -p),
            statusLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            placeRow.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: style.titleGap),
            placeRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: p),
            placeRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -p),
            linesUnderPlace,
            linesLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: p),
            linesLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -p),
            thumbnailTop,
            thumbnail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: p),
            thumbnail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -p),
            thumbnail.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -p),
            height,
        ])
        self.linesUnderPlace = linesUnderPlace
        linesCollapsed = linesLabel.heightAnchor.constraint(equalToConstant: 0)
        self.thumbnailTop = thumbnailTop
        thumbnailHeight = height
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ preview: HomeLinkPreview) {
        let style = HoverCardStyle.shared
        let nextLinesFont = preview.monospaced
            ? Typography.system(.monospaced, size: Typography.caption.pointSize, weight: .regular)
            : style.secondaryFont
        let nextRowGap: CGFloat = preview.lines.isEmpty ? 0 : style.rowGap
        let nextTitleGap: CGFloat = preview.lines.isEmpty ? 0 : style.titleGap
        let nextMediaGap: CGFloat = preview.thumbnail == nil ? 0 : style.mediaGap
        if self.preview == preview,
           icon.image != nil,
           linesLabel.font == nextLinesFont,
           linesUnderPlace?.constant == nextRowGap,
           linesUnderTitle?.constant == nextTitleGap,
           thumbnailTop?.constant == nextMediaGap {
            applyColors()
            return
        }
        self.preview = preview
        let symbolImage = cachedSymbol(preview.kind.symbolName)
        if icon.image !== symbolImage { icon.image = symbolImage }
        if titleLabel.stringValue != preview.title { titleLabel.stringValue = preview.title }
        let nextStatus = preview.status ?? ""
        if statusLabel.stringValue != nextStatus { statusLabel.stringValue = nextStatus }
        if statusLabel.isHidden != nextStatus.isEmpty { statusLabel.isHidden = nextStatus.isEmpty }
        if let place = preview.place, !place.isEmpty {
            placeRow.configure(HoverCardRowContent(text: place), image: nil, truncation: .byTruncatingMiddle)
            if placeRow.isHidden { placeRow.isHidden = false }
        } else if !placeRow.isHidden {
            placeRow.isHidden = true
        }
        if linesLabel.font != nextLinesFont { linesLabel.font = nextLinesFont }
        let nextLines = preview.lines.joined(separator: "\n")
        if linesLabel.stringValue != nextLines { linesLabel.stringValue = nextLines }
        if linesLabel.isHidden != preview.lines.isEmpty { linesLabel.isHidden = preview.lines.isEmpty }
        linesCollapsed?.isActive = preview.lines.isEmpty
        // Deactivate before activating, so the two tops never both hold.
        if placeRow.isHidden { linesUnderPlace?.isActive = false } else { linesUnderTitle?.isActive = false }
        linesUnderPlace?.constant = nextRowGap
        linesUnderTitle?.constant = nextTitleGap
        linesUnderPlace?.isActive = !placeRow.isHidden
        linesUnderTitle?.isActive = placeRow.isHidden
        thumbnail.layer?.contents = preview.thumbnail
        let nextThumbHidden = preview.thumbnail == nil
        if thumbnail.isHidden != nextThumbHidden { thumbnail.isHidden = nextThumbHidden }
        thumbnailHeight?.constant = nextThumbHidden ? 0 : Self.thumbnailHeight
        thumbnailTop?.constant = nextMediaGap
        onConfigureBody?()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// Colors in the card's theme scope (the transcript's); the panel runs it on adopt and on
    /// every theme change.
    func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let primary = Palette.textPrimary
            let secondary = Palette.textSecondary
            let status = (preview?.statusTone ?? .secondary).color
            let fill = Palette.hoverFill
            let key: AppliedColorKey?
            if let pKey = ColorKey(primary),
               let sKey = ColorKey(secondary),
               let stKey = ColorKey(status),
               let fKey = ColorKey(fill) {
                key = AppliedColorKey(primary: pKey, secondary: sKey, status: stKey, fill: fKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedColorKey == key { return }
            icon.contentTintColor = secondary
            titleLabel.textColor = primary
            statusLabel.textColor = status
            linesLabel.textColor = secondary
            thumbnail.layer?.backgroundColor = Palette.hoverFill.cgColor
            appliedColorKey = key
            onApplyColors?()
        }
        placeRow.applyColors()
    }

    var reportedLines: [String] {
        guard let preview else { return [] }
        return [preview.title, preview.status, preview.place].compactMap { $0 } + preview.lines
    }
}
