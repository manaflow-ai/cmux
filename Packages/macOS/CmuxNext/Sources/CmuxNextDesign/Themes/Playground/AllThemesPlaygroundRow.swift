import AppKit
import CmuxNextDesignTokens

/// One theme in ``AllThemesPlaygroundView``: its name, mode and failing count in its foreground,
/// then each sample as a chip of its ground with its ink ("Aa" for text, a dot for a mark) and
/// the contrast; a failing chip is ringed red, and hovering a chip shows what it samples.
///
/// The row draws itself (one layer, no subviews per chip) from a value snapshot of its entry.
final class AllThemesPlaygroundRow: NSView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("cmux.allThemesPlayground.row")

    /// The row's side margin in the table, the list's padding.
    static let margin: CGFloat = 12
    /// The padding inside the row's rounded ground.
    static let padding: CGFloat = 8
    /// The name column's width.
    static let labelWidth: CGFloat = 170
    /// The space between the name column and the chips.
    static let gap: CGFloat = 10
    /// A chip's size.
    static let chip = NSSize(width: 44, height: 34)
    /// The space between chips, across and down.
    static let chipSpacing: CGFloat = 4

    struct GroundPathKey: Equatable {
        let rect: NSRect
        let radius: CGFloat
    }

    struct ChipPathsKey: Equatable {
        let frames: [NSRect]
        let radius: CGFloat
    }

    private struct RenderCacheKey: Equatable {
        let entry: AllThemesPlaygroundEntry
        let nameFont: NSFont
        let captionFont: NSFont
        let contrastFont: NSFont
        let sampleFont: NSFont
    }

    private struct CachedLabelLine {
        let attributed: NSAttributedString
        let height: CGFloat
    }

    private struct CachedChip {
        let surfaceColor: NSColor
        let inkColor: NSColor
        let contrast: NSAttributedString
        let contrastSize: NSSize
        let mark: NSAttributedString?
        let markSize: NSSize
        let isText: Bool
        let passes: Bool
    }

    private struct RenderCache {
        let key: RenderCacheKey
        let backgroundColor: NSColor
        let errorRingColor: NSColor
        let labels: [CachedLabelLine]
        let chips: [CachedChip]
    }

    /// The theme the row shows.
    var entry: AllThemesPlaygroundEntry? {
        didSet {
            guard entry != oldValue else { return }
            if entry == nil { renderCache = nil }
            placeChips()
        }
    }

    /// The chip frames of the last layout, in the row's coordinates (top-left origin).
    private(set) var chipFrames: [NSRect] = []
    private(set) var cachedGroundPath: (key: GroundPathKey, path: NSBezierPath)?
    private(set) var cachedChipPaths: (key: ChipPathsKey, chips: [(fill: NSBezierPath, ring: NSBezierPath)])?
    private var renderCache: RenderCache?
    var onBuildRenderCache: (@MainActor () -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    // MARK: Layout

    /// The chips across one line in a row `width` wide.
    static func chipsPerLine(width: CGFloat) -> Int {
        let grid = width - 2 * margin - 2 * padding - labelWidth - gap
        return max(1, Int((grid + chipSpacing) / (chip.width + chipSpacing)))
    }

    /// The height of `entry`'s row in a table `width` wide: the taller of the name column and the
    /// chip grid, plus the padding.
    @MainActor static func height(of entry: AllThemesPlaygroundEntry, width: CGFloat) -> CGFloat {
        let perLine = chipsPerLine(width: width)
        let lines = (entry.samples.count + perLine - 1) / perLine
        let grid = lines == 0 ? 0 : CGFloat(lines) * chip.height + CGFloat(lines - 1) * chipSpacing
        return max(labelHeight, grid) + 2 * padding
    }

    /// The name column's height: the name and two caption lines, two points apart.
    @MainActor private static var labelHeight: CGFloat {
        lineHeight(nameFont) + 2 * lineHeight(captionFont) + 4
    }

    @MainActor private static var nameFont: NSFont { Typography.system(size: TypeScale.body, weight: .semibold) }
    @MainActor private static var captionFont: NSFont { Typography.system(size: TypeScale.caption) }
    @MainActor private static var contrastFont: NSFont { Typography.system(.monospacedDigit, size: TypeScale.caption) }
    @MainActor private static var sampleFont: NSFont { Typography.system(size: TypeScale.body) }

    private static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let rewraps = newSize.width != frame.width
        super.setFrameSize(newSize)
        if rewraps { placeChips() }
    }

    /// Places the chips for the row's width and points each chip's tooltip at its sample.
    private func placeChips() {
        needsDisplay = true
        guard let entry else {
            chipFrames = []
            setThemedToolTipRegions([])
            return
        }
        let perLine = Self.chipsPerLine(width: bounds.width)
        let originX = Self.margin + Self.padding + Self.labelWidth + Self.gap
        chipFrames = entry.samples.indices.map { index in
            let column = index % perLine
            let line = index / perLine
            return NSRect(x: originX + CGFloat(column) * (Self.chip.width + Self.chipSpacing),
                          y: Self.padding + CGFloat(line) * (Self.chip.height + Self.chipSpacing),
                          width: Self.chip.width, height: Self.chip.height)
        }
        setThemedToolTipRegions(zip(chipFrames, entry.samples).map { ($0, AllThemesPlaygroundStrings.sampleHelp($1)) })
    }

    // MARK: Drawing

    private func groundPath(for rect: NSRect, radius: CGFloat) -> NSBezierPath {
        let key = GroundPathKey(rect: rect, radius: radius)
        if let cached = cachedGroundPath, cached.key == key { return cached.path }
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        cachedGroundPath = (key, path)
        return path
    }

    private func chipPaths(radius: CGFloat) -> [(fill: NSBezierPath, ring: NSBezierPath)] {
        let key = ChipPathsKey(frames: chipFrames, radius: radius)
        if let cached = cachedChipPaths, cached.key == key { return cached.chips }
        let ringRadius = max(0, radius - 1)
        let chips = chipFrames.map { frame -> (fill: NSBezierPath, ring: NSBezierPath) in
            let fill = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
            let ring = NSBezierPath(roundedRect: frame.insetBy(dx: 1, dy: 1), xRadius: ringRadius, yRadius: ringRadius)
            ring.lineWidth = 2
            return (fill, ring)
        }
        cachedChipPaths = (key, chips)
        return chips
    }

    private func resolvedRenderCache(for entry: AllThemesPlaygroundEntry) -> RenderCache {
        let nameFont = Self.nameFont
        let captionFont = Self.captionFont
        let contrastFont = Self.contrastFont
        let sampleFont = Self.sampleFont
        let key = RenderCacheKey(
            entry: entry,
            nameFont: nameFont,
            captionFont: captionFont,
            contrastFont: contrastFont,
            sampleFont: sampleFont
        )
        if let renderCache, renderCache.key == key {
            return renderCache
        }
        onBuildRenderCache?()
        let ink = entry.foreground.withAlpha(1).nsColor
        let nameHeight = Self.lineHeight(nameFont)
        let captionHeight = Self.lineHeight(captionFont)
        let failureCount = entry.failures.count
        let labels: [CachedLabelLine] = [
            CachedLabelLine(
                attributed: NSAttributedString(string: entry.name, attributes: [.font: nameFont, .foregroundColor: ink]),
                height: nameHeight
            ),
            CachedLabelLine(
                attributed: NSAttributedString(
                    string: entry.isDark ? AllThemesPlaygroundStrings.dark : AllThemesPlaygroundStrings.light,
                    attributes: [.font: captionFont, .foregroundColor: ink]
                ),
                height: captionHeight
            ),
            CachedLabelLine(
                attributed: NSAttributedString(
                    string: AllThemesPlaygroundStrings.failing(failureCount),
                    attributes: [.font: captionFont, .foregroundColor: ink.withAlphaComponent(failureCount == 0 ? 0.6 : 1)]
                ),
                height: captionHeight
            ),
        ]
        let chips: [CachedChip] = entry.samples.map { sample in
            let chipInk = sample.ink.nsColor
            let contrast = NSAttributedString(
                string: String(format: "%.1f", sample.contrast),
                attributes: [.font: contrastFont, .foregroundColor: chipInk]
            )
            let isText = sample.minimum >= ThemeTokens.minimumTextContrast
            let mark: NSAttributedString? = isText
                ? NSAttributedString(string: "Aa", attributes: [.font: sampleFont, .foregroundColor: chipInk])
                : nil
            return CachedChip(
                surfaceColor: sample.surface.nsColor,
                inkColor: chipInk,
                contrast: contrast,
                contrastSize: contrast.size(),
                mark: mark,
                markSize: mark?.size() ?? .zero,
                isText: isText,
                passes: sample.passes
            )
        }
        let cache = RenderCache(
            key: key,
            backgroundColor: entry.background.withAlpha(1).nsColor,
            errorRingColor: StatusDotHue.error.hue(isDark: false).nsColor,
            labels: labels,
            chips: chips
        )
        renderCache = cache
        return cache
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let entry else { return }
        let cache = resolvedRenderCache(for: entry)
        let ground = NSRect(x: Self.margin, y: 0, width: max(0, bounds.width - 2 * Self.margin), height: bounds.height)
        cache.backgroundColor.setFill()
        groundPath(for: ground, radius: Metrics.surfaceCornerRadius).fill()
        drawLabels(cache.labels, in: ground)
        let paths = chipPaths(radius: Metrics.controlCornerRadius)
        let ctx = NSGraphicsContext.current?.cgContext
        for index in 0 ..< min(chipFrames.count, cache.chips.count) {
            let frame = chipFrames[index]
            guard frame.intersects(dirtyRect) else { continue }
            drawChip(cache.chips[index], errorRingColor: cache.errorRingColor, in: frame, paths: paths[index], context: ctx)
        }
    }

    private func drawLabels(_ lines: [CachedLabelLine], in ground: NSRect) {
        var y = Self.padding
        let x = ground.minX + Self.padding
        for line in lines {
            line.attributed.draw(
                with: NSRect(x: x, y: y, width: Self.labelWidth, height: line.height),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
            y += line.height + 2
        }
    }

    private func drawChip(_ chip: CachedChip, errorRingColor: NSColor, in frame: NSRect,
                          paths: (fill: NSBezierPath, ring: NSBezierPath), context: CGContext?) {
        chip.surfaceColor.setFill()
        paths.fill.fill()
        let markHeight = chip.isText ? chip.markSize.height : 14
        // The mark over the contrast, one point apart, centered in the chip.
        var y = frame.midY - (markHeight + 1 + chip.contrastSize.height) / 2
        if let mark = chip.mark {
            mark.draw(at: NSPoint(x: frame.midX - chip.markSize.width / 2, y: y))
        } else if let context {
            context.setFillColor(chip.inkColor.cgColor)
            context.fillEllipse(in: CGRect(x: frame.midX - 4, y: y + 3, width: 8, height: 8))
        } else {
            chip.inkColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: frame.midX - 4, y: y + 3, width: 8, height: 8)).fill()
        }
        y += markHeight + 1
        chip.contrast.draw(at: NSPoint(x: frame.midX - chip.contrastSize.width / 2, y: y))
        guard !chip.passes else { return }
        errorRingColor.setStroke()
        paths.ring.stroke()
    }
}
