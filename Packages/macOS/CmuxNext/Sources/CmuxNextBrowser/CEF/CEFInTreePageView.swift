import AppKit
import CmuxNextDesign
import QuartzCore

/// The view in a ``CEFHostView`` that holds the in-tree page (the fork adds the page's `WebContentsViewCocoa` as its
/// bottom subview). The window's focus gate knows a page view by this container (``InTreePageContainer``), never by a
/// Chromium class name.
///
/// It clips the page to the pane's page area, and pins its content to the top-left corner: when a page's frame at a new
/// size misses the resize fence, its last frame shows clipped at the top-left until the new one comes, never stretched.
///
/// Its frame is whole points, pinned to the host's top-left corner (``wholePointFrame(in:flipped:)``): Chromium sizes a
/// page in whole points (a `RenderWidgetHostViewCocoa` reports its bounds as an integer `gfx::Rect`, its frames are
/// floored DIP sizes), and panes take half-point sizes, so a half-point page view and Chromium's size could differ by up
/// to a point (the viewport a point off its pane). With a whole-point container they are equal by construction; at most
/// the host's last point on the right and bottom shows its backdrop.
final class CEFInTreePageView: NSView, InTreePageContainer {
    /// The page's census, from its hosting (set by ``CEFInTreeHosting``).
    var census: () -> (contentInWindow: Bool, widgetDrawing: Int) = { (false, -1) }
    /// Called when a subview enters an uncovered container (e.g. Chromium's `-inTreeAdopt`).
    var onSubviewShown: (() -> Void)?
    /// Called when removing a covered leaving page uncovers the container (`willRemoveSubview`).
    var onUncoveredByRemoval: (() -> Void)?
    var inTreeCensus: InTreePageCensus {
        let now = census()
        return InTreePageCensus(contentInWindow: now.contentInWindow, widgetDrawing: now.widgetDrawing)
    }

    struct HoleKey: Equatable {
        let hole: CEFPageHole
        let bounds: CGRect
    }

    /// Last hole + bounds committed to `layer.mask`, skipping redundant mask path rebuilds on unchanged resize ticks.
    private(set) var appliedHoleKey: HoleKey?

    /// Where the page shows none of its pixels (the New Tab page's hole, ``CEFPageHole``): the window backdrop shows
    /// there, and a press there goes to the host view (``hitTest(_:)``).
    var hole: CEFPageHole = .none {
        didSet { if hole != oldValue { applyHole() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        clipsToBounds = true
        layer?.masksToBounds = true
        layer?.contentsGravity = .topLeft
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        switch hole {
        case .whole: return nil
        case .rect(let rect) where rect.contains(local): return nil
        default: return super.hitTest(point)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if case .rect = hole { applyHole() }
    }

    // MARK: The page comes in without a fade

    /// The fork adds the page here at every tab show (`-inTreeAdopt`): Chromium's activation moves the page's
    /// `WebContentsViewCocoa` out of the headless window's Views host and the fork puts it back in, unhidden. Its
    /// `RenderWidgetHostViewCocoa` is a layer-hosting view (Chromium sets its own layer), whose layer keeps Core
    /// Animation's implicit actions, and the fork moves the views with them on: the page faded in from its
    /// background colour over a quarter second at every in-tree tab show (devbuild-58 check 4: alpha 0, 0.40, 0.65,
    /// 0.83, 0.93, 0.98, 1, 33 ms video frames apart; the page's video kept playing under it). The insertion runs with
    /// actions off, and every layer of the page takes no implicit action for these keys (``quietPageLayers(of:depth:)``).
    nonisolated static let quietActionKeys = ["hidden", "opacity", "contents", "sublayers", "onOrderIn", "onOrderOut",
                                             "bounds", "position", "backgroundColor"]
    private static let defaultQuietActions: [String: any CAAction] = Dictionary(uniqueKeysWithValues: quietActionKeys.map { ($0, NSNull()) })

    override func addSubview(_ view: NSView, positioned place: NSWindow.OrderingMode, relativeTo otherView: NSView?) {
        let was = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        uncover(for: view)
        super.addSubview(view, positioned: place, relativeTo: otherView)
        CATransaction.setDisableActions(was)
    }

    override func addSubview(_ view: NSView) {
        let was = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        uncover(for: view)
        super.addSubview(view)
        CATransaction.setDisableActions(was)
    }

    /// Every insertion of a page view here quiets its layers, once (the two `addSubview` forms, the fork's, also run
    /// the insertion itself with actions off).
    /// Only this container's direct subviews: a renderer's `RenderWidgetHostViewCocoa` that joins a page while it shows
    /// (a cross-site navigation) is quieted at the page's next show (`CEFInTreeHosting.pageShown`).
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        Self.quietPageLayers(of: subview)
        // An insertion that skips the two `addSubview` forms (`replaceSubview`) ends a cover too.
        uncover(for: subview)
        if !isHidden { onSubviewShown?() }
    }

    /// A page that leaves while this container is hidden (covered, or under a hidden host) hides itself first, so it
    /// never turns visible on its way out. Chromium takes a page's visibility from its view (`WebContentsViewCocoa`:
    /// hidden while `isHiddenOrHasHiddenAncestor` or out of a window), and a view taken out of a hidden ancestor no
    /// longer has one: the covered page that Chromium's activation took out turned visible and hidden again in the same
    /// ms (0226b231, in tree: 35 of 35 first hides). Hidden by its own flag, it stays hidden. Every show of a page clears
    /// that flag: the fork's adoption (`-inTreeAdopt`) and a Views attach (`NativeViewHostMac::ShowWidget`).
    override func willRemoveSubview(_ subview: NSView) {
        if isHiddenOrHasHiddenAncestor, !subview.isHidden { subview.isHidden = true }
        super.willRemoveSubview(subview)
        // The covered page left: the container holds nothing to cover.
        if subview === coveredPage {
            let wasHidden = isHidden
            cover(nil)
            if wasHidden, !isHidden { onUncoveredByRemoval?() }
        }
    }

    // MARK: Hidden while it holds another tab's page

    /// The page this container holds for a tab other than the one its pane presents (``cover(_:)``).
    private weak var coveredPage: NSView?

    /// Hides the container while it holds `page`, a page that is not the presented tab's
    /// (``CEFInTreeHosting/willPresent(browser:)``); nil shows it again. A page that is not a subview covers nothing.
    ///
    /// The cover ends when the covered page leaves (``willRemoveSubview(_:)``, hiding it first): Chromium's activation of
    /// the presented tab takes it out (`-releaseInTreePage:`, `-keepInTreePage:`), then adds the presented tab's page,
    /// which so enters a shown container and turns visible once. Any other page that comes in while the covered one is
    /// still here ends the cover too (``uncover(for:)``), hiding the covered page first. A cover never hides the
    /// presented tab's own page: its hosting ends it when that page shows (`pageShown`), when the presented tab owns the
    /// page (`didPresent`) and when the page leaves the tree.
    func cover(_ page: NSView?) {
        coveredPage = page?.superview === self ? page : nil
        let hide = coveredPage != nil
        if isHidden != hide { isHidden = hide }
    }

    private func uncover(for incoming: NSView) {
        guard incoming !== coveredPage else { return }
        if let covered = coveredPage, covered.superview === self, !covered.isHidden { covered.isHidden = true }
        cover(nil)
    }

    /// Gives the page's layers no implicit action for ``quietActionKeys``: the layer of every view under `view` (the
    /// page's `WebContentsViewCocoa`, its `RenderWidgetHostViewCocoa`s) and, under each, the layers Chromium links itself
    /// (its flipped layer, the `CALayerHost`). Walked through the views, not the layers: AppKit links a subview's layer
    /// into its superview's only at the next display of a window that displays, and a background tab's page has lived
    /// only in the headless window, which never does, so at its first show its view's layer has no sublayers yet.
    /// An action a layer names already stays; a layer-backed view answers for its own layer first and gives none, as
    /// before, while a layer-hosting view's layer and Chromium's sublayers fall through to these.
    static func quietPageLayers(of view: NSView, depth: Int = 0) { // perf-hot: 10ms tab-switch (every in-tree tab show)
        if let layer = view.layer { quiet(layer, depth: 0) }
        guard depth < 4 else { return }
        for subview in view.subviews { quietPageLayers(of: subview, depth: depth + 1) }
    }

    private static func quiet(_ layer: CALayer, depth: Int) {
        if let existing = layer.actions {
            var actions: [String: any CAAction]?
            for key in quietActionKeys where existing[key] == nil {
                if actions == nil { actions = existing }
                actions?[key] = NSNull()
            }
            if let actions { layer.actions = actions }
        } else {
            layer.actions = defaultQuietActions
        }
        guard depth < 5, let sublayers = layer.sublayers else { return }
        for sublayer in sublayers { quiet(sublayer, depth: depth + 1) }
    }

    /// The host resized: the page takes its whole-point frame (never AppKit's autoresized half points).
    override func resize(withOldSuperviewSize oldSize: NSSize) {
        guard let superview else { return super.resize(withOldSuperviewSize: oldSize) }
        let fitted = Self.wholePointFrame(in: superview.bounds, flipped: superview.isFlipped)
        if frame != fitted { frame = fitted }
    }

    /// The container's frame in a host with `bounds`: whole-point width and height (rounded down, so the page never
    /// overhangs its pane), its top-left corner on the host's.
    nonisolated static func wholePointFrame(in bounds: NSRect, flipped: Bool) -> NSRect {
        let width = max(0, bounds.width.rounded(.down))
        let height = max(0, bounds.height.rounded(.down))
        let y = flipped ? bounds.minY : bounds.maxY - height
        return NSRect(x: bounds.minX, y: y, width: width, height: height)
    }

    private func applyHole() {
        guard let layer else { return }
        let key = HoleKey(hole: hole, bounds: layer.bounds)
        if appliedHoleKey == key, (hole == .none ? layer.mask == nil : layer.mask != nil) { return }
        appliedHoleKey = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        switch hole {
        case .none:
            layer.mask = nil
        case .whole:
            layer.mask = CALayer()
        case .rect(let rect):
            let mask = layer.mask as? CAShapeLayer ?? CAShapeLayer()
            mask.frame = layer.bounds
            let path = CGMutablePath()
            path.addRect(layer.bounds)
            path.addRect(rect)
            mask.path = path
            mask.fillRule = .evenOdd
            layer.mask = mask
        }
    }
}
