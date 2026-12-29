import AppKit
import CmuxNextDesign

/// The pane space a terminal does not use while another view sets its grid ("Sized for"): classic's
/// hatch (`TerminalSizeBoundsOverlayView`), 0.5 pt lines rising at 45° every 8 pt in the split
/// divider's color at 60%, and a 1 pt divider-colored border on the grid's sides that face it. As in
/// classic, the divider color comes from the terminal background under the hatch (``ground``), as
/// Ghostty's `split-divider-color` does, not from the app's appearance: a light app over a dark
/// terminal theme still shows it. A user's split divider color (`surfaces.splitDivider`) wins.
///
/// Drawn by Core Animation, never in `draw(_:)`: one shape layer holds the lines for a size rounded
/// up to ``pathQuantum`` (rebuilt only when the pane grows past it), and an even-odd mask cuts the grid
/// out of it, so a resize or a grid change moves two small paths and redraws nothing per frame.
/// Takes no clicks.
final class TerminalSizeHatchView: NSView {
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

    private struct AppliedThemeKey: Equatable {
        let line: ColorKey
        let scale: CGFloat
    }

    private struct GeometryKey: Equatable {
        let grid: CGRect
        let bounds: CGRect
    }

    /// The lines' horizontal spacing (classic's 8 pt).
    static let spacing: CGFloat = 8
    /// The lines' width (classic's 0.5 pt).
    static let lineWidth: CGFloat = 0.5
    /// The hatch's opacity over the divider color (classic's `BonsplitSizingChromePalette.hatchOpacity`).
    static let hatchOpacity: CGFloat = 0.6
    /// The line path covers the view's size rounded up to this, so most resizes reuse it.
    static let pathQuantum: CGFloat = 512

    private let lines = CAShapeLayer()
    private let hole = CAShapeLayer()
    private let border = CAShapeLayer()
    private var linesSize: CGSize = .zero
    private var appliedThemeKey: AppliedThemeKey?
    private var cachedGeometryPaths: (key: GeometryKey, hole: CGPath, border: CGPath)?
    var onApplyThemeColors: (@MainActor () -> Void)?
    var onBuildGeometryPaths: (@MainActor () -> Void)?
    /// The grid's rect in this view (y up), nil while hidden.
    private(set) var gridRect: CGRect?
    /// The terminal background under the hatch; the host sets it whenever it paints its background.
    var ground: CGColor? {
        didSet { if ground != oldValue { applyThemeColors() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        let still: [String: any CAAction] = ["path": NSNull(), "strokeColor": NSNull(), "hidden": NSNull(),
                                             "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        for shape in [lines, hole, border] { shape.actions = still }
        lines.fillColor = nil
        lines.lineWidth = Self.lineWidth
        hole.fillRule = .evenOdd
        hole.fillColor = NSColor.black.cgColor
        lines.mask = hole
        border.fillColor = nil
        border.lineWidth = 1
        layer?.addSublayer(lines)
        layer?.addSublayer(border)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeColors()
    }

    private(set) var lastLaidOut: (grid: CGRect, bounds: CGRect)?

    /// Hatches this view outside `grid` (in this view, y up); nil hides it.
    func show(grid: CGRect?) {
        gridRect = grid
        guard let grid else {
            lastLaidOut = nil
            if !isHidden { isHidden = true }
            return
        }
        let bounds = self.bounds
        if !isHidden, let last = lastLaidOut, last.grid == grid, last.bounds == bounds {
            return
        }
        if isHidden { isHidden = false }
        let needed = CGSize(width: Self.quantized(bounds.width), height: Self.quantized(bounds.height))
        if needed.width > linesSize.width || needed.height > linesSize.height {
            linesSize = CGSize(width: max(needed.width, linesSize.width), height: max(needed.height, linesSize.height))
            lines.path = Self.linesPath(size: linesSize)
        }
        let linesFrame = CGRect(origin: .zero, size: linesSize)
        if lines.frame != linesFrame { lines.frame = linesFrame }
        if hole.frame != lines.bounds { hole.frame = lines.bounds }
        if border.frame != bounds { border.frame = bounds }
        let key = GeometryKey(grid: grid, bounds: bounds)
        if let cached = cachedGeometryPaths, cached.key == key {
            if hole.path !== cached.hole { hole.path = cached.hole }
            if border.path !== cached.border { border.path = cached.border }
        } else {
            let mask = CGMutablePath()
            mask.addRect(bounds)
            mask.addRect(grid)
            let borderPath = Self.borderPath(grid: grid, in: bounds)
            hole.path = mask
            border.path = borderPath
            cachedGeometryPaths = (key, mask, borderPath)
            onBuildGeometryPaths?()
        }
        lastLaidOut = (grid, bounds)
    }

    func applyThemeColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let divider = Palette.surfaceOverride(.splitDivider)
                ?? ground.flatMap(NSColor.init(cgColor:)).map(Self.divider(over:))
                ?? Palette.separator
            let line = divider.usingColorSpace(.sRGB) ?? divider
            let key = ColorKey(line).map { AppliedThemeKey(line: $0, scale: scale) }
            if let key, appliedThemeKey == key { return }
            lines.strokeColor = line.withAlphaComponent(line.alphaComponent * Self.hatchOpacity).cgColor
            border.strokeColor = line.cgColor
            appliedThemeKey = key
            onApplyThemeColors?()
        }
    }

    /// Ghostty's default split divider over `ground`: its brightness lowered 8% on a light ground, 40% on a dark one.
    static func divider(over ground: NSColor) -> NSColor {
        let rgb = ground.usingColorSpace(.sRGB) ?? ground
        let luminance = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        var (hue, saturation, brightness, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        rgb.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let darken: CGFloat = luminance > 0.5 ? 0.08 : 0.4
        return NSColor(colorSpace: .sRGB, hue: hue, saturation: saturation, brightness: min(brightness * (1 - darken), 1), alpha: alpha)
    }

    private static func quantized(_ length: CGFloat) -> CGFloat {
        max(pathQuantum, (length / pathQuantum).rounded(.up) * pathQuantum)
    }

    /// Lines rising at 45° every ``spacing`` points across `size` (y up), starting left of it so the
    /// whole rect is covered.
    static func linesPath(size: CGSize) -> CGPath {
        let path = CGMutablePath()
        var x = -size.height
        while x < size.width {
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x + size.height, y: size.height))
            x += spacing
        }
        return path
    }

    /// A 1 pt line on the grid's sides that face hatch (classic draws none on a side flush with the pane).
    static func borderPath(grid: CGRect, in bounds: CGRect) -> CGPath {
        let path = CGMutablePath()
        let edge = grid.insetBy(dx: 0.5, dy: 0.5)
        if grid.maxX < bounds.maxX - 0.5 {
            path.move(to: CGPoint(x: edge.maxX, y: max(edge.minY, bounds.minY)))
            path.addLine(to: CGPoint(x: edge.maxX, y: min(edge.maxY, bounds.maxY)))
        }
        if grid.minY > bounds.minY + 0.5 {
            path.move(to: CGPoint(x: max(edge.minX, bounds.minX), y: edge.minY))
            path.addLine(to: CGPoint(x: min(edge.maxX, bounds.maxX), y: edge.minY))
        }
        return path
    }
}
