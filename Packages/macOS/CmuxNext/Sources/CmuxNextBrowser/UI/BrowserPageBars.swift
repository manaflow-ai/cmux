import AppKit
import CmuxNextDesign

/// The find pill and the prompt bar over a browser pane's page (`BrowserChromeView`), each made the
/// first time it shows, as Chrome makes its find bar and infobars only when one is needed. A new
/// pane's first frame shows neither: building both was about a third of Shift-Cmd-L's key turn
/// (25-40 ms on an efficiency core, #32909).
///
/// Each bar sits by the toolbar (`ToolbarEdgeConstraints`): the find bar hangs from the omnibox's trailing end as
/// Chrome's does (over the toolbar's bottom edge), the prompt bar is centered at the page's edge. The find bar
/// draws above the prompt bar.
@MainActor
final class BrowserPageBars {
    private(set) var findBarIfMade: FindBarView?
    private(set) var zoomBubbleIfMade: ZoomBubbleView?
    private(set) var promptBarIfMade: PromptBarView?
    /// The find pill's close button and Escape.
    var onCloseFind: (() -> Void)?

    private weak var parent: NSView?
    private weak var page: NSView?
    private let edge: ToolbarEdgeConstraints
    private let density: DensityBinding
    private let position: () -> ToolbarPosition

    /// - Parameters:
    ///   - parent: The chrome view the bars are added to.
    ///   - page: The page area they sit over.
    ///   - edge: The chrome's top and bottom constraint sets, which take each bar's edge constraint.
    ///   - density: The chrome's token binding, which keeps the bars' insets live.
    ///   - position: The toolbar's edge now.
    init(parent: NSView, page: NSView, edge: ToolbarEdgeConstraints, density: DensityBinding, position: @escaping () -> ToolbarPosition) {
        self.parent = parent
        self.page = page
        self.edge = edge
        self.density = density
        self.position = position
    }

    /// The bars made so far that show now, with their rounded shape (the page's occlusion holes): the prompt bar's
    /// glass, the find bar's whole frame at Chrome's corner.
    var shown: [(bar: NSView, hole: (view: NSView, radius: CGFloat)?)] {
        let find = findBarIfMade.map { (bar: $0 as NSView, hole: Optional((view: $0 as NSView, radius: FindBarView.Chrome.cornerRadius))) }
        let zoom = zoomBubbleIfMade.map { (bar: $0 as NSView, hole: Optional((view: $0 as NSView, radius: ZoomBubbleView.Chrome.cornerRadius))) }
        let prompt = promptBarIfMade.map { bar in (bar: bar as NSView, hole: bar.glass.map { (view: $0 as NSView, radius: $0.cornerRadius) }) }
        return [find, zoom, prompt].compactMap { $0 }.filter { !$0.bar.isHidden && $0.bar.superview != nil }
    }

    /// The find bar, made hidden on first use. Chrome's place (measured on Chrome 156): its top on the omnibox's
    /// bottom edge, its right edge ``FindBarView/Chrome/trailingOutset`` past the omnibox's right end; with the
    /// toolbar at the bottom, mirrored (its bottom on the omnibox's top edge). Never past the page's sides.
    var findBar: FindBarView {
        if let findBarIfMade { return findBarIfMade }
        let bar = FindBarView()
        bar.isHidden = true
        bar.onClose = { [weak self] in self?.onCloseFind?() }
        findBarIfMade = bar
        hangFromOmnibox(bar)
        return bar
    }

    /// The zoom bubble, made hidden on first use, in Chrome's place: as the find bar's, under the omnibox's
    /// trailing end (measured on Chrome 156: the same right edge, the same top).
    var zoomBubble: ZoomBubbleView {
        if let zoomBubbleIfMade { return zoomBubbleIfMade }
        let bubble = ZoomBubbleView()
        bubble.isHidden = true
        zoomBubbleIfMade = bubble
        hangFromOmnibox(bubble)
        return bubble
    }

    /// Adds `bar` to the chrome hanging from the omnibox: its top on the omnibox's bottom edge, its right edge
    /// ``FindBarView/Chrome/trailingOutset`` past the omnibox's right end; with the toolbar at the bottom, mirrored
    /// (its bottom on the omnibox's top edge). Never past the page's sides.
    private func hangFromOmnibox(_ bar: NSView) {
        guard let parent, let page else { return }
        parent.addSubview(bar)
        // The omnibox's visible bar; a chrome without one (never in the app) falls back to the page's edge.
        let omnibox: NSView = (parent as? BrowserChromeView)?.addressBar.pill ?? page
        let besideOmnibox = bar.trailingAnchor.constraint(equalTo: omnibox.trailingAnchor, constant: FindBarView.Chrome.trailingOutset)
        besideOmnibox.priority = .defaultHigh
        if omnibox === page {
            install(top: bar.topAnchor.constraint(equalTo: page.topAnchor), bottom: bar.bottomAnchor.constraint(equalTo: page.bottomAnchor))
        } else {
            // On the omnibox, but never inside the page past its edge nor outside the chrome: with the toolbar hidden
            // (content fullscreen, Toggle Omnibar) the bar sits at the page's edge, as Chrome's does.
            let onTop = bar.topAnchor.constraint(equalTo: omnibox.bottomAnchor)
            let onBottom = bar.bottomAnchor.constraint(equalTo: omnibox.topAnchor)
            onTop.priority = .defaultHigh
            onBottom.priority = .defaultHigh
            install(top: onTop, bottom: onBottom)
            install(top: bar.topAnchor.constraint(lessThanOrEqualTo: page.topAnchor),
                    bottom: bar.bottomAnchor.constraint(greaterThanOrEqualTo: page.bottomAnchor))
            install(top: bar.topAnchor.constraint(greaterThanOrEqualTo: parent.topAnchor),
                    bottom: bar.bottomAnchor.constraint(lessThanOrEqualTo: parent.bottomAnchor))
        }
        NSLayoutConstraint.activate([
            besideOmnibox,
            bar.trailingAnchor.constraint(lessThanOrEqualTo: page.trailingAnchor),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: page.leadingAnchor, constant: FindBarView.Chrome.fieldLeading),
        ])
    }

    /// The find bar, made on first use, finding in `tab`.
    func findBar(on tab: any BrowserTab) -> FindBarView {
        let bar = findBar
        bar.tab = tab
        return bar
    }

    /// The prompt bar, made hidden and centered at the page's edge on first use.
    var promptBar: PromptBarView {
        if let promptBarIfMade { return promptBarIfMade }
        let bar = PromptBarView()
        bar.isHidden = true
        promptBarIfMade = bar
        guard let parent, let page else { return bar }
        // Under the find bar when it exists (a nil relative view would put it under the page).
        if let find = findBarIfMade { parent.addSubview(bar, positioned: .below, relativeTo: find) } else { parent.addSubview(bar) }
        install(top: density.bind(bar.topAnchor.constraint(equalTo: page.topAnchor)) { BrowserMetrics.overlayInset },
                bottom: density.bind(bar.bottomAnchor.constraint(equalTo: page.bottomAnchor)) { -BrowserMetrics.overlayInset })
        NSLayoutConstraint.activate([
            bar.centerXAnchor.constraint(equalTo: page.centerXAnchor),
            density.bind(bar.leadingAnchor.constraint(greaterThanOrEqualTo: page.leadingAnchor)) { BrowserMetrics.overlayInset },
        ])
        // Observe again so the tokens these new bindings read are tracked too (a live inset change reaches the bar).
        density.start()
        return bar
    }

    /// Adds a bar's edge constraints to the chrome's sets and activates the one for the toolbar's edge now.
    private func install(top: NSLayoutConstraint, bottom: NSLayoutConstraint) {
        edge.top.append(top)
        edge.bottom.append(bottom)
        (position() == .top ? top : bottom).isActive = true
    }
}
