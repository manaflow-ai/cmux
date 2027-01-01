public import AppKit
import CmuxNextCompat

/// The shade over the chrome around the curved main pane: the window minus
/// the pane's rounded rect, filled with black at a low alpha. It sits on
/// the window's one backdrop, under the sidebar and the titlebar (both
/// clear), so they and the gutter read as chrome and the pane as a card,
/// over an opaque or a translucent window alike. Takes no clicks.
/// Floating panes (`Metrics.floatingPanes`): the shade leaves out each
/// pane's card (`paneCards`) instead of the main pane, so the sidebar, the
/// titlebar and every gap share the one darker color and the panes keep
/// the window's own surface (Ghostty background, art and opacity).
public final class MainPaneChromeShadeView: NSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct DividerKey: Equatable {
        let bounds: NSRect
        let strength: CGFloat
        let weight: CGFloat
        let segments: [CGRect]
        let folders: [CGPath]
        let islandFolders: [CGPath]
        let fillColor: ColorKey?
    }

    private struct ShadeKey: Equatable {
        let bounds: NSRect
        let card: CGRect
        let radius: CGFloat
        let alpha: CGFloat
        let floatingPanes: Bool
        let paneCards: [PaneCard]
        let islands: [IslandCutout]
        let squareTopCorners: Bool
        let squareTopLeading: Bool
        let folders: [CGPath]
        let fillColor: ColorKey?
    }

    /// One pane island cutout in this view's coordinates (`CornerFlushChrome` Shell Islands).
    public struct IslandCutout: Equatable {
        public var card: CGRect
        public var radius: CGFloat
        public var squareTopLeading: Bool
        public var folderGeometry: FolderTabGeometry?
        public var folder: CGPath?

        public init(card: CGRect, radius: CGFloat, squareTopLeading: Bool = false,
                    folderGeometry: FolderTabGeometry? = nil, folder: CGPath? = nil) {
            self.card = card
            self.radius = radius
            self.squareTopLeading = squareTopLeading
            self.folderGeometry = folderGeometry
            self.folder = folder
        }

        var boundsWithFolder: CGRect {
            var box = card
            if let geo = folderGeometry { box = box.union(geo.rect) }
            if let path = folder { box = box.union(path.boundingBoxOfPath) }
            return box
        }
    }

    private static let noActions: [String: any CAAction] = ["path": NSNull(), "fillColor": NSNull(), "position": NSNull(), "bounds": NSNull()]
    private let shade = CAShapeLayer()
    private var card: CGRect = .zero
    private var radius: CGFloat = 0
    private var alpha: CGFloat = 0
    private var frosted = false
    /// The flush corner paints the top wedges above the content, so the shade below leaves both corners clear.
    private var squareTopCorners = false
    /// Connected Tab Sheet over a translucent/wallpaper backdrop squares only the top-leading corner when tab 1 is active.
    private var squareTopLeading = false
    /// Per-pane island cutouts when Shell Islands is active (every split pane is its own card in the outer shell).
    private var islands: [IslandCutout] = []
    /// The selected folder tabs of the top row (``update(card:radius:alpha:squareTopCorners:folders:)``).
    private var folders: [CGPath] = []
    /// The tab row's divider (``update(card:radius:alpha:squareTopCorners:folders:dividers:)``): its segments, each a
    /// line of no height.
    private var dividers: [CGRect] = []
    /// The divider's line, in `Palette.chromeDivider` at ``Metrics/tabRowDividerStrength``, less the folders.
    private let dividerLayer = CAShapeLayer()
    private var cardsObservation: AnyObject?
    /// Repaints the divider on a live change to `chrome.dividerStrength` or `chrome.tabRowDivider` (Debug Settings), as the update and the
    /// appearance do.
    private var dividerStrengthWatch: Task<Void, Never>?
    private var appliedDividerKey: DividerKey?
    private var appliedShadeKey: ShadeKey?
    var dividerRebuildCount = 0
    var shadeRebuildCount = 0
    /// The shown workspace's pane cards; a sync of theirs reshapes the shade.
    public weak var paneCards: (any PaneCardSource)? {
        didSet {
            if paneCards !== oldValue {
                cardsObservation = paneCards?.observePaneCards { [weak self] in
                    if Metrics.floatingPanes { self?.rebuild() }
                }
            }
            rebuild()
        }
    }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        shade.fillRule = .evenOdd
        shade.actions = Self.noActions
        layer?.addSublayer(shade)
        dividerLayer.fillRule = .evenOdd
        dividerLayer.actions = Self.noActions
        layer?.addSublayer(dividerLayer)
        dividerStrengthWatch = Task { [weak self] in
            for await _ in ObservationStream({ (ChromeTunables.dividerStrength.value, ChromeTunables.tabRowDivider.value) }) { self?.rebuild() }
        }
    }

    // The watch is Sendable and cancels from any thread (`GlassModeWatch`'s deinit).
    nonisolated deinit {
        dividerStrengthWatch?.cancel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The window resized (its autoresizing frame may land after the card's
    /// in the same pass): the path follows these bounds.
    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        rebuild()
    }

    /// Shades everything but `card` (this view's coordinates); no shade when
    /// `alpha` is 0.
    /// `squareTopCorners`: the top corners are shaded by `CornerFlushChrome`, not this layer.
    /// `folders`: the selected folder tabs of the top row, in this view's coordinates (`CornerFlushChrome`).
    /// The shade leaves them out as it leaves out the card, so each folder tab shows the window's backdrop
    /// exactly as the content it opens does (``Palette/folderTabFill``).
    /// `dividers`: the tab row's bottom edge as lines of no height (`CornerFlushChrome.dividerLine`, less the panes
    /// whose toolbar meets their tabs), or none. It draws a hairline there in `Palette.separator` at
    /// ``Metrics/tabRowDividerStrength`` (nothing at the full title area contrast), less the folder tabs, so the line
    /// runs under the unselected tabs only.
    public func update(card: CGRect, radius: CGFloat, alpha: CGFloat, squareTopCorners: Bool = false,
                       squareTopLeading: Bool = false, frosted: Bool = false, folders: [CGPath] = [],
                       dividers: [CGRect] = [], islands: [IslandCutout] = []) {
        guard card != self.card || radius != self.radius || alpha != self.alpha || frosted != self.frosted
            || squareTopCorners != self.squareTopCorners || squareTopLeading != self.squareTopLeading
            || folders != self.folders || dividers != self.dividers || islands != self.islands
            || shade.frame != bounds || Metrics.floatingPanes else { return }
        self.card = card
        self.radius = radius
        self.alpha = alpha
        self.frosted = frosted
        self.squareTopCorners = squareTopCorners
        self.squareTopLeading = squareTopLeading
        self.folders = folders
        self.dividers = dividers
        self.islands = islands
        rebuild()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild()
    }

    /// The divider's line: `Metrics.dividerThickness` above each of `dividers` (maxY is the top, so it sits in the tab row),
    /// less the folder tabs; nil when there is no divider or the title area contrast leaves it no strength.
    private func rebuildDivider() {
        let strength = Metrics.tabRowDividerStrength
        let segments = dividers.filter { !$0.isNull && $0.width > 0 }
        let weight = Metrics.lineWidth(Metrics.dividerThickness)
        let islandFolders = islands.compactMap(\.folder)
        let resolvedFill: NSColor? = !segments.isEmpty && strength > 0
            ? performWithTheme {
                let ink = Palette.chromeDivider
                return ink.withAlphaComponent(ink.alphaComponent * strength)
            }
            : nil
        let key = DividerKey(
            bounds: bounds,
            strength: strength,
            weight: weight,
            segments: segments,
            folders: folders,
            islandFolders: islandFolders,
            fillColor: resolvedFill.map(ColorKey.init)
        )
        guard appliedDividerKey != key else { return }
        appliedDividerKey = key
        dividerRebuildCount += 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if dividerLayer.frame != bounds { dividerLayer.frame = bounds }
        guard let resolvedFill else {
            dividerLayer.path = nil
            return
        }
        // The split panes' and the sidebar's line weight (`Metrics.dividerThickness`), so the three dividers match.
        let rects = CGMutablePath()
        for segment in segments { rects.addRect(CGRect(x: segment.minX, y: segment.minY, width: segment.width, height: weight)) }
        var line: CGPath = rects
        for folder in folders { line = line.subtracting(folder) }
        for folder in islandFolders { line = line.subtracting(folder) }
        dividerLayer.path = line
        // In the window's theme scope, as the split lines and the tab separators read it: a workspace-specific theme's
        // divider, not the app theme's (#41989 F1).
        dividerLayer.fillColor = resolvedFill.cgColor
    }

    private func rebuild() {
        rebuildDivider()
        let floatingPanes = Metrics.floatingPanes
        let liveCards: [PaneCard] = floatingPanes
            ? (paneCards?.paneCardsInWindow ?? []).map { PaneCard(rect: convert($0.rect, from: nil), radius: $0.radius) }
            : []
        let active = alpha > 0 && !card.isEmpty
        let resolvedFill: NSColor? = active
            ? performWithTheme { Metrics.chromeFrameInk(frosted: frosted).withAlphaComponent(alpha) }
            : nil
        let key = ShadeKey(
            bounds: bounds,
            card: card,
            radius: radius,
            alpha: alpha,
            floatingPanes: floatingPanes,
            paneCards: liveCards,
            islands: islands,
            squareTopCorners: squareTopCorners,
            squareTopLeading: squareTopLeading,
            folders: folders,
            fillColor: resolvedFill.map(ColorKey.init)
        )
        guard appliedShadeKey != key else { return }
        appliedShadeKey = key
        shadeRebuildCount += 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if shade.frame != bounds { shade.frame = bounds }
        guard let resolvedFill else {
            shade.path = nil
            return
        }
        // Floating panes leave out each pane's card (content with no panes yet,
        // a loading workspace or a top page, keeps the main pane's card), as one union so holes
        // that overlap mid-motion stay unshaded.
        let outerPath: CGPath
        if floatingPanes, !liveCards.isEmpty {
            let cut = liveCards.reduce(CGMutablePath()) { union, card in
                let rect = card.rect, corner = min(card.radius, rect.width / 2, rect.height / 2)
                let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
                return (union.isEmpty ? path : union.union(path)).mutableCopy() ?? union
            }
            // The card clips its panes: a pane wider than the card cuts no shade past its edge.
            let corner = min(radius, card.width / 2, card.height / 2)
            let visible = cut.intersection(CGPath(roundedRect: card, cornerWidth: corner, cornerHeight: corner, transform: nil))
            outerPath = CGPath(rect: bounds, transform: nil).subtracting(visible)
        } else if !islands.isEmpty {
            // Fast zero-CSG path (99.9% of frames): when islands do not overlap and no gooey/sidebar CGPath
            // needs boolean union, add each analytical island contour directly into an even-odd path.
            var needsBoolean = !folders.isEmpty
            if !needsBoolean {
                for i in 0..<islands.count {
                    if islands[i].folder != nil { needsBoolean = true; break }
                    let boxI = islands[i].boundsWithFolder
                    for j in (i + 1)..<islands.count where boxI.intersects(islands[j].boundsWithFolder) {
                        needsBoolean = true; break
                    }
                    if needsBoolean { break }
                }
            }
            if !needsBoolean {
                let path = CGMutablePath()
                path.addRect(bounds)
                for island in islands where !island.card.isEmpty {
                    path.addPath(CornerFlushChrome.islandPath(card: island.card, radius: island.radius,
                                                              squareTopLeading: island.squareTopLeading,
                                                              folder: island.folderGeometry))
                }
                outerPath = path
            } else {
                var hole: CGPath?
                for island in islands where !island.card.isEmpty {
                    var shape = CornerFlushChrome.islandPath(card: island.card, radius: island.radius,
                                                             squareTopLeading: island.squareTopLeading,
                                                             folder: island.folderGeometry)
                    if let folder = island.folder { shape = shape.union(folder) }
                    hole = hole.map { $0.union(shape) } ?? shape
                }
                for folder in folders { hole = hole.map { $0.union(folder) } ?? folder }
                outerPath = hole.map { CGPath(rect: bounds, transform: nil).subtracting($0) } ?? CGPath(rect: bounds, transform: nil)
            }
        } else if squareTopCorners || squareTopLeading || !folders.isEmpty {
            let corner = min(radius, card.width / 2, card.height / 2)
            var hole = CGPath(roundedRect: card, cornerWidth: corner, cornerHeight: corner, transform: nil)
            if squareTopCorners {
                hole = hole.union(CGPath(rect: CGRect(x: card.minX, y: card.maxY - corner, width: corner, height: corner), transform: nil))
                    .union(CGPath(rect: CGRect(x: card.maxX - corner, y: card.maxY - corner, width: corner, height: corner), transform: nil))
            } else if squareTopLeading, corner > 0 {
                hole = hole.union(CGPath(rect: CGRect(x: card.minX, y: card.maxY - corner, width: corner, height: corner), transform: nil))
            }
            // One union per selected folder: a strip per top-row pane, so a handful at most.
            for folder in folders { hole = hole.union(folder) }
            outerPath = CGPath(rect: bounds, transform: nil).subtracting(hole)
        } else {
            let path = CGMutablePath()
            path.addRect(bounds)
            let corner = min(radius, card.width / 2, card.height / 2)
            path.addRoundedRect(in: card, cornerWidth: corner, cornerHeight: corner)
            outerPath = path
        }
        shade.path = outerPath
        // Over dark wallpapers: black recess (`chromeFrameInk(frosted: true)`); otherwise Subtle Tone's ink.
        shade.fillColor = resolvedFill.cgColor
    }
}

/// One pane's card on the window: its rect in window coordinates and its
/// corner radius (`MainPaneChromeShadeView.paneCards`).
public nonisolated struct PaneCard: Equatable, Sendable {
    public var rect: CGRect
    public var radius: CGFloat

    public init(rect: CGRect, radius: CGFloat) {
        self.rect = rect
        self.radius = radius
    }
}

/// What shows the panes of a window's workspace (the layout root): their
/// cards as displayed now, and a callback whenever they move.
@MainActor
public protocol PaneCardSource: AnyObject {
    var paneCardsInWindow: [PaneCard] { get }
    /// Calls `block` after the panes moved; lives as long as the result.
    func observePaneCards(_ block: @escaping () -> Void) -> AnyObject
}
