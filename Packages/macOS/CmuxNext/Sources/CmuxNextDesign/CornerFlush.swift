public import AppKit
public import CmuxNextDesignTokens
public import CmuxTheme

/// The flush corner (`appearance.cornerFlush`, overridden by the Debug Settings tunable `chrome.cornerFlush`;
/// Thunderdome round 2, direction A).
///
/// Leo, 2026-11-05: the top area is the implicit top bar of everything, and the sidebar and the
/// tabs must look like they come from one place. Under a flush value the sidebar, the titlebar
/// row and every tab strip are one frame surface, and the content below the top tab row is one
/// rounded card in it (the "glass frame, another glass frame" he liked in round 1). The selected
/// tab is drawn in the card's own color and runs down into the card, and each strip's first tab
/// starts exactly on its pane's leading edge. So when the first tab of the top-left pane is
/// selected, the card's left edge (the divider beside the sidebar) runs straight up into that
/// tab and curves once, at the tab's top corner: one continuous edge, with no straight line that
/// then curves away and no concave foot that ends in a point. The sidebar's `+`, the window
/// buttons and the tabs share one center line.
///
/// The default is `flush`, no goo, over the stock chrome (``defaultFits``): the selected tab runs into
/// the card with no fillets (Leo, 2026-11-13: "lawrence wanted no goo by default"). `flush-goo`, the
/// folder tab with fillets (Leo, 2026-11-10: "morph it in as like, you know how folder tabs look"),
/// is one `appearance.cornerFlush` choice away, which a theme file or a setup may set too. Compact density
/// keeps the pill under every value. `off` keeps the older pill look.
public nonisolated enum CornerFlush: String, Sendable, CaseIterable, Codable, TunableChoice {
    /// The older corner: the selected tab is a gray pill on the frame.
    case off
    /// The card sits one grid step (4 pt) inside the frame on every side.
    case flush
    /// No gap on the sidebar's side: the card's left edge is the sidebar's edge.
    case tight = "flush-tight"
    /// `flush`, and the selected tab meets the card through concave fillets, tangent to both, the
    /// way two drops of water merge (Leo: "the surface tension of water").
    case goo = "flush-goo"

    public var tunableTitle: String {
        // Read by the Debug Settings menu only, so no cache.
        DesignCore.value("tokens.corner_flush_values", as: [CornerFlushValueInfo].self, else: [])
            .first { $0.value == self }?.title ?? rawValue
    }

    public static let tunable = Tunable<CornerFlush>.choice(
        "chrome.cornerFlush", .sidebar, "Corner flush",
        help: "Thunderdome r2 A: the sidebar, the titlebar and the tab strips are one frame around a rounded content card; the selected tab is the card's color and runs into it, and each strip's first tab starts on its pane's edge, so the sidebar's edge rises straight into the first tab. Compact density keeps the pill. The default is flush, no goo, over the stock chrome; goo adds the folder tab's fillets. Off: the gray pill. A pick here overrides the appearance.cornerFlush setting.",
        default: .flush, code: "CornerFlush.tunable")

    /// The value in effect: `off` at compact density, which keeps the pill; else a Debug Settings
    /// value, else `appearance.cornerFlush` when set (``chosen``), else the default where the default
    /// chrome fits it (``defaultFits``), else `off`.
    @MainActor public static var current: CornerFlush { Metrics.memo.cornerFlush.value { uncachedCurrent } }
    @MainActor private static var uncachedCurrent: CornerFlush { currentReply.current }

    /// The value picked rather than defaulted: a Debug Settings pick of `chrome.cornerFlush` (DEV and NIGHTLY
    /// only; it overrides the setting there), else `appearance.cornerFlush` (cmux-next.json, a theme file or a
    /// setup; Leo, 2026-11-18: the gooey look "we have as a toggle maybe, and we can like do more stuff with
    /// that"). Either draws over any chrome; nil leaves the default to ``defaultFits``.
    /// Gooey tabs (`appearance.gooeyTabs` subtle or full) pick flush-goo ahead of both, as an effective value that
    /// never writes the corner setting.
    @MainActor static var chosen: CornerFlush? { currentReply.chosen }

    /// The default draws over the shipped window styles (`flat`, `flat-no-border`, `shell`, `connected-tab-sheet`),
    /// with tabs on top and above a page's toolbar, no vertical tabs, no user `layout.*` pane overrides,
    /// and no Debug Settings main pane override.
    @MainActor static var defaultFits: Bool {
        var request = defaultFitsRequest
        if Metrics.memo.core.value("tokens.corner_flush_default_fits", request, as: Bool.self, else: false) {
            return true
        }
        // Fallback while a pinned CCmuxAppFFI only accepts "flat"|"default" in corner_flush_default_fits.
        request.chromeStyle = "flat"
        return Metrics.memo.core.value("tokens.corner_flush_default_fits", request, as: Bool.self, else: false)
    }

    /// Whether the recessed four-sided shell (`shell` or `connected-tab-sheet`) is active right now.
    @MainActor public static var isShellActive: Bool {
        current.isOn && DesignSettings.shared.chromeStyle.drawsShell
    }

    /// The flush corner was picked (Debug Settings or `appearance.cornerFlush`), not taken by default, and
    /// draws (compact keeps the pill): only then does it replace the sidebar's edge line, which
    /// `sidebar.border` sets otherwise.
    @MainActor public static var isChosen: Bool { currentReply.isChosen }

    public var isOn: Bool { self != .off }

    /// Whether the sidebar's selected row flares into the card as the selected tab does: under `flush-goo` on a block
    /// `appearance.tabShape` (rounded keeps every row a capsule). Leo, 2026-11-18: "the "gooey" is each tab looking
    /// like it's morphing into the visible pane", the vertical ones in the sidebar too.
    @MainActor public static var sidebarRowFlows: Bool {
        Metrics.memo.core.value("tokens.corner_flush_sidebar_row_flows", CornerFlushRowFlowsRequest(
            current: current, tabShapeRunsIntoCard: DesignSettings.shared.tabShape.runsIntoCard), as: Bool.self, else: false)
    }

    /// The radius of the concave fillets where the selected tab meets the card (`flush-goo` or
    /// Connected Tab Sheet); 0 for Flat and Shell unless `flush-goo` is explicitly chosen.
    @MainActor public var feetRadius: CGFloat {
        guard isOn else { return 0 }
        return DesignSettings.shared.chromeStyle.drawsShell
            ? max(metrics.feetRadius, TabLayoutStyle.current.feetRadius)
            : metrics.feetRadius
    }

    /// The card's radius in a window with square corners (fullscreen, borderless): 11 pt in Shell / Connected Tab
    /// Sheet, and the concentric window card radius (12 pt on macOS 26) in Flat / Flat (No Border).
    @MainActor public var cardRadius: CGFloat {
        guard isOn else { return 0 }
        return DesignSettings.shared.chromeStyle.drawsShell
            ? TabLayoutStyle.current.cardCornerRadius(windowCornerRadius: 0)
            : metrics.cardRadius
    }

    /// The frame's gap around the card (window edges: 5 pt in Shell / Connected Tab Sheet, 4 pt in Flat).
    @MainActor public var gap: CGFloat {
        guard isOn else { return 0 }
        return DesignSettings.shared.chromeStyle.drawsShell ? TabLayoutStyle.current.bezelInset : metrics.gap
    }

    /// The gap on the sidebar's side of the card: 0 in Shell / Connected Tab Sheet (and `flush-tight`) so the
    /// card meets the sidebar cleanly without a double gutter; `metrics.sidebarGap - sidebarBorderWidth` (3 pt
    /// with the 1 pt sidebar line) in Flat / Flat (No Border) so Auto Layout stays on whole points and matches
    /// the visual margin on the right and bottom window edges.
    @MainActor public var sidebarGap: CGFloat? {
        guard isOn else { return nil }
        if DesignSettings.shared.chromeStyle.drawsShell || self == .tight { return 0 }
        return max(0, (metrics.sidebarGap ?? metrics.gap) - Metrics.sidebarBorderWidth)
    }

    /// The frame's shade over the card's surface: the main pane's separate-surface shade, so the
    /// card reads on any theme.
    @MainActor public func shade(isDark: Bool) -> CGFloat {
        let request = CornerFlushShadeRequest(
            isDark: isDark, shadeDark: ChromeTunables.mainPaneShadeDark.value, shadeLight: ChromeTunables.mainPaneShadeLight.value)
        return Metrics.memo.core.value("tokens.corner_flush_shade", request, as: CGFloat.self, else: CGFloat(isDark ? request.shadeDark : request.shadeLight))
    }
}

/// Analytical geometry of a selected connected folder tab in a target unflipped view's coordinates.
/// Lets ``MainPaneChromeShadeView`` and ``CornerFlushChrome`` trace island cutouts and rims in one
/// zero-CSG pass (`CGMutablePath` arcs) instead of running `CGPath.union`/`subtracting` every frame.
public nonisolated struct FolderTabGeometry: Equatable, Sendable {
    public var rect: CGRect
    public var cornerRadius: CGFloat
    public var feetRadius: CGFloat
    public var skipsLeadingFoot: Bool

    public init(rect: CGRect, cornerRadius: CGFloat, feetRadius: CGFloat, skipsLeadingFoot: Bool) {
        self.rect = rect
        self.cornerRadius = cornerRadius
        self.feetRadius = feetRadius
        self.skipsLeadingFoot = skipsLeadingFoot
    }
}

/// What a tab strip tells the window root about the flush corner: its frame in the window and
/// whether its selected tab is its first, flush on the strip's leading edge.
@MainActor
public protocol TabStripCorner: AnyObject {
    /// The strip's bounds in window coordinates.
    var cornerFrameInWindow: CGRect { get }
    /// The selected tab is the strip's first, unscrolled, so its leading side is the pane's edge.
    var selectsLeadingTab: Bool { get }
    /// The pane's content starts with a toolbar row right under the strip (a browser's omnibar): the tab row's
    /// divider leaves this pane out, so its tabs and its toolbar read as one surface (Lawrence, 2026-11-13: "get rid
    /// of border between tabs and omnibar, at all density levels").
    var meetsToolbar: Bool { get }
    /// Whether the strip is on the card's top row, where the frame's shade is behind it: only there does
    /// its selected tab run into the card. A strip inside the card (a lower split pane's) tones its own row
    /// instead (``setTonedInCard(_:)``): a tab in the card's own color would hide on an untoned row.
    func setRunsIntoCard(_ runs: Bool)
    /// Whether the strip is inside the card (a lower split pane's) while the top row's tabs are folders: it then
    /// tones its own row as the frame's shade tones the top row, so its selected tab is a folder too, in the
    /// content's surface and opening into it, never a pill in the card.
    func setTonedInCard(_ toned: Bool)
    /// The selected tab's folder (its body down to the card and its fillets) in `target`'s coordinates, while
    /// it runs into the card; nil otherwise. The chrome's shade leaves it out (``Palette/folderTabFill``).
    func selectedFolderPath(in target: CALayer) -> CGPath?
    /// Analytical geometry of the selected connected folder tab in `target`'s unflipped view coordinates.
    /// Returns nil when gooey tabs draw a custom blob path (falling back to ``selectedFolderPath(in:)``).
    func selectedFolderGeometry(in target: NSView) -> FolderTabGeometry?
    /// Brightness of the active website's chrome color when a site is active (`true` = dark, `false` = light),
    /// or nil for transparent / non-website tabs. Drives per-island hairline rim contrast.
    var activeSiteChromeIsDark: Bool? { get }
}

public extension TabStripCorner {
    func selectedFolderGeometry(in target: NSView) -> FolderTabGeometry? { nil }
    var activeSiteChromeIsDark: Bool? { nil }
}

/// What the sidebar tells the window root about its selected row under `flush-goo` (``CornerFlush/sidebarRowFlows``)
/// (``CornerFlushChrome/sidebarDidChange(_:)``), as a strip does about its selected tab (``TabStripCorner``).
@MainActor
public protocol SidebarSelectionCorner: AnyObject {
    /// The selected row's fill in window coordinates while it shows whole in the sidebar's viewport, else nil.
    var selectedRowFrameInWindow: CGRect? { get }
    /// Whether the selected row runs into the card: the chrome cut its shape out of the shade, so the row paints the
    /// content's fill (``Palette/folderTabFill``) with no corner on the card's side. Called on every redraw.
    func setSelectionRunsIntoCard(_ runs: Bool)
}

extension Metrics {
    /// What reshapes the main pane's chrome beside its numbers (`WindowRootView.observeMainPane`):
    /// floating panes, the flush corner and the card's radius in a titled window, which rounds from the
    /// tabs (``mainPaneRoundsFromTabs``), so a density change reshapes it too.
    public static var chromeShapeKey: CGFloat {
        let shape = CGFloat((floatingPanes ? 1 : 0) + 2 * (CornerFlush.allCases.firstIndex(of: CornerFlush.current) ?? 0))
        // `appearance.tabShape` (rounded keeps the selected tab a pill on a toned row): 0 or 1/4, under the corner's 16.
        let tabShape = CGFloat(TabShape.allCases.firstIndex(of: DesignSettings.shared.tabShape) ?? 0) / 4
        // `appearance.chromeStyle` (Flat, Flat (No Border), Shell, Connected Tab Sheet): 0, 1/16, 2/16, 3/16.
        let style = CGFloat(ChromeStyle.allCases.firstIndex(of: DesignSettings.shared.chromeStyle) ?? 0) / 16
        return shape + tabShape + style + (CornerFlush.current.sidebarGap ?? 0) / 256 + 16 * mainPaneCornerRadius(windowCornerRadius: standardWindowCornerRadius)
    }
}

/// The flush corner's part of the window root: the frame's wedges at the card's top corners, above the
/// content the card holds (a terminal or a page is opaque and would show a square corner over the
/// shade's curve), each a radius-sized square less the card's quarter circle in the shade's black; and
/// the strips that reported their first tab. The leading wedge goes while the shown strip at that
/// corner selects its first tab, so the card's edge rises straight into the tab. Takes no clicks.
public final class CornerFlushChrome: NSView {
    /// Click-through host for the card hairline rims so `WindowOverlayLayer` can lift them into the
    /// window's overlay panel above Chromium child windows while a browser page is visible.
    public final class RimOverlayView: NSView {
        override public func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let wedges = CAShapeLayer()
    /// Carries `cardRim` and `islandRimLayers`; stays inside `self` when no page child window shows,
    /// or moves to `OverlayHostPanel.planeContainer` above browser pages (`WindowOverlayLayer`).
    public let rimOverlay = RimOverlayView(frame: .zero)
    /// Crisp hairline rim around the rounded content card (fallback when no pane strips are registered yet).
    private let cardRim = CAShapeLayer()
    /// Per-pane island hairline rims in Shell Islands mode (reused across redraws, one per visible pane).
    private var islandRimLayers: [CAShapeLayer] = []
    /// Observes layout motion and divider drags so every island cutout and rim stays locked at 120fps.
    private var cardsObservation: AnyObject?
    /// The shown workspace's pane layout source (`WindowRootView` sets this alongside `mainPaneShade.paneCards`).
    public weak var paneCards: (any PaneCardSource)? {
        didSet {
            if paneCards !== oldValue {
                cardsObservation = paneCards?.observePaneCards { [weak self] in
                    guard let self, !self.isHidden else { return }
                    self.redraw()
                }
            }
            if !isHidden { redraw() }
        }
    }
    /// Every tab strip of this window that reported (``stripDidChange(_:)``), weakly; a workspace's strips
    /// report while hidden too.
    private let strips = NSHashTable<AnyObject>.weakObjects()
    /// The window's sidebar list, once it reported (``sidebarDidChange(_:)``): under `flush-goo` its
    /// selected row runs into the card as the selected tab does (``sidebarHole(card:radius:in:)``).
    private weak var sidebar: (any SidebarSelectionCorner & NSView)?
    /// What the wedges were last drawn for (``apply``), so a strip's report redraws them alone.
    /// `card` is the content's whole frame; the card below the tab row is its top less a strip.
    private var drawn: (card: CGRect, radius: CGFloat, alpha: CGFloat, isDark: Bool, frosted: Bool)?
    /// The wedges' color: the shade's (`Metrics.chromeFrameInk`), so the corners are the same frame as the shade.
    private var ink: NSColor = .black
    /// The shade under the content, whose hole goes square with the leading wedge.
    private weak var shade: MainPaneChromeShadeView?
    /// The content the card holds, whose top corners round again while no strip shows.
    private weak var content: NSView?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        wedges.actions = ["path": NSNull(), "fillColor": NSNull(), "position": NSNull(), "bounds": NSNull()]
        cardRim.actions = ["path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(), "position": NSNull(), "bounds": NSNull()]
        cardRim.fillColor = nil
        cardRim.lineJoin = .round
        cardRim.lineCap = .round
        layer?.addSublayer(wedges)
        rimOverlay.wantsLayer = true
        rimOverlay.autoresizingMask = [.width, .height]
        rimOverlay.layer?.addSublayer(cardRim)
        addSubview(rimOverlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Matches `rimOverlay`'s frame and visibility to `self`, whether it sits inside `self` or in the
    /// window's overlay panel (`OverlayHostPanel.planeContainer`) above Chromium child windows.
    public func syncRimOverlayFrame() {
        guard let host = rimOverlay.superview else { return }
        if host === self {
            if rimOverlay.frame != bounds { rimOverlay.frame = bounds }
            if rimOverlay.isHidden != isHidden { rimOverlay.isHidden = isHidden }
        } else if window != nil {
            let target = host.convert(convert(bounds, to: nil), from: nil)
            if rimOverlay.frame != target { rimOverlay.frame = target }
            let hidden = isHiddenOrHasHiddenAncestor
            if rimOverlay.isHidden != hidden { rimOverlay.isHidden = hidden }
        } else if !rimOverlay.isHidden {
            rimOverlay.isHidden = true
        }
    }

    /// Places `rimOverlay` inside `container` (above Chromium child windows) and syncs its frame.
    public func placeRimOverlay(in container: NSView) {
        if rimOverlay.superview !== container { container.addSubview(rimOverlay, positioned: .below, relativeTo: nil) }
        syncRimOverlayFrame()
    }

    /// Returns `rimOverlay` from the window overlay panel back into `self`.
    public func returnRimOverlayHome() {
        if rimOverlay.superview !== self { addSubview(rimOverlay) }
        syncRimOverlayFrame()
    }

    /// A strip's selected tab became, or stopped being, its first: its window's wedges follow in this
    /// same pass, so the corner changes in the tab's frame (a direct call, no broadcast).
    /// `strip` finds its window's chrome among its ancestors' subviews (the window root holds it).
    /// Returns false when none holds it yet (a strip laid out before its workspace joins the window):
    /// the strip reports again on its next layout.
    @discardableResult
    public static func stripDidChange(_ strip: any TabStripCorner & NSView) -> Bool {
        var view = strip.superview
        while let ancestor = view {
            if let chrome = ancestor.subviews.lazy.compactMap({ $0 as? CornerFlushChrome }).first {
                chrome.strips.add(strip)
                if chrome.isHidden {
                    strip.setRunsIntoCard(false)
                    strip.setTonedInCard(false)
                } else {
                    chrome.redraw()
                }
                return true
            }
            view = ancestor.superview
        }
        return false
    }

    /// The sidebar's selected row moved, changed or scrolled (``CornerFlush/sidebarRowFlows``): its window's shade cuts the
    /// row's shape out in this same pass, so the flare moves with the selection, as a strip's folder tab does
    /// (``stripDidChange(_:)``). False when no window root holds the chrome yet; the sidebar reports again on its
    /// next layout.
    @discardableResult
    public static func sidebarDidChange(_ sidebar: any SidebarSelectionCorner & NSView) -> Bool {
        var view = sidebar.superview
        while let ancestor = view {
            if let chrome = ancestor.subviews.lazy.compactMap({ $0 as? CornerFlushChrome }).first {
                chrome.sidebar = sidebar
                if chrome.isHidden {
                    sidebar.setSelectionRunsIntoCard(false)
                } else {
                    chrome.redraw()
                }
                return true
            }
            view = ancestor.superview
        }
        return false
    }

    /// The card top inset in `root` that centers the top row's pills on the traffic lights' line, where
    /// the sidebar's `+` sits too; nil when the flush corner is off or the tabs are at the bottom. It
    /// may be negative: the strip's own top padding then sits above the window.
    static func topInset(of root: NSView) -> CGFloat? {
        guard CornerFlush.current.isOn, DesignSettings.shared.tabBarPosition != .bottom, let window = root.window else { return nil }
        // The top row's one line (``WindowTitlebar/topRowLine(in:look:)``, from the density's tokens) where the window has one,
        // full screen included, never the lights' frame of the moment: AppKit puts them back at its own place when it lays its
        // titlebar out again, and a card read from there moved the tabs with them. A standard titlebar keeps the lights' own line.
        let lights = WindowTitlebar.trafficLightsFrame(in: window).map { root.bounds.maxY - root.convert($0, from: nil).midY }
        guard let centerFromTop = WindowTitlebar.topRowLine(in: window)?.centerY ?? lights else { return nil }
        let scale = window.backingScaleFactor
        let chrome = PaneChromeMetrics.current
        let pillCenter = chrome.panePadding + chrome.pillTop(scale: scale) + Metrics.tabHeight / 2
        return ((centerFromTop - pillCenter) * scale).rounded() / scale
    }

    /// Shades the chrome around `content` (`shade`, in `root`'s unflipped coordinates): under the flush
    /// corner around its part below the top tab row, whose top corners the wedges drawn here round, with
    /// only the content's bottom corners clipped; else around the content's frame, with no wedges. Joins
    /// `root` above `content` either way, so the strips find it (``stripDidChange(_:)``).
    public func apply(content: NSView, radius: CGFloat, isDark: Bool, tokens: ThemeTokens? = nil, page: Bool,
                      shade: MainPaneChromeShadeView, in root: NSView, frosted: Bool? = nil) {
        let isFrosted = frosted ?? {
            guard !ReduceTransparency.shared.isEnabled, let tokens else { return false }
            return !WindowBackdrop.current(tokens, reduceTransparency: false).panesPaintBackground
        }()
        let alpha = Metrics.mainPaneChromeShade(isDark: isDark, tokens: tokens, frosted: isFrosted)
        ink = Metrics.chromeFrameInk(tokens, frosted: isFrosted)
        let card = content.frame
        let on = CornerFlush.current.isOn && !page && DesignSettings.shared.tabBarPosition != .bottom
        Self.roundBottomOnly(content, on)
        if content.superview === root, superview !== root || root.subviews.firstIndex(of: self) != (root.subviews.firstIndex(of: content) ?? 0) + 1 {
            root.addSubview(self, positioned: .above, relativeTo: content)
        }
        // A shade of 0 (`appearance.titleAreaContrast` 0, one colour) still draws here: the tab row keeps its
        // divider, and the selected tab its pill (``redraw()``).
        guard on, Metrics.mainPaneChromeShadeBase(isDark: isDark) > 0, radius > 0, superview === root else {
            isHidden = true
            cardRim.path = nil
            clearIslandRims()
            syncRimOverlayFrame()
            markTopRow(card: nil, in: root)
            sidebar?.setSelectionRunsIntoCard(false)
            shade.update(card: card, radius: radius, alpha: alpha, frosted: isFrosted)
            return
        }
        frame = root.bounds
        isHidden = false
        syncRimOverlayFrame()
        drawn = (card, radius, alpha, isDark, isFrosted)
        self.shade = shade
        self.content = content
        redraw()
    }

    private struct IslandSpec {
        var cardInRoot: CGRect
        var cardInShade: CGRect
        var cardInSelf: CGRect
        var squareLeading: Bool
        var folderGeoInShade: FolderTabGeometry?
        var folderGeoInSelf: FolderTabGeometry?
        var folderPathInShade: CGPath?
        var folderPathInSelf: CGPath?
        var rimIsDark: Bool
        var dividerLine: CGRect?
    }

    private struct IslandFingerprint: Equatable {
        var card: CGRect
        var squareLeading: Bool
        var folderGeo: FolderTabGeometry?
        var folderPathBox: CGRect?
        var rimIsDark: Bool
        var divider: CGRect?
    }

    private struct RedrawFingerprint: Equatable {
        var bounds: CGRect
        var radius: CGFloat
        var alpha: CGFloat
        var isDark: Bool
        var frosted: Bool
        var layout: TabLayoutStyle
        var lineWidth: CGFloat
        var sidebarBox: CGRect?
        var islands: [IslandFingerprint]
    }

    private var lastFingerprint: RedrawFingerprint?

    private func clearIslandRims() {
        lastFingerprint = nil
        for rim in islandRimLayers { rim.path = nil }
    }

    private func islandRimLayer(at index: Int) -> CAShapeLayer {
        while islandRimLayers.count <= index {
            let rim = CAShapeLayer()
            rim.actions = ["path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(), "position": NSNull(), "bounds": NSNull()]
            rim.fillColor = nil
            rim.lineJoin = .round
            rim.lineCap = .round
            rimOverlay.layer?.addSublayer(rim)
            islandRimLayers.append(rim)
        }
        return islandRimLayers[index]
    }

    /// Builds a single closed rounded island path (with optional connected folder tab and concave fillets)
    /// analytically using `CGMutablePath` arcs — zero `CGPath.union` or `subtracting` CSG overhead.
    public static func islandPath(card: CGRect, radius: CGFloat, squareTopLeading: Bool,
                                  folder: FolderTabGeometry?) -> CGPath {
        let r = max(0, min(radius, card.width / 2, card.height / 2))
        guard let folder, folder.rect.maxY > card.maxY + 0.5 else {
            return CGPath(roundedRect: card, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let tx0 = max(card.minX, folder.rect.minX)
        let tx1 = min(card.maxX, folder.rect.maxX)
        let tabH = folder.rect.maxY - card.maxY
        guard tx1 - tx0 > 2, tabH > 0.5 else {
            return CGPath(roundedRect: card, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let tyTop = folder.rect.maxY
        let tr = max(0, min(folder.cornerRadius, (tx1 - tx0) / 2, tabH / 2))
        let f = max(0, min(folder.feetRadius, tabH - tr))
        let leadsCard = squareTopLeading && (tx0 - card.minX) < 1.5

        let p = CGMutablePath()
        p.move(to: CGPoint(x: card.minX, y: card.minY + r))
        if leadsCard {
            if tr > 0.25 {
                p.addArc(tangent1End: CGPoint(x: card.minX, y: tyTop), tangent2End: CGPoint(x: card.minX + tr, y: tyTop), radius: tr)
            } else {
                p.addLine(to: CGPoint(x: card.minX, y: tyTop))
            }
        } else {
            let tlR = min(r, max(0, tx0 - card.minX))
            if tlR > 0.25 {
                p.addArc(tangent1End: CGPoint(x: card.minX, y: card.maxY), tangent2End: CGPoint(x: card.minX + tlR, y: card.maxY), radius: tlR)
            } else {
                p.addLine(to: CGPoint(x: card.minX, y: card.maxY))
            }
            let lf = folder.skipsLeadingFoot ? 0 : min(f, max(0, tx0 - (card.minX + tlR)))
            if lf > 0.25 {
                p.addArc(tangent1End: CGPoint(x: tx0, y: card.maxY), tangent2End: CGPoint(x: tx0, y: card.maxY + lf), radius: lf)
            } else {
                p.addLine(to: CGPoint(x: tx0, y: card.maxY))
            }
            if tr > 0.25 {
                p.addArc(tangent1End: CGPoint(x: tx0, y: tyTop), tangent2End: CGPoint(x: tx0 + tr, y: tyTop), radius: tr)
            } else {
                p.addLine(to: CGPoint(x: tx0, y: tyTop))
            }
        }
        if tr > 0.25 {
            p.addArc(tangent1End: CGPoint(x: tx1, y: tyTop), tangent2End: CGPoint(x: tx1, y: tyTop - tr), radius: tr)
        } else {
            p.addLine(to: CGPoint(x: tx1, y: tyTop))
        }
        let trR = min(r, max(0, card.maxX - tx1))
        let rf = min(f, max(0, (card.maxX - trR) - tx1))
        if rf > 0.25 {
            p.addArc(tangent1End: CGPoint(x: tx1, y: card.maxY), tangent2End: CGPoint(x: tx1 + rf, y: card.maxY), radius: rf)
        } else {
            p.addLine(to: CGPoint(x: tx1, y: card.maxY))
        }
        if trR > 0.25 {
            p.addArc(tangent1End: CGPoint(x: card.maxX, y: card.maxY), tangent2End: CGPoint(x: card.maxX, y: card.maxY - trR), radius: trR)
        } else {
            p.addLine(to: CGPoint(x: card.maxX, y: card.maxY))
        }
        if r > 0.25 {
            p.addArc(tangent1End: CGPoint(x: card.maxX, y: card.minY), tangent2End: CGPoint(x: card.maxX - r, y: card.minY), radius: r)
            p.addArc(tangent1End: CGPoint(x: card.minX, y: card.minY), tangent2End: CGPoint(x: card.minX, y: card.minY + r), radius: r)
        } else {
            p.addLine(to: CGPoint(x: card.maxX, y: card.minY))
            p.addLine(to: CGPoint(x: card.minX, y: card.minY))
        }
        p.closeSubpath()
        return p
    }

    /// Visible rect of `pane` in `root`, clipped by every enclosing `masksToBounds` ancestor (`PaneClipView`,
    /// `PaneHostView`) and any column strip clip mask (`cmuxStripClipName`). Prevents a chat pane holding its
    /// content width during a split spring from projecting a ghost rim into a neighboring pane.
    private static func visibleClipRect(of pane: NSView, within limit: CGRect, in root: NSView) -> CGRect? {
        var visible = limit
        var ancestor = pane.superview
        while let view = ancestor, view !== root {
            if view.isHidden || view.alphaValue <= 0.01 { return nil }
            if view.layer?.masksToBounds == true {
                visible = visible.intersection(root.convert(view.bounds, from: view))
            }
            if let mask = view.layer?.mask, mask.name == CALayer.cmuxStripClipName {
                visible = visible.intersection(root.convert(mask.frame, from: view))
            }
            if visible.isNull || visible.width < 1 || visible.height < 1 { return nil }
            ancestor = view.superview
        }
        return visible
    }

    private func redraw() {
        guard let drawn, let root = superview else { return }
        let layout = TabLayoutStyle.current
        let stripHeight = PaneChromeMetrics.currentResolved(scale: window?.backingScaleFactor ?? 2).resolvedStripHeight
        var topFallbackCard = drawn.card
        topFallbackCard.size.height = max(0, topFallbackCard.height - stripHeight)

        // Collect every visible pane in the active workspace, clipped to its animated PaneHostView/PaneClipView bounds.
        let visibleStrips: [(strip: any TabStripCorner & NSView, pane: NSView, visibleFrame: CGRect)] = strips.allObjects.compactMap { obj in
            guard let strip = obj as? (any TabStripCorner & NSView),
                  strip.window === root.window,
                  let pane = strip.superview,
                  !pane.isHiddenOrHasHiddenAncestor,
                  pane.alphaValue > 0.01,
                  let clip = Self.visibleClipRect(of: pane, within: drawn.card, in: root) else { return nil }
            let frame = root.convert(pane.bounds, from: pane).intersection(clip)
            guard !frame.isNull, frame.width >= 1, frame.height >= 1 else { return nil }
            return (strip, pane, frame)
        }

        guard !visibleStrips.isEmpty else {
            lastFingerprint = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            wedges.frame = bounds
            cardRim.frame = bounds
            wedges.path = nil
            clearIslandRims()
            if let content { Self.roundBottomOnly(content, false) }
            let row = drawn.alpha >= Metrics.folderTabMinimumShade ? sidebarHole(card: drawn.card, radius: drawn.radius, in: root) : nil
            shade?.update(card: drawn.card, radius: drawn.radius, alpha: drawn.alpha, frosted: drawn.frosted,
                          folders: row.map { [$0] } ?? [])
            if CornerFlush.isShellActive && drawn.alpha >= Metrics.folderTabMinimumShade {
                updateCardRim(card: drawn.card, radius: drawn.radius, squareLeading: false, folders: [], layout: layout,
                              isDark: drawn.isDark, frosted: drawn.frosted)
            } else {
                cardRim.path = nil
            }
            return
        }

        let isShell = CornerFlush.isShellActive
        let lowShade = drawn.alpha < Metrics.folderTabMinimumShade
        let connectsBase = isShell && !lowShade && layout.connectsActiveTab && DesignSettings.shared.tabShape.runsIntoCard
        let anyTopStripShown = visibleStrips.contains { !$0.strip.isHidden && $0.visibleFrame.maxY > topFallbackCard.maxY + 2 }
        let flatClipCard = anyTopStripShown ? topFallbackCard : drawn.card
        var specs: [IslandSpec] = []
        specs.reserveCapacity(visibleStrips.count)

        for entry in visibleStrips {
            let strip = entry.strip
            let pane = entry.pane
            let visibleFrame = entry.visibleFrame
            let area = pane.subviews.lazy.compactMap { $0 as? PaneContentAreaView }.first
            let stripShown = !strip.isHidden
            let connects = connectsBase && stripShown

            strip.setRunsIntoCard(connects)
            strip.setTonedInCard(false)

            let rawCardRect: CGRect
            if stripShown {
                let stripFrame = root.convert(strip.cornerFrameInWindow, from: nil)
                if let area {
                    let areaFrame = root.convert(area.bounds, from: area)
                    let top = min(areaFrame.maxY, stripFrame.minY)
                    rawCardRect = CGRect(x: areaFrame.minX, y: areaFrame.minY, width: areaFrame.width, height: max(0, top - areaFrame.minY))
                } else {
                    rawCardRect = CGRect(x: visibleFrame.minX, y: visibleFrame.minY, width: visibleFrame.width,
                                         height: max(0, stripFrame.minY - visibleFrame.minY))
                }
            } else {
                rawCardRect = area.map { root.convert($0.bounds, from: $0) } ?? visibleFrame
            }

            let cardRect = rawCardRect.intersection(visibleFrame)
            let squareLeading = connects && strip.selectsLeadingTab
            let validCard = !cardRect.isNull && cardRect.width >= 1 && cardRect.height >= 1
            let clipRect: CGRect? = isShell
                ? (validCard ? cardRect : nil)
                : (flatClipCard.width >= 1 && flatClipCard.height >= 1 ? flatClipCard : nil)
            area?.setChromeClip(card: clipRect, radius: drawn.radius, squareTopLeading: squareLeading, in: root)
            guard validCard else { continue }

            let folderGeoInSelf = connects ? strip.selectedFolderGeometry(in: self) : nil
            let folderGeoInShade = connects ? shade.flatMap { strip.selectedFolderGeometry(in: $0) } : nil
            // Only allocate a CGPath fallback when gooey tabs drive a custom blob (folderGeo is nil).
            let folderPathInShade = (connects && folderGeoInShade == nil) ? shade?.layer.flatMap { strip.selectedFolderPath(in: $0) } : nil
            let folderPathInSelf = (connects && folderGeoInSelf == nil) ? layer.flatMap { strip.selectedFolderPath(in: $0) } : nil

            let cardInShade = shade.map { $0.convert(cardRect, from: root) } ?? cardRect
            let cardInSelf = convert(cardRect, from: root)
            let rimIsDark = strip.activeSiteChromeIsDark ?? drawn.isDark
            let divider: CGRect? = (stripShown && !strip.meetsToolbar && Metrics.tabRowDividerStrength > 0)
                ? Self.dividerLine(card: cardInShade, radius: lowShade ? 0 : drawn.radius, squareLeading: lowShade ? true : squareLeading)
                : nil

            specs.append(IslandSpec(cardInRoot: cardRect, cardInShade: cardInShade, cardInSelf: cardInSelf,
                                    squareLeading: squareLeading, folderGeoInShade: folderGeoInShade, folderGeoInSelf: folderGeoInSelf,
                                    folderPathInShade: folderPathInShade, folderPathInSelf: folderPathInSelf,
                                    rimIsDark: rimIsDark, dividerLine: divider))
        }

        let sidebarCard = anyTopStripShown ? topFallbackCard : drawn.card
        let row = !lowShade ? sidebarHole(card: sidebarCard, radius: drawn.radius, in: root) : nil
        if lowShade {
            sidebar?.setSelectionRunsIntoCard(false)
        }

        let lineWidth = Metrics.lineWidth(0.5)
        let fingerprint = RedrawFingerprint(
            bounds: bounds, radius: drawn.radius, alpha: drawn.alpha, isDark: drawn.isDark, frosted: drawn.frosted,
            layout: layout, lineWidth: lineWidth, sidebarBox: row?.boundingBoxOfPath,
            islands: specs.map {
                IslandFingerprint(card: $0.cardInSelf, squareLeading: $0.squareLeading,
                                  folderGeo: $0.folderGeoInSelf, folderPathBox: $0.folderPathInSelf?.boundingBoxOfPath,
                                  rimIsDark: $0.rimIsDark, divider: $0.dividerLine)
            }
        )
        guard fingerprint != lastFingerprint else { return }
        lastFingerprint = fingerprint

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        wedges.frame = bounds
        cardRim.frame = bounds
        if let content { Self.roundBottomOnly(content, anyTopStripShown) }
        wedges.path = nil
        cardRim.path = nil

        let cutouts = specs.map {
            MainPaneChromeShadeView.IslandCutout(card: $0.cardInShade, radius: drawn.radius,
                                                 squareTopLeading: $0.squareLeading,
                                                 folderGeometry: $0.folderGeoInShade,
                                                 folder: $0.folderPathInShade)
        }
        let dividers = specs.compactMap(\.dividerLine)
        shade?.update(card: drawn.card, radius: drawn.radius, alpha: drawn.alpha, frosted: drawn.frosted,
                      folders: row.map { [$0] } ?? [], dividers: dividers, islands: cutouts)

        updateIslandRims(specs: (isShell && !lowShade) ? specs : [], radius: drawn.radius, layout: layout, frosted: drawn.frosted, width: lineWidth)
    }

    /// Traces a continuous 1 pt hairline rim around each island card (and up around its connected folder tab),
    /// adapting stroke contrast to each pane's own light or dark website chrome.
    private func updateIslandRims(specs: [IslandSpec], radius: CGFloat, layout: TabLayoutStyle, frosted: Bool, width: CGFloat) {
        guard width > 0, !specs.isEmpty else {
            for rim in islandRimLayers { rim.path = nil }
            return
        }
        for (idx, spec) in specs.enumerated() {
            let rim = islandRimLayer(at: idx)
            rim.frame = bounds
            let rect = spec.cardInSelf
            let r = min(radius, rect.width / 2, rect.height / 2)
            if let folderGeo = spec.folderGeoInSelf {
                rim.path = Self.islandPath(card: rect, radius: r, squareTopLeading: spec.squareLeading, folder: folderGeo)
            } else if let folderPath = spec.folderPathInSelf {
                var outline = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
                if spec.squareLeading, r > 0 {
                    outline = outline.union(CGPath(rect: CGRect(x: rect.minX, y: rect.maxY - r, width: r, height: r), transform: nil))
                }
                outline = outline.union(folderPath)
                rim.path = outline
            } else {
                let half = width / 2
                let inset = rect.insetBy(dx: half, dy: half)
                let ir = max(0, min(r - half, inset.width / 2, inset.height / 2))
                rim.path = CGPath(roundedRect: inset, cornerWidth: ir, cornerHeight: ir, transform: nil)
            }
            rim.lineWidth = width
            let themeInk = performWithTheme { Palette.textPrimary }
            let base: NSColor = (spec.rimIsDark == (drawn?.isDark ?? spec.rimIsDark)) ? themeInk : (spec.rimIsDark ? .white : .black)
            rim.strokeColor = base.withAlphaComponent(layout.rimAlpha(isDark: spec.rimIsDark, frosted: frosted)).cgColor
        }
        if islandRimLayers.count > specs.count {
            for idx in specs.count..<islandRimLayers.count { islandRimLayers[idx].path = nil }
        }
    }

    /// Draws the 1 pt hairline rim around the rounded content card. In Connected Tab Sheet, unions the active
    /// folder tab(s) with the card so the stroke runs continuously up the concave fillets and around the active tab
    /// with no horizontal seam beneath it.
    private func updateCardRim(card: CGRect, radius: CGFloat, squareLeading: Bool, folders: [CGPath],
                               layout: TabLayoutStyle, isDark: Bool, frosted: Bool) {
        let width = Metrics.lineWidth(0.5)
        guard width > 0, !card.isEmpty else {
            cardRim.path = nil
            return
        }
        let r = min(radius, card.width / 2, card.height / 2)
        if !folders.isEmpty {
            var outline = CGPath(roundedRect: card, cornerWidth: r, cornerHeight: r, transform: nil)
            if squareLeading, r > 0 {
                outline = outline.union(CGPath(rect: CGRect(x: card.minX, y: card.maxY - r, width: r, height: r), transform: nil))
            }
            for folder in folders { outline = outline.union(folder) }
            cardRim.path = outline
        } else {
            let half = width / 2
            let inset = card.insetBy(dx: half, dy: half)
            let ir = max(0, min(r - half, inset.width / 2, inset.height / 2))
            cardRim.path = CGPath(roundedRect: inset, cornerWidth: ir, cornerHeight: ir, transform: nil)
        }
        cardRim.lineWidth = width
        let base = performWithTheme { Palette.textPrimary }
        cardRim.strokeColor = base.withAlphaComponent(layout.rimAlpha(isDark: isDark, frosted: frosted)).cgColor
    }

    /// The tab row's divider: the card's top edge (maxY is the top) between its rounded corners, as a rect of no
    /// height (`MainPaneChromeShadeView` gives it a hairline's thickness and leaves the selected folder tabs out,
    /// so the line runs under the unselected tabs and ends where a folder's fillet curves into the content).
    /// `radius` 0: the whole width (the pill look, whose card top is the tab row's top). Leo, 2026-11-12, on the
    /// two tones: "THERE IS THE DIVIDER THERE ARE WAYS TO MAKE THE 'BACKGROUND' LESS CONTRAST THAN IT DOES NOW".
    static func dividerLine(card: CGRect, radius: CGFloat, squareLeading: Bool) -> CGRect {
        let r = min(radius, card.width / 2, card.height / 2)
        let minX = card.minX + (squareLeading ? 0 : r), maxX = card.maxX - r
        return CGRect(x: minX, y: card.maxY, width: max(0, maxX - minX), height: 0)
    }

    /// The divider's segments: `line` less the horizontal spans in `gaps` (the panes whose toolbar meets their tabs,
    /// ``TabStripCorner/meetsToolbar``), left to right; empty segments are dropped. O(gaps log gaps).
    static func dividerSegments(_ line: CGRect, leaving gaps: [ClosedRange<CGFloat>]) -> [CGRect] {
        guard line.width > 0 else { return [] }
        var segments: [CGRect] = []
        var start = line.minX
        for gap in gaps.sorted(by: { $0.lowerBound < $1.lowerBound }) where gap.upperBound > start && gap.lowerBound < line.maxX {
            if gap.lowerBound > start { segments.append(CGRect(x: start, y: line.minY, width: gap.lowerBound - start, height: 0)) }
            start = max(start, gap.upperBound)
        }
        if start < line.maxX { segments.append(CGRect(x: start, y: line.minY, width: line.maxX - start, height: 0)) }
        return segments
    }

    /// The sidebar's selected row under ``CornerFlush/sidebarRowFlows``, in the shade's coordinates: its fill out to the
    /// card's edge and the fillets that meet the card (``sidebarFolderPath(row:card:cardRadius:rowRadius:feet:)``), and
    /// tells the sidebar whether its row runs into the card. Only over a sidebar on the content's surface
    /// (`appearance.sidebarSurface` same), where the shade under it shows; nil otherwise. O(1).
    private func sidebarHole(card: CGRect, radius: CGFloat, in root: NSView) -> CGPath? {
        guard let sidebar else { return nil }
        guard CornerFlush.sidebarRowFlows, DesignSettings.shared.sidebarSurface == .same,
              sidebar.window === root.window, !sidebar.isHiddenOrHasHiddenAncestor, let target = shade,
              let frame = sidebar.selectedRowFrameInWindow,
              let path = Self.sidebarFolderPath(row: root.convert(frame, from: nil), card: card, cardRadius: radius,
                                                rowRadius: Metrics.tabCornerRadius, feet: CornerFlush.goo.feetRadius) else {
            sidebar.setSelectionRunsIntoCard(false)
            return nil
        }
        sidebar.setSelectionRunsIntoCard(true)
        let o = target.convert(CGPoint.zero, from: root)
        let x = target.convert(CGPoint(x: 1, y: 0), from: root), y = target.convert(CGPoint(x: 0, y: 1), from: root)
        var map = CGAffineTransform(a: x.x - o.x, b: x.y - o.y, c: y.x - o.x, d: y.y - o.y, tx: o.x, ty: o.y)
        return path.copy(using: &map) ?? path
    }

    /// The gooey sidebar row's shape in the window root's unflipped coordinates (maxY is the top): the row, rounded on
    /// the side away from the card, out to the card's edge on the side it faces (a point past it, so no seam shows),
    /// and at that edge a concave fillet above and below, tangent to the row and to the card, as the folder tab's feet
    /// meet the card's top (``feetRadius``). nil when the row does not sit beside the card, or when it or its fillets
    /// would reach the card's rounded corners (a row under the tab row or at the bottom keeps its own fill).
    public static func sidebarFolderPath(row: CGRect, card: CGRect, cardRadius: CGFloat, rowRadius: CGFloat,
                                         feet r: CGFloat) -> CGPath? {
        guard !row.isEmpty, !card.isEmpty, row.minY - r >= card.minY + cardRadius, row.maxY + r <= card.maxY - cardRadius
        else { return nil }
        let left: Bool
        if row.maxX <= card.minX + 0.5 { left = true } else if row.minX >= card.maxX - 0.5 { left = false } else { return nil }
        let edge = left ? card.minX : card.maxX
        let body = left ? CGRect(x: row.minX, y: row.minY, width: edge + 1 - row.minX, height: row.height)
            : CGRect(x: edge - 1, y: row.minY, width: row.maxX - edge + 1, height: row.height)
        let corner = min(rowRadius, body.height / 2, body.width / 2)
        // Rounded on the far side only: the rounded rect, and a square half on the card's side.
        let square = left ? CGRect(x: body.midX, y: body.minY, width: body.width / 2, height: body.height)
            : CGRect(x: body.minX, y: body.minY, width: body.width / 2, height: body.height)
        var path = CGPath(roundedRect: body, cornerWidth: corner, cornerHeight: corner, transform: nil)
            .union(CGPath(rect: square, transform: nil))
        guard r > 0 else { return path }
        let x = left ? edge - r : edge, center = left ? edge - r : edge + r
        for (y, centerY) in [(row.maxY, row.maxY + r), (row.minY - r, row.minY - r)] {
            let foot = CGPath(rect: CGRect(x: x, y: y, width: r, height: r), transform: nil)
                .subtracting(CGPath(ellipseIn: CGRect(x: center - r, y: centerY - r, width: 2 * r, height: 2 * r), transform: nil))
            path = path.union(foot)
        }
        return path
    }

    /// Clears top-row/island state on all registered strips when the flush corner turns off.
    private func markTopRow(card: CGRect?, radius: CGFloat = 0, squareLeading: Bool = false, in root: NSView) {
        _ = (card, radius, squareLeading)
        for case let strip as (any TabStripCorner & NSView) in strips.allObjects where strip.window === root.window {
            strip.setRunsIntoCard(false)
            strip.setTonedInCard(false)
            for case let area as PaneContentAreaView in strip.superview?.subviews ?? [] {
                area.setChromeClip(card: nil, radius: 0, in: root)
            }
        }
    }

    /// Clips only the content's bottom corners (its top is under the tab row, rounded by the wedges), or all four.
    private static func roundBottomOnly(_ content: NSView, _ bottomOnly: Bool) {
        guard let layer = content.layer else { return }
        let bottom: CACornerMask = content.isFlipped ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner] : [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        let corners: CACornerMask = bottomOnly ? bottom : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        guard layer.maskedCorners != corners else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.maskedCorners = corners
        CATransaction.commit()
    }

    /// The top corner squares (maxY is the top) less the card's rounded rect; without the
    /// leading one (minX, where the first tab sits) when `squareLeading`.
    public static func wedgePath(card: CGRect, radius: CGFloat, squareLeading: Bool) -> CGPath {
        let r = min(radius, card.width / 2, card.height / 2)
        let corners = CGMutablePath()
        for (x, leading) in [(card.minX, true), (card.maxX - r, false)] where !(leading && squareLeading) {
            corners.addRect(CGRect(x: x, y: card.maxY - r, width: r, height: r))
        }
        return corners.subtracting(CGPath(roundedRect: card, cornerWidth: r, cornerHeight: r, transform: nil))
    }
}
