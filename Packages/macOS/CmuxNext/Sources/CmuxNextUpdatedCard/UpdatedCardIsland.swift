public import AppKit
public import CmuxNextCompat
public import CmuxNextDesign
public import CmuxNextDesignTokens
import Foundation

/// The sidebar's "Updated to Nightly" card, drawn natively in AppKit so it wraps at the sidebar's
/// live width in the same layout pass as a divider drag and needs no WebKit page.
///
/// The card keeps the React card's words (``UpdatedCardText``), surface (the composer's material)
/// and hover affordances (clicking the build name copies the version; clicking anywhere else opens
/// What's New).
@MainActor
public final class UpdatedCardIsland: SidebarSurfaceIsland {
    private let source: (any UpdatedCardDataSource)?
    private let card = UpdatedCardView()
    public var view: NSView { card }
    public var onHeightChange: (() -> Void)?
    public var onAction: (() -> Void)?
    public var onDismiss: (() -> Void)?
    public var onDrag: ((SidebarCardDrag) -> Void)? {
        get { card.onDrag }
        set { card.onDrag = newValue }
    }
    /// Ends the loading line: the page's 1.5 s settle, after which it says what it has.
    private let loadingEnds = DemandTimer(owner: "sidebar.updated-card.loading")
    private var loadingOver = false
    private var latestText: UpdatedCardText?
    private var spanLoaded = false
    private var hasRendered = false
    private(set) var renderApplyCount = 0

    /// At the card's own width; the sidebar asks ``contentHeight(width:)`` at the width it is about to give.
    public var contentHeight: CGFloat { contentHeight(width: card.bounds.width) }
    /// The card's height `width` wide: its words wrap at the sidebar's width in the same layout pass that
    /// resizes it, so a dragged sidebar divider never shows them a frame late or clipped.
    public func contentHeight(width: CGFloat) -> CGFloat { card.text == nil || width <= 0 ? 0 : card.fittingHeight(width: width) }
    public var titleLineMid: CGFloat { card.titleLineMid }
    public var contentSettled: Bool { true }
    /// The card paints the composer's material itself, as the page did: the host's frost shows only while the
    /// card stands over rows (Leo 2026-11-27: "there's a glass back that shouldnt be there").
    public var paintsOwnGlass: Bool { true }
    /// The page's CSS px were the interface scale's points; the host's corner and remembered heights read it.
    public var zoom: CGFloat { UpdatedCardView.scale }

    public init(source: (any UpdatedCardDataSource)?) {
        self.source = source
        card.onResize = { [weak self] in self?.onHeightChange?() }
        source?.start { [weak self] text, loaded in
            guard let self else { return }
            self.latestText = text
            self.spanLoaded = loaded
            if loaded { self.loadingEnds.cancel() }
            self.render()
        }
        if !spanLoaded {
            loadingEnds.schedule(after: .milliseconds(1500)) { @MainActor [weak self] in
                self?.loadingOver = true
                self?.render()
            }
        }
    }

    private func render() {
        let nextLoading = latestText != nil && !spanLoaded && !loadingOver
        if hasRendered, card.loading == nextLoading, card.text == latestText { return }
        hasRendered = true
        if card.loading != nextLoading { card.loading = nextLoading }
        if card.text != latestText { card.text = latestText }
        renderApplyCount += 1
        onHeightChange?()
    }

    public func close() {
        source?.cancel()
        loadingEnds.cancel()
    }
    public func setPlace(_ place: SidebarCardPlace) {
        if card.place != place { card.place = place }
    }
}
