import AppKit
import CmuxNextDesign

final class AgentPaneSessionInfoContent: NSView {
    private let scroll = OverlayScrollView()
    private let list = SessionInfoListView()
    private let edgeFadeMask = CAGradientLayer()
    private weak var store: AgentPaneSessionInfoStore?
    private var lastItems: [SessionInfoItem] = []
    private var lastColors = AgentPaneSessionInfoColors()
    private var lastRevealToken: Int?

    init(store: AgentPaneSessionInfoStore) {
        self.store = store
        super.init(frame: .zero)
        let clip = SessionInfoClipView(frame: .zero)
        scroll.contentView = clip
        clip.onGeometryChange = { [weak self] in
            self?.updateEdgeFades()
            self?.list.scrolled()
        }
        scroll.drawsBackground = false
        // No scroller at all, as Claude Code's panel: the list scrolls by wheel, trackpad and keyboard,
        // and the edge fades say there is more (Leo, 2026-11-03: "i mean there's literally no scrollbar
        // in claude code it's just scrollable"). The web body hides its own the same way (sessionInfo.css).
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.documentView = list
        scroll.contentView.wantsLayer = true
        edgeFadeMask.startPoint = CGPoint(x: 0.5, y: 1)
        edgeFadeMask.endPoint = CGPoint(x: 0.5, y: 0)
        scroll.contentView.layer?.mask = edgeFadeMask
        addSubview(scroll)
        store.redraw = { [weak self] in self?.reload() }
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        list.width = scroll.contentSize.width
        edgeFadeMask.frame = scroll.contentView.bounds
        updateEdgeFades()
    }

    private func updateEdgeFades() {
        let offset = scroll.contentView.bounds.minY
        let maxOffset = max(0, list.bounds.height - scroll.contentView.bounds.height)
        // The layer is a mask: transparent ends reveal the glass underneath while opaque middle
        // pixels leave the list untouched. At either scroll edge that end becomes fully opaque.
        let topAlpha: CGFloat = offset <= 1 ? 1 : 0
        let bottomAlpha: CGFloat = offset >= maxOffset - 1 ? 1 : 0
        // Eased bands, as `ScrollEdgeFadeView`'s: smoothstep from the edge to full ink, so the fade
        // ends in no line (Leo 2026-11-22: "simultaneously a fade AND a hard break").
        let n = ScrollEdgeFadeView.bandSamples
        let fadeFraction = min(0.5, Metrics.scrollEdgeFade / max(1, scroll.contentView.bounds.height))
        let ramp = (0...n).map { CGFloat($0) / CGFloat(n) }
        let alphas = ramp.map { max(topAlpha, ScrollEdgeFadeView.ease($0)) } + ramp.map { max(bottomAlpha, ScrollEdgeFadeView.ease(1 - $0)) }
        edgeFadeMask.colors = alphas.map { NSColor.black.withAlphaComponent($0).cgColor }
        edgeFadeMask.locations = (ramp.map { fadeFraction * $0 } + ramp.map { 1 - fadeFraction + fadeFraction * $0 }).map { NSNumber(value: Double($0)) }
        edgeFadeMask.frame = scroll.contentView.bounds
    }

    /// The content's height at `width`: the list's, so the panel ends after its last section.
    func fittingHeight(forWidth width: CGFloat) -> CGFloat { list.height(forWidth: width) }

    /// The list's height changed: the panel's frame follows it (AgentPaneSessionInfoPanel).
    var onHeightChange: (() -> Void)? {
        get { list.onHeightChange }
        set { list.onHeightChange = newValue }
    }

    /// The list's views, for tests.
    var lines: [SessionInfoLineView] { list.subviews.compactMap { $0 as? SessionInfoLineView } }

    /// The list, for the visible-rows contract (AgentPaneSessionInfoVisibleRowsTests).
    var rows: SessionInfoListView { list }

    /// The scroll view over the list, for the visible-rows contract.
    var scrollView: NSScrollView { scroll }

    private func reload() {
        guard let store else { return }
        let items = store.info?.items ?? []
        // Keep existing AppKit rows when the page repeats an identical model. This preserves
        // menu tracking, keyboard focus and hover state across bridge updates.
        if items != lastItems || store.colors != lastColors {
            let act = store.act
            if list.show(items, ink: SessionInfoInk(colors: store.colors, act: { id, rect in act(id, rect) }, rect: store.rectForView, move: { [weak self] id, view, point in self?.list.move(from: id, view: view, point: point) }, flush: { [weak self] in self?.list.flushPending() })) {
                lastItems = items
                lastColors = store.colors
            }
        }
        list.width = scroll.contentSize.width
        if let reveal = store.info?.reveal {
            let token = Int(reveal.at.rounded())
            guard token != lastRevealToken else { return }
            lastRevealToken = token
            list.reveal(section: reveal.section)
        }
    }
}

/// Clip view callbacks avoid NotificationCenter's process-wide observer lifetime and keep edge
/// fades in sync with AppKit's bounds changes while the panel is resized or scrolled.
private final class SessionInfoClipView: NSClipView {
    var onGeometryChange: (() -> Void)?

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(newOrigin)
        onGeometryChange?()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onGeometryChange?()
    }
}

/// The list's document view: its items laid out top down at the scroll view's width. Only the items in
/// view and one viewport each side have views (Leo, 2026-11-18: "we draw the visible area, right?");
/// every other item is a slot height, measured once its view has been, estimated until then. A model
/// change rebuilds only the mounted lines whose value changed and moves no view that kept its slot.
